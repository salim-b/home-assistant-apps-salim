#!/usr/bin/env bash
#MISE hide=true
#MISE description="⚠️ internal helper script"
# shellcheck shell=bash
## nfs-server unit suite, executed INSIDE the app image by the .mise/tasks/test/unit.sh harness (the
## app's working-tree rootfs is mounted read-only at /app-rootfs – the image only provides the
## runtime: bashio, busybox, nfs-utils). Covers nfsd-apply's option-validation matrix, its exit codes
## and the detection (--check) contract; the boot lab covers the full server stack end to end.
##
## bashio::config is stubbed at the Supervisor-API cache – it never reads /data/options.json: seed
## ${CACHE_DIR}/addons.self.options.config.cache with the options JSON (exported CACHE_DIR +
## S6_KEEP_ENV=1, or the scripts' with-contenv shebang helper wipes the environment:
## root KNOWLEDGE.md §"HA base image: shell gotchas", §"bashio option consumption").
## Facts: nfs-server/KNOWLEDGE.md §"Automatic mirror refresh (nfsd-watch)", §"Export-cache and fsid
## semantics".

set -euo pipefail

APPLY=/app-rootfs/usr/bin/nfsd-apply
CACHE_DIR=/tmp/bashio-cache
export CACHE_DIR
OPTIONS_CACHE="${CACHE_DIR}/addons.self.options.config.cache"

NET1=192.168.1.0/24
NET2=10.0.0.0/8
OPTS=rw,no_subtree_check

pass=0
fail=0

ok() {
  pass=$((pass + 1))
  echo "   ok: $1"
}
ko() {
  fail=$((fail + 1))
  echo "   FAIL: $1"
}

assert_rc() { # assert_rc <expected-rc> <label>
  if [ "$RC" = "$1" ]; then
    ok "$2 (rc=$RC)"
  else
    ko "$2 – expected rc $1, got $RC"
  fi
}

assert_out() { # assert_out <grep -E pattern> <label> – pattern must appear in the combined output
  if grep -qE "$1" <<<"$OUT"; then
    ok "$2"
  else
    ko "$2 – pattern not found in output: $1"
  fi
}

assert_out_silent() { # assert_out_silent <label> – the run produced no output at all
  if [ "$OUT" = "" ]; then
    ok "$2"
  else
    ko "$1 – expected silent output, got: $OUT"
  fi
}

assert_exports_has() { # assert_exports_has <grep -F string> <label> – /etc/exports contains it
  if [ -f /etc/exports ] && grep -qF "$1" /etc/exports; then
    ok "$2"
  else
    ko "$2 – missing from /etc/exports: $1"
  fi
}

assert_mounted() { # assert_mounted <mounted-or-not: 1|0> <path> <label> – /proc/mounts field-2 match
  if [ "$1" = "$(awk -v p="$2" '$2 == p { c++ } END { print c + 0 }' /proc/mounts)" ]; then
    ok "$3"
  else
    ko "$3 – unexpected mount state for $2"
  fi
}

share() { # share <path> <network> <options> – one shares[] element (JSON-escaped values!)
  printf '{"path":"%s","network":"%s","options":"%s"}' "$1" "$2" "$3"
}

opts() { # opts <shares-array-json> – the full options document, matching config.yaml's schema types
  printf '{"default_uid":1000,"default_gid":1000,"default_permissions":"755","n_threads":8,"lease_time":300,"shares":%s}' "$1"
}

reset_runtime() { # fresh container-like state: no mirrors, no recorded baseline, no generated files
  ## Leftover mirror/replug binds are mounts: drop them deepest-first (a mountpoint blocks both the
  ## removal and the next scenario's fresh bind). Raw /proc/mounts field matching – not the script's
  ## is_mounted (its semantics are under test here, not assumed).
  local mnt
  while IFS= read -r mnt; do
    umount "$mnt" 2>/dev/null || true
  done < <(awk '$2 ~ /^\/(data\/pseudo_root|share|media)(\/|$)/ { print length($2), $2 }' /proc/mounts \
    | sort -rn | cut -d' ' -f2-)
  rm -rf /data/pseudo_root /var/lib/nfs /etc/exports /etc/nfsd.args
  mkdir -p /share /media
  find /share /media -mindepth 1 -delete
}

