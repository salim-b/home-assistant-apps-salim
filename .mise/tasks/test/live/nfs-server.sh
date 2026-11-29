#!/usr/bin/env bash
#MISE hide=true
#MISE description="⚠️ internal helper script"
# App-specific live-test hook for nfs-server, sourced by .mise/tasks/test/live.sh; hook contract:
# .agents/skills/ha-app-device-testing. Defines:
#   - live_prepare()       create the share directories the test options reference (the app
#                          validates that they exist), hand writable ones to the squashed uid
#   - live_cleanup()       undo live_prepare's device mutations (test-created dirs removed,
#                          chowned pre-existing dirs' ownership restored) – runs from the
#                          harness's EXIT trap
#   - live_runtime_check() the NFS client roundtrips: per-share mount / write+read+delete (rw) or
#                          EROFS assertion (ro) / pseudo-root browse

# shellcheck disable=SC2029  # remote/docker commands intentionally embed client-side values
# shellcheck disable=SC2034  # LIVE_* are the harness contract variables

LIVE_NFS_CREATED_DIRS=() # path components live_prepare created (removed deepest-first by live_cleanup)
LIVE_NFS_CHOWN_BACK=()   # pre-existing dirs live_prepare chowned, as "path=uid:gid" entries (restored by live_cleanup)

live_prepare() {
  # The app creates missing dirs with its configured defaults but never modifies existing ones – pre-made
  # root-owned dirs would break the rw roundtrip (default_uid 1000). Every mkdir component is recorded
  # (LIVE_NFS_CREATED_DIRS) so live_cleanup removes exactly what the test added, and a pre-existing dir's
  # owner is recorded (LIVE_NFS_CHOWN_BACK) so the chown is undone. (-n: keep the loop's stdin away from ssh)
  local spath sopts acc comp pre_owner created created_list
  local -a comps
  while IFS=$'\t' read -r spath sopts; do
    [ "$spath" != "" ] || continue
    acc=""
    created=0 # a deeper component cannot pre-exist without its parent: any creation makes the share dir new
    IFS=/ read -ra comps <<<"$spath"
    for comp in "${comps[@]}"; do
      [ "$comp" != "" ] || continue
      acc="$acc/$comp"
      if ssh -n "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" "test -d '$acc'" 2>/dev/null; then
        continue
      fi
      created=1
      LIVE_NFS_CREATED_DIRS+=("$acc")
      ssh -n "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" "mkdir '$acc'"
    done
    case ",$sopts," in
      *,rw,*)
        # A dir the test created itself gets no chown-back entry: live_cleanup removes it (or leaves it
        # to the app, whose defaults own it) – recording it would restore an owner it never had.
        if [ "$created" = 0 ]; then
          pre_owner=$(ssh -n "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" "stat -c %u:%g '$spath'" 2>/dev/null) || pre_owner=""
          if [ "$pre_owner" != "" ] && [ "$pre_owner" != "1000:1000" ]; then
            LIVE_NFS_CHOWN_BACK+=("$spath=$pre_owner")
          fi
        fi
        ssh -n "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" "chown 1000:1000 '$spath'"
        ;;
    esac
  done < <(yq -r '.shares[] | [.path, .options] | @tsv' "$LIVE_TEST_OPTIONS_FILE")
  if [ "${#LIVE_NFS_CREATED_DIRS[@]}" -gt 0 ]; then
    created_list=$(
      IFS=,
      printf '%s' "${LIVE_NFS_CREATED_DIRS[*]}"
    )
    echo "-- created test share dirs: $created_list"
  fi
  return 0
}

