#!/usr/bin/env bash
#MISE description="Undo a restorable `deploy:local` or `test:live` run: converge the device back onto the app state recorded in its snapshot – every installed copy of the app (local or registry) is restored to its respective recorded options, run state (started/stopped) and install attributes (boot, watchdog, auto-update, protected, network), and an app that was not installed is removed completely, including its `/local_apps/<app>` folder. Exact versions are not restorable: a local copy is left at its installed (dev) version, a registry copy is re-installed at the store's ***latest*** version."
#USAGE arg "<app>" help="App to restore (repo subfolder name)" {
#USAGE   complete run="git ls-files | grep -E '^[^/]+/config.yaml$' | cut -d/ -f1"
#USAGE }
#USAGE arg "<host>" help="SSH target of the Home Assistant OS device (bare host defaults to `root`), e.g. `root@homeassistant.local` or just `homeassistant.local`"
# shellcheck disable=SC2029  # remote commands intentionally embed client-side values

set -euo pipefail

app="${usage_app:?}"

# shellcheck source=.mise/tasks/lib/ssh-ha.sh
source "$MISE_PROJECT_ROOT/.mise/tasks/lib/ssh-ha.sh"
# shellcheck source=.mise/tasks/lib/ha-snapshot.sh
source "$MISE_PROJECT_ROOT/.mise/tasks/lib/ha-snapshot.sh"
ha_connect "${usage_host:?}"
wait_supervisor

snapshot=$(snapshot_find "$app") || exit 1
if [ "$snapshot" = "" ]; then
  echo "== no device-state snapshot for '$app' on this device – nothing to restore =="
  exit 0
fi

echo "== restoring $app on $host to the state recorded $(jq -r '.created' "$snapshot") =="
echo "   (snapshot: $snapshot, status: $(jq -r '.status' "$snapshot"); registry installs re-install the"
echo "    store's LATEST version – exact-version restoral is impossible, options/attributes are re-applied)"
if snapshot_restore "$snapshot"; then
  rm -f "$snapshot"
  echo "== device state restored (snapshot removed) =="
else
  echo "ERROR: the restore did not fully converge – the snapshot stays at $snapshot; fix the issue and" >&2
  echo "       re-run this task (it is idempotent)." >&2
  exit 1
fi