run_apply() { # run_apply <options-json|NONE> [nfsd-apply args...] – NONE removes the cache stub
  local options=$1
  shift
  if [ "$options" = NONE ]; then
    rm -f "$OPTIONS_CACHE"
  else
    mkdir -p "$CACHE_DIR"
    printf '%s' "$options" >"$OPTIONS_CACHE"
  fi
  OUT=""
  RC=0
  set +e
  OUT="$("$APPLY" "$@" 2>&1)"
  RC=$?
  set -e
}

echo "== nfs-server unit suite: nfsd-apply validation matrix, exit codes, detection contract"

## --- Valid configuration, existing share directory (no --boot) ------------------------------

reset_runtime
mkdir -p /share/nfs
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
assert_rc 0 "valid single share: apply succeeds"
assert_exports_has "/data/pseudo_root/share/nfs $NET1(fsid=1,$OPTS)" \
  "valid single share: per-share export line with fsid=1"
assert_exports_has "/data/pseudo_root $NET1(fsid=0,ro,no_subtree_check)" \
  "valid single share: read-only pseudo-root line for the client network"
assert_mounted 1 /data/pseudo_root/share/nfs "valid single share: mirror bind-mounted"
if grep -qE "^/share/nfs [0-9]+ ([0-9]+:[0-9]+|none)$" /var/lib/nfs/mirrors.state; then
  ok "valid single share: baseline state recorded (path, mount id, dev:ino)"
else
  ko "valid single share: baseline state malformed: $(cat /var/lib/nfs/mirrors.state 2>/dev/null || echo MISSING)"
fi
if grep -qE "^rpc\.nfsd --no-nfs-version 3" /etc/nfsd.args; then
  ok "valid single share: rpc.nfsd command line generated"
else
  ko "valid single share: /etc/nfsd.args missing or malformed"
fi
if [ -s /var/lib/nfs/app.ip ]; then
  ok "valid single share: app IP recorded for the healthcheck"
else
  ko "valid single share: app IP record missing"
fi

## Second apply with --quiet: a fully clean re-run must stay completely silent (the watcher's
## per-tick silence invariant – clean work writes and logs nothing).

run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")" --quiet
assert_rc 0 "clean re-apply: still succeeds"
assert_out_silent "clean re-apply" "clean re-apply: silent (--quiet)"

## --- One path, several networks: one mirror, per-network export lines ----------------------

reset_runtime
mkdir -p /share/nfs
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS"),$(share /share/nfs "$NET2" ro,no_subtree_check)]")"
assert_rc 0 "same path on two networks: apply succeeds"
assert_exports_has "/data/pseudo_root/share/nfs $NET1(fsid=1,$OPTS)" \
  "same path on two networks: first network's export line (fsid=1)"
assert_exports_has "/data/pseudo_root/share/nfs $NET2(fsid=2,ro,no_subtree_check)" \
  "same path on two networks: second network's export line (fsid=2)"
assert_exports_has "/data/pseudo_root $NET1(fsid=0,ro,no_subtree_check)" \
  "same path on two networks: pseudo-root line for network 1"
assert_exports_has "/data/pseudo_root $NET2(fsid=0,ro,no_subtree_check)" \
  "same path on two networks: pseudo-root line for network 2"
count=$(awk -v p=/data/pseudo_root/share/nfs '$2 == p { c++ } END { print c + 0 }' /proc/mounts)
if [ "$count" = 1 ]; then
  ok "same path on two networks: exactly one mirror (deduped per path)"
else
  ko "same path on two networks: mirror not deduped across networks ($count mounts)"
fi

## --- Validation rejections -------------------------------------------------------------------

rejection_case() { # rejection_case <label> <expected-message-pattern> <shares-json>
  local label=$1 pattern=$2 shares=$3
  reset_runtime
  run_apply "$(opts "$shares")"
  assert_rc 1 "$label: rejected with exit code 1"
  assert_out "$pattern" "$label: diagnostic names the reason"
}