live_cleanup() { # undo live_prepare: restore pre-existing dirs' ownership and remove the created ones –
  # only those the app's original options do NOT reference (the app re-creates referenced dirs itself at
  # its next start, so removing them would deviate from the pre-test state); empty rmdir only, never rm -rf
  local entry spath owner d i joined
  for entry in "${LIVE_NFS_CHOWN_BACK[@]}"; do
    spath="${entry%%=*}"
    owner="${entry#*=}"
    echo "   restoring the ownership of $spath ($owner)"
    ssh -n "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" "chown '$owner' '$spath'" \
      || echo "   WARNING: could not restore the ownership of $spath" >&2
  done
  [ "${#LIVE_NFS_CREATED_DIRS[@]}" -gt 0 ] || return 0
  if [ "${LIVE_ORIGINAL_OPTIONS:-}" = "" ]; then
    echo "   WARNING: the app's original options are unknown – leaving the created share dirs in place:" >&2
    joined=$(
      IFS=' '
      printf '%s' "${LIVE_NFS_CREATED_DIRS[*]}"
    )
    echo "            $joined" >&2
    return 0
  fi
  for ((i = ${#LIVE_NFS_CREATED_DIRS[@]} - 1; i >= 0; i--)); do # reverse recording order: deepest first
    d="${LIVE_NFS_CREATED_DIRS[i]}"
    if jq -e --arg p "$d" 'any(.shares[]?; .path == $p)' <<<"$LIVE_ORIGINAL_OPTIONS" >/dev/null 2>&1; then
      echo "   keeping $d (the app's original options reference it)"
      continue
    fi
    echo "   removing the test-created dir $d"
    ssh -n "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" "rmdir '$d'" 2>/dev/null \
      || echo "   WARNING: could not remove $d (not empty?) – left in place" >&2
  done
  return 0
}

live_runtime_check() {
  local fails=0 spath snetwork soptions smode rc row

  # Client-recovery tracker (cld): the kernel's host-journal lines are the authoritative end-to-end
  # proof – "NFSD: Using nfsdcld client tracking operations." appears only after the daemon answered
  # the kernel's GetVersion + GraceStart upcalls (daemon, rpc_pipefs channel and store all working);
  # "NFSD: Unable to initialize client recovery tracking" is the failure signature (the kernel fell
  # through to the container-refusing legacy trackers). NOTE: HAOS ships no docker CLI, so
  # container-internal probes are not reachable from here – the journal check is strictly stronger.
  echo "-- checking the client-recovery tracker (host kernel journal)"
  ## The fetch must be scoped and widened: `ha host logs` serves the host journal and defaults to
  ## the LAST 100 entries (root KNOWLEDGE.md §"Supervisor: app and host logs are served from
  ## systemd-journald") – on a busy host journal the app boot's NFSD lines fall out of that
  ## default within moments, which would degrade this check to "tracker state unknown".
  klog=$(ssh "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" \
    "ha host logs --boot 0 --lines 1000 2>/dev/null | grep -E 'NFSD:' | tail -10") || true
  if grep -q "Using nfsdcld client tracking operations" <<<"$klog"; then
    echo "   PASS: kernel uses the cld tracker (upcalls answered by nfsdcld)"
  elif grep -q "Unable to initialize client recovery tracking" <<<"$klog"; then
    echo "   FAIL: kernel fell back to the container-refusing legacy trackers" >&2
    echo "         (nfsdcld daemon or rpc_pipefs channel missing – NFSD journal tail):" >&2
    while IFS= read -r line; do echo "         $line" >&2; done <<<"$klog"
    fails=$((fails + 1))
  else
    echo "   (note: no NFSD tracker lines in the journal tail – tracker state unknown,"
    echo "         app log lines about nfsdcld would indicate a daemon problem)"
  fi

  # Mode detection per share: exports(5) defaults to read-only – writable only with an explicit rw
  share_mode() {
    case ",$1," in
      *,rw,*) echo "rw" ;;
      *) echo "ro" ;;
    esac
  }

  # Roundtrip against one share: mount, listing, write+read-back+delete (rw; grace-aware retries) or
  # EROFS assertion (ro; rc-only judgement after the grace period has surely passed – the write's
  # error message cannot be captured through the shell redirect)
  test_share() { # test_share <path> <mode>
    local target="$LIVE_DEVICE_IP:$1" mode="$2" testfile rc
    testfile="goose-live-test-$(date +%s)"
    echo "-- mounting $target ($mode share), source IP $LIVE_HOST_IP"
    set +e
    docker run --rm --privileged --network host \
      -e TARGET="$target" -e MODE="$mode" -e TESTFILE="$testfile" \
      "$LIVE_CLIENT_IMAGE" sh -ec '
    mkdir -p /mnt/test
    timeout 30 mount -t nfs4 "$TARGET" /mnt/test || { echo "FAIL: mount of $TARGET timed out or was refused"; exit 1; }
    echo "   -- share listing:"; ls -la /mnt/test

    if [ "$MODE" = rw ]; then
      # With the recovery tracker, a grace period only runs when client records exist (fresh boots
      # skip it) and ends early once recorded clients reclaimed; during it, writes BLOCK (the client
      # retries the open) instead of failing – the subshell captures the message if the retries never
      # succeed. A failed redirection is diagnosed by the shell itself and would bypass the per-command
      # 2>/dev/null.
      i=0
      until out=$( (echo live-test-ok > "/mnt/test/$TESTFILE") 2>&1); do
        i=$((i + 1))
        [ $i -lt 30 ] || { echo "FAIL: write kept failing for 30s (last error: $out)"; exit 1; }
        sleep 1
      done
      grep -q live-test-ok "/mnt/test/$TESTFILE" || { echo "FAIL: read-back mismatch"; exit 1; }
      echo "   PASS: write + read roundtrip"
      rm "/mnt/test/$TESTFILE" || { echo "FAIL: cleanup delete failed"; exit 1; }
      echo "   PASS: delete via NFS"
    else
      # The write attempt may block during a running grace period (the client retries its open) -
      # bound it so a device with active clients does not stall this check; on a read-only export the
      # attempt cannot succeed once the grace is over either. subshell: a failed redirection is
      # diagnosed by the shell itself and would bypass the per-command 2>/dev/null (see above)
      if timeout 30 sh -ec "(echo x > /mnt/test/\$TESTFILE) 2>/dev/null"; then
        rm -f "/mnt/test/$TESTFILE" 2>/dev/null
        echo "FAIL: read-only share accepted a write"; exit 1
      fi
      echo "   PASS: read-only share rejected the write"
    fi

    umount /mnt/test || { echo "FAIL: umount of the share failed"; exit 1; }
  '
    rc=$?
    set -e
    [ "$rc" -eq 0 ] || {
      echo "   ERROR: roundtrip against $1 failed (rc=$rc)" >&2
      return "$rc"
    }
    # Confirm the written file really landed on (and disappeared from) the device filesystem (needs the path visible from the SSH session)
    if [ "$mode" = rw ]; then
      if ssh "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" "test -d '$1'" 2>/dev/null; then
        ssh "${LIVE_SSH_OPTS[@]}" "$LIVE_HOST" "test ! -e '$1/$testfile'" \
          || {
            echo "   ERROR: test file was not cleaned up on the device ($1/$testfile)" >&2
            return 1
          }
        echo "   PASS: write verified on the device filesystem"
      else
        echo "   (note: $1 not visible from the SSH session – verified via NFS read-back only)"
      fi
    fi
    return 0
  }

  # The roundtrip is anchored on the default share (/share/nfs): refuse the run without it
  if [ "$(jq -r 'map(select(.path == "/share/nfs")) | length' <<<"$LIVE_SHARES")" -eq 0 ]; then
    echo "ERROR: no share with path /share/nfs is configured; refusing the roundtrip." >&2
    echo "       Configured shares:" >&2
    jq -r '.[] | "       - \(.path) (network \(.network))"' <<<"$LIVE_SHARES" >&2
    return 1
  fi

  # Shares whose network does not contain this host's IP cannot be mounted (the server denies them) -
  # skipped with a note; their export generation is still covered by the app booting with them
  # configured. mapfile: the loop body (docker/ssh) must not consume a streaming stdin
  mapfile -t share_rows < <(jq -r '.[] | [.path, .network, .options] | @tsv' <<<"$LIVE_SHARES")
  for row in "${share_rows[@]}"; do
    IFS=$'\t' read -r spath snetwork soptions <<<"$row"
    [ "$spath" != "" ] || continue
    smode=$(share_mode "$soptions")
    if python3 -c "
import ipaddress, sys
sys.exit(0 if ipaddress.ip_address('$LIVE_HOST_IP') in ipaddress.ip_network('$snetwork', strict=False) else 1)
" 2>/dev/null; then
      test_share "$spath" "$smode" || fails=$((fails + 1))
    else
      echo "-- skipping $spath: this host's IP ($LIVE_HOST_IP) is outside its network option ($snetwork)"
    fi
  done

  # Pseudo-root (fsid=0) export: browsable and read-only
  echo "-- mounting $LIVE_DEVICE_IP:/ (pseudo-root)"
  set +e
  docker run --rm --privileged --network host \
    -e ROOT_TARGET="$LIVE_DEVICE_IP:/" \
    "$LIVE_CLIENT_IMAGE" sh -ec '
  mkdir -p /mnt/root
  timeout 30 mount -t nfs4 "$ROOT_TARGET" /mnt/root || { echo "FAIL: mount of the pseudo-root timed out or was refused"; exit 1; }
  echo "   -- pseudo-root listing:"; ls /mnt/root
  ls /mnt/root | grep -q share || { echo "FAIL: pseudo-root does not list the share tree"; exit 1; }
  echo "   PASS: pseudo-root (fsid=0) export browsable"
  # The write attempt may block during a running grace period – bound it (as in the ro share check).
  # subshell: a failed redirection is diagnosed by the shell itself and would bypass the per-command
  # 2>/dev/null (same as in test_share)
  if timeout 30 sh -ec "(echo x > /mnt/root/probe) 2>/dev/null"; then
    rm -f /mnt/root/probe
    echo "FAIL: pseudo-root accepted a write"; exit 1
  fi
  echo "   PASS: pseudo-root rejected the write (ro enforced)"
  umount /mnt/root || { echo "FAIL: umount of the pseudo-root failed"; exit 1; }
'
  rc=$?
  set -e
  [ "$rc" -eq 0 ] || fails=$((fails + 1))

  [ "$fails" -eq 0 ] || {
    echo "ERROR: $fails roundtrip(s) failed" >&2
    return 1
  }
  return 0
}
