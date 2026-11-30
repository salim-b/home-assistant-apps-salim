#!/usr/bin/env bash
#MISE description="Deploy an app to a HAOS device and run live checks against it (app hook provides the checks)"
#MISE depends="deploy:local {{ usage.app }} {{ usage.host }} --restorable{% if usage.replace %} --replace{% endif %}"
#USAGE arg "<app>" help="App to test (repo subfolder name)" {
#USAGE   complete run="git ls-files | grep -E '^[^/]+/config.yaml$' | cut -d/ -f1"
#USAGE }
#USAGE arg "<host>" help="SSH target of the Home Assistant OS device (bare host defaults to `root`), e.g. `root@homeassistant.local` or just `homeassistant.local`"
#USAGE flag "--replace" help="Forwarded to the `deploy` task: uninstall an existing repository-installed copy first"
#USAGE flag "--test-options" help="Apply the app's test options (`.mise/tasks/test/live/<app>.yaml`) to the device app for the run (backup kept, restored on exit)"
#USAGE flag "--keep" help="Keep the deployed dev version after the run – skip the automatic device-state restore (the pre-test snapshot is kept for a later `deploy:restore`). The test options are still reverted."
# shellcheck disable=SC2029  # remote/docker commands intentionally embed client-side values

set -euo pipefail

app="${usage_app:?}"

# shellcheck source=.mise/tasks/lib/ssh-ha.sh
source "$MISE_PROJECT_ROOT/.mise/tasks/lib/ssh-ha.sh"
# shellcheck source=.mise/tasks/lib/ha-snapshot.sh
source "$MISE_PROJECT_ROOT/.mise/tasks/lib/ha-snapshot.sh"
ha_connect "${usage_host:?}"

# --- restore target: the pre-deploy snapshot the restorable deploy wrote ----------------------
snapshot_file=$(snapshot_find "$app") || exit 1
# When the snapshot says the app had no local install, the state restore removes the test install at
# exit – restoring its (fresh-install) options into it first would be pointless churn.
skip_local_options_restore=0
if [ "$snapshot_file" != "" ] && [ "${usage_keep:-false}" != "true" ] \
  && [ "$(jq -r '.local_install.existed // false' "$snapshot_file")" != "true" ]; then
  skip_local_options_restore=1
fi
# The options the local install had before the run (the snapshot, the device-side backup as fallback) –
# hooks' live_cleanup implementations consult them to tell app configuration from test residue.
LIVE_ORIGINAL_OPTIONS=""
if [ "$snapshot_file" != "" ]; then
  LIVE_ORIGINAL_OPTIONS=$(jq -c '.local_install.options // {}' "$snapshot_file")
elif [ "${usage_test_options:-false}" = "true" ]; then
  LIVE_ORIGINAL_OPTIONS=$(ssh "${SSH_OPTS[@]}" "$host" \
    "cat '/local_apps/$app/.test-options-original.json' 2>/dev/null") || LIVE_ORIGINAL_OPTIONS=""
fi
export LIVE_ORIGINAL_OPTIONS
# --------------------------------------------------------------------------
# Generic live-test harness; per-app checks live in .mise/tasks/test/live/<app>.sh – hook contract
# (live_prepare/live_runtime_check, LIVE_* contract vars): .agents/skills/ha-app-device-testing.
# --------------------------------------------------------------------------
slug=$(ha_app_slug "$app")
local_slug="local_${slug}"
host_addr="${host##*@}" # strip a user@ prefix

echo "== live test: $app on $host ($local_slug) =="

wait_started() { # wait until the app reaches a running state (60 x ~3 s budget for slow-starting apps -
  # hd-idle's concurrent drive spin-up; root KNOWLEDGE.md §"Supervisor: ha CLI HTTP client timeouts")
  local state=""
  for _ in {1..60}; do
    state=$(ssh "${SSH_OPTS[@]}" "$host" "ha apps info $local_slug --raw-json" 2>/dev/null \
      | jq -r '.data.state // empty') || true
    [ "$state" = "started" ] && return 0
    sleep 2
  done
  echo "ERROR: $local_slug is not running on $host (state: ${state:-unknown})" >&2
  return 1
}

# The client container runs with --network host, so its source IP is this
# machine's IP – servers with network ACLs deny mounts/connections from
# outside their configured networks.
device_ip=$(getent hosts "$host_addr" | awk '{print $1; exit}')
[ "$device_ip" != "" ] || {
  echo "ERROR: cannot resolve device address '$host_addr'" >&2
  exit 1
}
host_ip=$(ip route get "$device_ip" | awk '{for (i = 1; i <= NF; i++) if ($i == "src") {print $(i + 1); exit}}')

CLIENT_IMAGE="local/nfs-live-client:alpine3.24"
docker image inspect "$CLIENT_IMAGE" >/dev/null 2>&1 || {
  echo "-- building the client image ($CLIENT_IMAGE)"
  printf 'FROM alpine:3.24\nRUN apk add --no-cache nfs-utils\n' | docker build -t "$CLIENT_IMAGE" - >/dev/null
}