rejection_case "out-of-root path /etc/passwd" \
  "outside of /share/ or /media/" \
  "[$(share /etc/passwd "$NET1" "$OPTS")]"
rejection_case "out-of-root path /sharefoo (prefix look-alike)" \
  "outside of /share/ or /media/" \
  "[$(share /sharefoo "$NET1" "$OPTS")]"
rejection_case "relative path (the outside-root guard fires first)" \
  "outside of /share/ or /media/" \
  "[$(share share/nfs "$NET1" "$OPTS")]"
rejection_case "empty path component (double slash)" \
  "must be an absolute path" \
  "[$(share /share//nfs "$NET1" "$OPTS")]"
rejection_case "trailing slash" \
  "must be an absolute path" \
  "[$(share /share/nfs/ "$NET1" "$OPTS")]"
rejection_case "whitespace in path" \
  "free of whitespace and backslashes" \
  "[$(share '/share/my nfs' "$NET1" "$OPTS")]"
rejection_case "whitespace in network" \
  "free of whitespace and backslashes" \
  "[$(share /share/nfs '192.168.1.0/24 10.0.0.0/8' "$OPTS")]"
rejection_case "whitespace in options" \
  "free of whitespace and backslashes" \
  "[$(share /share/nfs "$NET1" 'rw, no_subtree_check')]"
rejection_case "backslash in path" \
  "free of whitespace and backslashes" \
  "[$(share '/share/we\\ird' "$NET1" "$OPTS")]"
rejection_case "backslash in network" \
  "free of whitespace and backslashes" \
  "[$(share /share/nfs '192.168.1.0\\24' "$OPTS")]"
rejection_case "backslash in options" \
  "free of whitespace and backslashes" \
  "[$(share /share/nfs "$NET1" 'rw,no\\subtree_check')]"
rejection_case "empty network" \
  "free of whitespace and backslashes" \
  "[$(share /share/nfs '' "$OPTS")]"
rejection_case "empty options" \
  "free of whitespace and backslashes" \
  "[$(share /share/nfs "$NET1" '')]"
rejection_case "duplicate (path, network) with identical settings" \
  "more than once with identical settings" \
  "[$(share /share/nfs "$NET1" "$OPTS"),$(share /share/nfs "$NET1" "$OPTS")]"
rejection_case "duplicate (path, network) with conflicting options" \
  "more than once with conflicting options" \
  "[$(share /share/nfs "$NET1" "$OPTS"),$(share /share/nfs "$NET1" ro)]"

## A ".." component resolves the mirror path OUTSIDE the pseudo root (/share/.. is /share,
## /media/.. is /): the bind phase would mount over the pseudo file system root itself. Dot
## components must be rejected; legitimate dot-prefixed names stay accepted.
rejection_case "parent-directory component /share/.." \
  "must be an absolute path" \
  "[$(share /share/.. "$NET1" "$OPTS")]"
rejection_case "current-directory component /media/./x" \
  "must be an absolute path" \
  "[$(share /media/./x "$NET1" "$OPTS")]"

reset_runtime
mkdir -p /share/.hidden
run_apply "$(opts "[$(share /share/.hidden "$NET1" "$OPTS")]")"
assert_rc 0 "dot-prefixed directory name (not a dot component): accepted"

reset_runtime
touch /share/nfs
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
assert_rc 1 "share path exists but is not a directory: rejected with exit code 1"
assert_out "not a directory" "share path exists but is not a directory: diagnostic names the reason"

## --- Missing share directory ------------------------------------------------------------------

## Without --boot: export the empty fallback directory, warn, succeed (a detached drive must not
## fail the apply – the watcher re-binds once the path reappears).
reset_runtime
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
assert_rc 0 "missing share directory without --boot: apply succeeds"
assert_out "does not exist" "missing share directory without --boot: warns"
assert_exports_has "/data/pseudo_root/media/usb0 $NET1(fsid=1,$OPTS)" \
  "missing share directory without --boot: export line still generated"
