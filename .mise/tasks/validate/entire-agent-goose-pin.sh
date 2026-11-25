#!/usr/bin/env bash
#MISE description="Check the entire-agent-goose commit pseudo-version pin against the latest upstream commit touching agents/entire-agent-goose (drift alarm)"
# CI runs this task only on main pushes and the daily cron, never in the PR gate (mirrors validate:apk-pins):
# the upstream publishing state is not the PR's.

set -euo pipefail

source "$MISE_PROJECT_ROOT/.mise/tasks/lib/entire-agent-goose.sh"

problems=()

fail() { # fail <msg>: record a problem (printed at exit with a nonzero status)
  problems+=("$1")
}

## Retirement guard: with upstream tags, go resolves the module to real semver (Renovate's go datasource
## takes over via the go-import delegation) and the pseudo-version model below is obsolete.
if eag_upstream_has_tags; then
  fail "upstream $EAG_REPO has tags now - switch the pin to real semver and drop this task (and the bump task)"
elif ! eag_resolve_commit ""; then
  fail "cannot query GitHub for the latest $EAG_PATH commit"
else
  target=$(eag_pseudo_version "$eag_sha" "$eag_time")
  old=$(eag_current_pin)
  if [ "$old" = "" ]; then
    fail "mise.toml has no entire-agent-goose pseudo-version pin - inspect manually"
  elif [ "$old" != "$target" ]; then
    fail "pinned $old differs from the latest $EAG_PATH commit ($target, ${eag_sha:0:12}): run 'mise run bump-entire-agent-goose'"
  fi
fi

if [ "${#problems[@]}" -gt 0 ]; then
  echo
  echo "ENTIRE-AGENT-GOOSE PIN DRIFT:"
  for p in "${problems[@]}"; do
    echo "  $p"
  done
  exit 1
fi
echo "validate:entire-agent-goose-pin OK"