# shellcheck disable=SC2034  # contract variables are consumed by the app hook
LIVE_APP="$app" \
  LIVE_LOCAL_SLUG="$local_slug" \
  LIVE_HOST="$host" \
  LIVE_DEVICE_IP="$device_ip" \
  LIVE_HOST_IP="$host_ip" \
  LIVE_CLIENT_IMAGE="$CLIENT_IMAGE" \
  LIVE_TEST_OPTIONS_FILE="$MISE_PROJECT_ROOT/.mise/tasks/test/live/$app.yaml" \
  LIVE_SHARES="" \
  LIVE_SSH_OPTS=("${SSH_OPTS[@]}")
export LIVE_APP LIVE_LOCAL_SLUG LIVE_HOST LIVE_DEVICE_IP LIVE_HOST_IP \
  LIVE_CLIENT_IMAGE LIVE_TEST_OPTIONS_FILE LIVE_SHARES LIVE_SSH_OPTS

# Drop a previous app's hooks first: an all-apps run must not inherit the last app's functions
unset -f live_prepare live_runtime_check live_cleanup 2>/dev/null || true
hook=".mise/tasks/test/live/$app.sh"
if [ -f "$hook" ]; then
  # shellcheck source=/dev/null
  source "$hook" # sets live_prepare/live_runtime_check (optional)
fi

# Runs on EVERY exit path (registered before the checks – a failing check aborts under set -e and a later
# trap would never fire): undo the hook's live_prepare device mutations, restore the test install's
# options, then converge the device onto the pre-deploy snapshot (leaving test options or a replaced
# registry install behind is the worst failure mode – device-verified).
restore_options() {
  local suspicious backup_content test_json restore_result
  [ "${usage_test_options:-false}" = "true" ] || return 0
  [ "${backup:-}" != "" ] || return 0 # the test options were never applied (the run died before that)
  if ! ssh "${SSH_OPTS[@]}" "$host" "test -f '$backup'" 2>/dev/null; then
    echo "-- note: no options backup on the device; the test options remain active – "
    echo "        restore your options via the app options UI"
    return 0
  fi
  # Refuse to apply a backup that IS the test options (a failed run may have saved them as
  # "original"): suspicious when every top-level key of the test options carries exactly the test
  # value in the backup. has()-exact comparison – jq's // would misread a recorded false as absent.
  # Generic key comparison – no app-specific field name may be hardwired here.
  suspicious=0
  backup_content=$(ssh -n "${SSH_OPTS[@]}" "$host" "cat '$backup'" 2>/dev/null) || backup_content=""
  test_json=$(yq -o json '.' "$LIVE_TEST_OPTIONS_FILE" 2>/dev/null) || test_json=""
  if [ "$backup_content" != "" ] && [ "$test_json" != "" ] \
    && jq -e --argjson backup "$backup_content" --argjson test "$test_json" \
      '($test | length > 0) and
        ($backup as $b | all(($test | keys_unsorted[]); . as $k | ($b | has($k)) and $b[$k] == $test[$k]))' \
      >/dev/null 2>&1; then
    suspicious=1
  fi
  if [ "$suspicious" = 1 ]; then
    echo "WARNING: the device backup contains the TEST options – not applying them as" >&2
    echo "         'original'. Restore your real options via the app options UI; the" >&2
    echo "         backup stays at $backup for reference." >&2
    return 0
  fi
  echo "-- restoring original app options"
  if restore_result=$(ssh "${SSH_OPTS[@]}" "$host" \
    "jq -c '{options: .}' '$backup' | \
      curl -s -H \"Authorization: Bearer \$SUPERVISOR_TOKEN\" -H 'Content-Type: application/json' \
      -X POST --data-binary @- http://supervisor/addons/$local_slug/options") \
    && echo "$restore_result" | jq -e '.result == "ok"' >/dev/null 2>&1; then
    if ssh "${SSH_OPTS[@]}" "$host" \
      "ha apps restart $local_slug && rm -f '$backup'"; then
      echo "-- original options restored, app restarted"
    else
      echo "WARNING: the app restart (or backup removal) failed – the backup stays at $backup" >&2
    fi
  else
    echo "WARNING: restoring the original options failed: ${restore_result:-<no response>}" >&2
    echo "         The backup remains at $backup" >&2
  fi
}