assert_mounted 0 /data/pseudo_root/media/usb0 \
  "missing share directory without --boot: fallback mirror left unmounted"
if [ -d /data/pseudo_root/media/usb0 ]; then
  ok "missing share directory without --boot: mirror fallback directory created"
else
  ko "missing share directory without --boot: mirror fallback directory missing"
fi
run_apply NONE --check --quiet
assert_rc 0 "missing share directory without --boot: fallback state is clean"
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")" --quiet
assert_rc 0 "missing share directory without --boot: re-apply succeeds"
assert_out_silent "missing share directory without --boot: re-apply" \
  "missing share directory without --boot: re-apply silent (--quiet)"

## With --boot: create the directory with the configured uid/gid/permissions.
reset_runtime
run_apply "$(opts "[$(share /share/booted "$NET1" "$OPTS")]")" --boot
assert_rc 0 "--boot: missing share directory created"
perms=$(stat -c '%u:%g:%a' /share/booted)
if [ "$perms" = "1000:1000:755" ]; then
  ok "--boot: directory ownership/permissions from the defaults (1000:1000:755)"
else
  ko "--boot: wrong ownership/permissions: $perms"
fi
assert_mounted 1 /data/pseudo_root/share/booted "--boot: created directory mirrored"

## --- Argument / configuration errors ----------------------------------------------------------

reset_runtime
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")" --bogus
assert_rc 1 "unknown argument: exit code 1"
assert_out "Unknown nfsd-apply argument" "unknown argument: diagnostic names the argument"

reset_runtime
run_apply "$(opts '[]')"
assert_rc 1 "empty shares list: exit code 1"
assert_out "No NFS shares configured" "empty shares list: diagnostic"

reset_runtime
run_apply '{"default_uid":1000,"default_gid":1000,"default_permissions":"755","n_threads":8,"lease_time":300}'
assert_rc 1 "shares key missing entirely: exit code 1"
assert_out "No NFS shares configured" "shares key missing entirely: diagnostic"

reset_runtime
run_apply 'NONE'
assert_rc 1 "no options at all (no cache stub): exit code 1"

## --- Detection (--check): exit-code contract and silence --------------------------------------

## No baseline state file: "changed" (the next full apply re-establishes it). --check must reach
## this WITHOUT reading the options (no cache stub seeded – an option read would hit the missing
## Supervisor API and fail differently).
reset_runtime
rm -f "$OPTIONS_CACHE"
run_apply NONE --check --quiet
assert_rc 3 "--check without baseline state file: exit 3 (changed)"
assert_out_silent "--check without baseline state file" "--check: silent (per-tick silence)"

## Clean baseline: a full apply records the state, the replay agrees.
reset_runtime
mkdir -p /share/nfs
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
run_apply NONE --check --quiet
assert_rc 0 "--check on the recorded baseline: exit 0 (clean)"
assert_out_silent "--check on the recorded baseline" "--check clean: silent (per-tick silence)"

## Replug at the share path: a fresh mount object over the path (new mount id, new dev:ino) must be
## detected as changed even though the mirror still serves the old superblock clone.
mkdir -p /media/otherdrive
echo replugged >/media/otherdrive/replug.txt
mount --bind /media/otherdrive /share/nfs
run_apply NONE --check --quiet
assert_rc 3 "--check after a re-mount at the share path: exit 3 (changed)"
umount /share/nfs
run_apply NONE --check --quiet
assert_rc 0 "--check after undoing the re-mount: exit 0 (clean again)"

## --- Rebind must REPLACE a stale mirror, not stack a fresh bind on top ----------------------

## A rebind whose umount is skipped stacks the fresh bind over the stale one: the topmost content
## is correct, but the stale mount leaks and keeps pinning the old superblock – one leaked mount
## per replug cycle.
reset_runtime
mkdir -p /share/nfs
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
mkdir -p /media/replug
echo replugged >/media/replug/replug.txt
mount --bind /media/replug /share/nfs
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
assert_rc 0 "rebind after re-mount: apply succeeds"
count=$(awk -v p=/data/pseudo_root/share/nfs '$2 == p { c++ } END { print c + 0 }' /proc/mounts)
if [ "$count" = 1 ]; then
  ok "rebind after re-mount: exactly one mirror mount (stale one replaced)"
