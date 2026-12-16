#!/usr/bin/env bash
#MISE description="Check the **entire-agent-goose** commit pseudo-version pin against the latest upstream commit touching `agents/entire-agent-goose` (drift alarm)"
# CI runs this task only on main pushes and the daily cron, never in the PR gate (mirrors validate:apk-pins):
# the upstream publishing state is not the PR's.

set -euo pipefail

source "$MISE_PROJECT_ROOT/.mise/tasks/lib/entire-agent-goose.sh"

## Retirement guard: with upstream tags for the module, go resolves it to real semver (after the Renovate
## enabled:false packageRule is dropped) and the pseudo-version model below is obsolete.
if eag_module_has_tags; then
  echo "ERROR: upstream $EAG_REPO has tags for the module now – switch the pin to real semver, drop this task" >&2
  echo "       (and the bump task) and the Renovate enabled:false packageRule" >&2
  exit 1
elif ! eag_resolve_commit ""; then
  echo "ERROR: cannot query GitHub for the latest $EAG_PATH commit" >&2
  exit 1
fi

## Drift check: the pin must match the pseudo-version of the latest path-touching commit.
target=$(eag_pseudo_version "$eag_sha" "$eag_time")
old=$(eag_current_pin)
if [ "$old" = "" ]; then
  echo "ERROR: mise.toml has no entire-agent-goose pseudo-version pin – inspect manually" >&2
  exit 1
elif [ "$old" != "$target" ]; then
  echo "ERROR: pinned $old differs from the latest $EAG_PATH commit ($target, ${eag_sha:0:12}): run 'mise run bump:entire-agent-goose'" >&2
  exit 1
fi

echo "validate:entire-agent-goose-pin OK"