run_exit_restore() { # the single EXIT trap: hook cleanup -> options restore -> device-state converge
  if [ "$(declare -f live_cleanup)" != "" ] && [ "${PREPARE_STARTED:-0}" = "1" ]; then
    echo "-- running the app hook's live_cleanup"
    live_cleanup || echo "WARNING: live_cleanup failed – see its output above" >&2
  fi
  if [ "${skip_local_options_restore:-0}" = "1" ]; then
    echo "-- skipping the local options restore: the state restore removes the test install anyway"
  else
    restore_options
  fi
  if [ "${usage_keep:-false}" = "true" ]; then
    if [ "$snapshot_file" != "" ]; then
      echo "-- --keep: the deployed dev version stays; restore the pre-test state later with:"
      echo "   mise run deploy:restore $app ${usage_host:?}"
      if [ "$(jq -r '.status' "$snapshot_file")" != "kept" ]; then
        keep_tmp=$(mktemp "${TMPDIR:-/tmp}/ha-snapshot-keep-XXXXXX.json") || keep_tmp=""
        if [ "$keep_tmp" != "" ] && jq '.status = "kept"' "$snapshot_file" >"$keep_tmp" \
          && mv "$keep_tmp" "$snapshot_file"; then
          echo "-- snapshot marked kept"
        else
          echo "WARNING: could not mark the snapshot as kept – it stays pending; let deploy:restore" >&2
          echo "         converge it (or delete the file if the device state is already the desired one)" >&2
        fi
      fi
    fi
    return 0
  fi
  [ "$snapshot_file" != "" ] || return 0
  echo "-- restoring the pre-test device state (snapshot: $snapshot_file)"
  if snapshot_restore "$snapshot_file"; then
    rm -f "$snapshot_file"
    echo "-- device state restored (previous app copy, its options and install attributes)"
  else
    echo "WARNING: the device-state restore did not fully converge – the snapshot stays at" >&2
    echo "         $snapshot_file – retry with: mise run deploy:restore $app ${usage_host:?}" >&2
  fi
}
trap run_exit_restore EXIT

# --- apply test options (--test-options) -----------------------------------
if [ "${usage_test_options:-false}" = "true" ]; then
  [ -f "$LIVE_TEST_OPTIONS_FILE" ] || {
    echo "ERROR: no test options file '$LIVE_TEST_OPTIONS_FILE'" >&2
    exit 1
  }
  echo "-- applying test options ($LIVE_TEST_OPTIONS_FILE) to the app options"

  current=$(ssh "${SSH_OPTS[@]}" "$host" "ha apps info $local_slug --raw-json" 2>/dev/null \
    | jq -c '.data.options // empty')
  [ "$current" != "" ] || {
    echo "ERROR: could not read the app's current options on $host" >&2
    exit 1
  }

  # Backup next to the app folder (the next deploy wipes it with the folder). Keep a pre-existing
  # backup: re-running --test-options must not save the already-active test options as "original".
  backup="/local_apps/$app/.test-options-original.json"
  if ! ssh "${SSH_OPTS[@]}" "$host" "test -f '$backup'"; then
    printf '%s' "$current" | ssh "${SSH_OPTS[@]}" "$host" "cat > '$backup'"
  fi

  if [ "$(declare -f live_prepare)" != "" ]; then
    PREPARE_STARTED=1 # set before the call: a prepare that fails midway still gets its mutations undone
    live_prepare
  fi

  # POST body: {"options": {...}} (SCHEMA_OPTIONS wrapper); top-level keys override, missing keys
  # kept (objects merge, arrays e.g. shares are replaced)
  merged=$(jq -c -s '{options: (.[0] * .[1])}' <(printf '%s' "$current") \
    <(yq -o json '.' "$LIVE_TEST_OPTIONS_FILE"))
  result=$(printf '%s' "$merged" | ssh "${SSH_OPTS[@]}" "$host" \
    "curl -s -H \"Authorization: Bearer \$SUPERVISOR_TOKEN\" -H 'Content-Type: application/json' \
      -X POST --data-binary @- http://supervisor/addons/$local_slug/options")
  if ! echo "$result" | jq -e '.result == "ok"' >/dev/null 2>&1; then
    echo "ERROR: the supervisor rejected the test options: $result" >&2
    exit 1
  fi

  ssh "${SSH_OPTS[@]}" "$host" "ha apps restart $local_slug"
  echo "-- test options active; original options saved on the device at $backup"
  if [ "${skip_local_options_restore:-0}" = "1" ]; then
    echo "   (the state restore at exit removes this test install – the backup is dropped with it)"
  else
    echo "   (restored automatically when this task exits)"
  fi
fi

wait_started

# The checks run against the app's ACTUAL device options, not the repo defaults (user-editable in the HA UI).
LIVE_SHARES=$(ssh "${SSH_OPTS[@]}" "$host" "ha apps info $local_slug --raw-json" 2>/dev/null \
  | jq -c '.data.options.shares // []') || LIVE_SHARES="[]"
export LIVE_SHARES
# No gate on LIVE_SHARES: that key is app-specific; each hook decides itself whether its checks fit
# the device's current options (nfs-server refuses without /share/nfs; hd-idle has no shares).
if [ "$(declare -f live_runtime_check)" != "" ]; then
  live_runtime_check
fi

echo "live test OK"