else
  ko "rebind after re-mount: expected 1 mirror mount, got $count (stale bind not dropped)"
fi
if [ -e /data/pseudo_root/share/nfs/replug.txt ]; then
  ok "rebind after re-mount: mirror serves the new mount's content"
else
  ko "rebind after re-mount: mirror does not serve the new mount's content"
fi
run_apply NONE --check --quiet
assert_rc 0 "rebind after re-mount: baseline consistent afterwards"

## --- Source path vanishes while the mirror is still mounted ----------------------------------

## A detached drive whose mountpoint directory is removed (e.g. udisks-style mountpoint cleanup)
## leaves the mirror serving the detached superblock clone: detection must treat that as changed
## and the apply must umount the clone and fall back to an empty directory.
reset_runtime
mkdir -p /media/usb0
echo data >/media/usb0/file.txt
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
assert_mounted 1 /data/pseudo_root/media/usb0 "vanished source: mirror bound before removal"
rm -rf /media/usb0
run_apply NONE --check --quiet
assert_rc 3 "vanished source: --check reports changed (a stale clone must not pass as clean)"
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
assert_rc 0 "vanished source: apply succeeds"
assert_mounted 0 /data/pseudo_root/media/usb0 "vanished source: stale clone unmounted"
if [ -d /data/pseudo_root/media/usb0 ] && [ "$(ls -A /data/pseudo_root/media/usb0)" = "" ]; then
  ok "vanished source: empty fallback directory in place"
else
  ko "vanished source: fallback directory missing or not empty"
fi
run_apply NONE --check --quiet
assert_rc 0 "vanished source: baseline consistent afterwards"

## --- Orphaned mirrors of removed shares are reconciled away ----------------------------------

## A removed share's mirror must not survive: rmdir once no remaining share uses the path, keep
## directories a remaining nested mirror needs (as plain directories, their own stale bind dropped).
reset_runtime
mkdir -p /share/nfs /share/other
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
run_apply "$(opts "[$(share /share/other "$NET1" "$OPTS")]")" --boot
assert_rc 0 "removed share: apply succeeds"
if [ ! -e /data/pseudo_root/share/nfs ]; then
  ok "removed share: orphaned mirror directory removed"
else
  ko "removed share: orphaned mirror directory still present"
fi
if [ -d /data/pseudo_root/share ]; then
  ok "removed share: intermediate directory kept for the remaining mirror"
else
  ko "removed share: intermediate directory wrongly removed"
fi
if grep -qF "/data/pseudo_root/share/nfs" /etc/exports; then
  ko "removed share: export line still present"
else
  ok "removed share: export line dropped"
fi
run_apply NONE --check --quiet
assert_rc 0 "removed share: detection clean after the removal"

## The same path backing several networks is ONE mirror – its removal covers all of them.
reset_runtime
mkdir -p /share/nfs /share/other
run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS"),$(share /share/nfs "$NET2" ro)]")"
run_apply "$(opts "[$(share /share/other "$NET1" "$OPTS")]")" --boot
assert_rc 0 "removed multi-network share: apply succeeds"
if [ ! -e /data/pseudo_root/share/nfs ]; then
  ok "removed multi-network share: deduplicated mirror removed once"
else
  ko "removed multi-network share: deduplicated mirror still present"
fi

## Removed parent share, remaining nested child: the parent's directory stays (the child's
## mountpoint lives inside it) with its own bind dropped; the child mirror is re-bound outside it.
reset_runtime
mkdir -p /media/usb0
echo usb >/media/usb0/usb.txt
run_apply "$(opts "[$(share /media "$NET1" "$OPTS"),$(share /media/usb0 "$NET1" "$OPTS")]")"
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")" --boot
assert_rc 0 "removed parent, remaining child: apply succeeds"
assert_mounted 0 /data/pseudo_root/media "removed parent, remaining child: parent's stale bind dropped"
assert_mounted 1 /data/pseudo_root/media/usb0 "removed parent, remaining child: child mirror still mounted"
if [ -d /data/pseudo_root/media ]; then
  ok "removed parent, remaining child: parent directory kept for the child mountpoint"
else
  ko "removed parent, remaining child: parent directory wrongly removed"
fi
if [ -e /data/pseudo_root/media/usb0/usb.txt ]; then
  ok "removed parent, remaining child: child content still served"
else
  ko "removed parent, remaining child: child content lost"
fi
run_apply NONE --check --quiet
assert_rc 0 "removed parent, remaining child: detection clean"

## Removed parent AND child: the whole mirror subtree goes away.
reset_runtime
mkdir -p /media/usb0 /share/other
run_apply "$(opts "[$(share /media "$NET1" "$OPTS"),$(share /media/usb0 "$NET1" "$OPTS")]")"
run_apply "$(opts "[$(share /share/other "$NET1" "$OPTS")]")" --boot
assert_rc 0 "removed parent and child: apply succeeds"
if [ ! -e /data/pseudo_root/media ]; then
  ok "removed parent and child: whole subtree removed"
else
  ko "removed parent and child: subtree leftovers remain"
fi

## A live mirror nested inside a rebind candidate comes down with it (mounted: the candidate's
## umount would fail with EBUSY; unmounted: its fallback directory lives inside the candidate's
## bind clone and would be discarded). Synthetic staleness: the parent mirror is rebound to a
## foreign source behind the script's back, the child mirror stays clean inside it.
reset_runtime
mkdir -p /media/usb0
echo usb >/media/usb0/usb.txt
run_apply "$(opts "[$(share /media "$NET1" "$OPTS"),$(share /media/usb0 "$NET1" "$OPTS")]")"
umount /data/pseudo_root/media/usb0
umount /data/pseudo_root/media
mkdir -p /media/foreign
echo foreign >/media/foreign/foreign.txt
mount --bind /media/foreign /data/pseudo_root/media
## The child's mountpoint lived inside the parent's (now discarded) bind clone – recreate it inside
## the foreign clone; the child mirror then serves the unchanged source object again (clean).
mkdir -p /data/pseudo_root/media/usb0
mount --bind /media/usb0 /data/pseudo_root/media/usb0
run_apply "$(opts "[$(share /media "$NET1" "$OPTS"),$(share /media/usb0 "$NET1" "$OPTS")]")" --boot
assert_rc 0 "nested live mirror under a rebind candidate: boot apply succeeds (no EBUSY)"
assert_mounted 1 /data/pseudo_root/media/usb0 "nested live mirror: child mirror re-bound"
if [ -e /data/pseudo_root/media/usb0/usb.txt ]; then
  ok "nested live mirror: child content served from the re-bound mirror"
else
  ko "nested live mirror: child content lost"
fi
if [ ! -e /data/pseudo_root/media/foreign.txt ]; then
  ok "nested live mirror: parent mirror re-bound to the real source"
else
  ko "nested live mirror: parent mirror still serves the foreign source"
fi
run_apply NONE --check --quiet
assert_rc 0 "nested live mirror: detection clean"

## Pre-existing garbage under the pseudo root (e.g. from before an app update, where /var/lib/nfs
## is wiped but /data persists) is healed by the same reconciliation.
reset_runtime
mkdir -p /data/pseudo_root/share/leftover /data/pseudo_root/media/oldstick
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")" --boot
assert_rc 0 "pre-existing garbage: apply succeeds"
if [ ! -e /data/pseudo_root/share ]; then
  ok "pre-existing garbage: unknown subtree removed down to the unneeded intermediate"
else
  ko "pre-existing garbage: unknown subtree remains"
fi
if [ ! -e /data/pseudo_root/media/oldstick ]; then
  ok "pre-existing garbage: unknown directory beside a live mirror removed"
else
  ko "pre-existing garbage: unknown directory beside a live mirror remains"
fi
if [ -d /data/pseudo_root/media/usb0 ]; then
  ok "pre-existing garbage: current mirror's fallback untouched"
else
  ko "pre-existing garbage: current mirror's fallback missing"
fi

## The reconciliation must never touch anything INSIDE a mirror: with the mirror bound, find sees
## the source's own directory tree through the bind – classifying it as orphans would rmdir the
## drive's real (empty) directories through the mount. This regression pins the incident fix.
reset_runtime
mkdir -p /media/usb0/albums/'with spaces' /media/usb0/albums/empty-album /media/usb0/keep/nested
echo data >/media/usb0/albums/'with spaces'/file.flac
echo data >/media/usb0/keep/file.txt
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
assert_rc 0 "mirror content: apply succeeds"
for d in '/media/usb0/albums/with spaces' /media/usb0/albums/empty-album /media/usb0/keep/nested; do
  if [ -d "/data/pseudo_root${d}" ]; then
    ok "mirror content: ${d} still present through the mirror"
  else
    ko "mirror content: ${d} was removed through the mirror bind"
  fi
done
if [ -f /data/pseudo_root/media/usb0/albums/'with spaces'/file.flac ] \
  && [ -f /media/usb0/albums/'with spaces'/file.flac ]; then
  ok "mirror content: source file intact (in the source and through the mirror)"
else
  ko "mirror content: source file damaged"
fi
if grep -q "orphaned mirror directory" <<<"$OUT"; then
  ko "mirror content: reconciliation attempted orphan removals inside the mirror"
else
  ok "mirror content: no orphan removals attempted inside the mirror"
fi

## Boot-gating: mid-run applies (the watcher's cycles) must not reconcile at all – the share set
## cannot change while the app runs, so any orphan work per tick would be pure risk. Planted
## garbage survives a mid-run apply and is cleaned by the next boot apply.
reset_runtime
mkdir -p /media/usb0 /data/pseudo_root/stale_leftover/deeper
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
assert_rc 0 "boot-gating: mid-run apply succeeds"
if [ -d /data/pseudo_root/stale_leftover/deeper ]; then
  ok "boot-gating: mid-run apply leaves planted garbage alone"
else
  ko "boot-gating: mid-run apply removed planted garbage (reconciliation ran without --boot)"
fi
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")" --boot
assert_rc 0 "boot-gating: boot apply succeeds"
if [ ! -e /data/pseudo_root/stale_leftover ]; then
  ok "boot-gating: boot apply cleans the planted garbage"
else
  ko "boot-gating: boot apply left the planted garbage"
fi

## Stacked mounts at a share path: the check must track the TOPMOST mount of the stack (what stat
## resolves), not a stale ID pick – stacking order comes from the mountinfo parent chain, because
## mounts propagated in from other namespaces keep foreign IDs.
reset_runtime
mkdir -p /media/usb0
echo bottom >/media/usb0/layer.txt
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
mkdir -p /media/stack-a /media/stack-b
echo a >/media/stack-a/a.txt
echo b >/media/stack-b/b.txt
mount --bind /media/stack-a /media/usb0
mount --bind /media/stack-b /media/usb0
run_apply NONE --check --quiet
assert_rc 3 "stacked mounts: topmost-of-stack detected as changed"
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
assert_rc 0 "stacked mounts: apply succeeds"
if [ -e /data/pseudo_root/media/usb0/b.txt ]; then
  ok "stacked mounts: mirror serves the topmost mount's content"
else
  ko "stacked mounts: mirror does not serve the topmost mount's content"
fi
umount /media/usb0
run_apply NONE --check --quiet
assert_rc 3 "stacked mounts: umount of the topmost detected (mount beneath becomes topmost)"
run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
if [ -e /data/pseudo_root/media/usb0/a.txt ] && [ ! -e /data/pseudo_root/media/usb0/b.txt ]; then
  ok "stacked mounts: mirror re-bound to the mount beneath"
else
  ko "stacked mounts: mirror not re-bound to the mount beneath"
fi

echo "== nfs-server unit suite: $pass passed, $fail failed"
[ "$fail" -eq 0 ] || exit 1
