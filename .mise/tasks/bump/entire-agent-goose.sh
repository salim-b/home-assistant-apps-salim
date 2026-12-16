#!/usr/bin/env bash
#MISE description="Bump the **entire-agent-goose** pin to the latest upstream commit touching `agents/entire-agent-goose` (`mise.toml` pseudo-version + `mise.lock`)"
#USAGE arg "[commit]" help="Target commit SHA (full or any prefix); defaults to the latest upstream commit touching agents/entire-agent-goose"
#USAGE flag "--dry-run" help="Print the planned changes without writing files"

set -euo pipefail

source "$MISE_PROJECT_ROOT/.mise/tasks/lib/entire-agent-goose.sh"

# The nested module containing the pinned main package (go list validation target).
EAG_MODULE="github.com/entireio/external-agents/agents/entire-agent-goose"

target_sha="${usage_commit:-}"
dry_run="${usage_dry_run:-false}"

## Retirement guard: with upstream tags for the module, go resolves it to real semver and the pseudo-version
## shape below is no longer canonical – switch the pin to real semver, drop the Renovate enabled:false packageRule
## and drop this task (skill ha-app-tooling, Renovate section).
if eag_module_has_tags; then
  echo "ERROR: upstream $EAG_REPO has tags for the module now – switch the pin to real semver, drop this task and" >&2
  echo "       the Renovate enabled:false packageRule (Renovate's go datasource manages a tagged module)" >&2
  exit 1
fi

## Resolve the target commit: explicit argument, else the latest commit touching the agent path.
if [ "$target_sha" = "" ]; then
  echo "No commit given – looking up the latest upstream commit touching $EAG_PATH"
  eag_resolve_commit "" || {
    echo "ERROR: could not query GitHub for the latest $EAG_PATH commit" >&2
    exit 1
  }
else
  eag_resolve_commit "$target_sha" || {
    echo "ERROR: could not query GitHub for commit $target_sha" >&2
    exit 1
  }
fi
target=$(eag_pseudo_version "$eag_sha" "$eag_time")

## Current pin: the pseudo-version shape is asserted so the sed rewrite below touches only this entry.
old=$(eag_current_pin)
if [ "$old" = "" ]; then
  echo "ERROR: mise.toml has no entire-agent-goose pseudo-version pin – inspect manually" >&2
  exit 1
fi

if [ "$old" = "$target" ]; then
  echo "entire-agent-goose is already pinned to $target – nothing to do"
  exit 0
fi

## Validate the computed pseudo-version against the go toolchain: `mise lock` does not verify go: versions
## (verified against mise 2026.11.14 – it records a bogus pseudo-version without complaint), so a malformed
## pin would silently break the build.
echo "Validating $target resolves to commit ${eag_sha:0:12} (go list)"
resolved=$(go list -m -json "$EAG_MODULE@$eag_sha" | jq -r '.Version // empty') || {
  echo "ERROR: could not resolve $EAG_MODULE@$eag_sha via the go toolchain" >&2
  exit 1
}
if [ "$resolved" != "$target" ]; then
  echo "ERROR: go resolves $EAG_MODULE@$eag_sha to '$resolved', not the computed '$target' – inspect manually" >&2
  exit 1
fi

if [ "$dry_run" = true ]; then
  echo "DRY RUN – no files changed. Would apply:"
  echo "  mise.toml: version = \"$old\"  ->  version = \"$target\""
  echo "  mise.lock: refreshed via 'mise lock'"
  exit 0
fi

echo "Rewriting entire-agent-goose pin: $old -> $target"
sed -i "s|^    version = \"$old\",\$|    version = \"$target\",|" mise.toml

## Post-conditions: the pin moved, nothing stale left behind.
if [ "$(rg -F -c "version = \"$target\"," mise.toml || true)" != "1" ]; then
  echo "ERROR: mise.toml does not pin the target version exactly once after the rewrite – inspect manually" >&2
  exit 1
fi
if rg -F -q "$old" mise.toml; then
  echo "ERROR: mise.toml still references the old pin after the rewrite – inspect manually" >&2
  exit 1
fi

echo "Refreshing mise.lock"
mise lock
if ! rg -F -q "${target#v}" mise.lock; then
  echo "ERROR: mise.lock was not updated to $target – inspect manually" >&2
  exit 1
fi

echo
echo "entire-agent-goose bumped $old -> $target (mise.toml [tools] pin, mise.lock)"
echo "The tool rebuilds from source on next use (lazy) – the first build after a bump takes minutes."
echo "Next: review with 'git diff', run 'mise run check', then commit, e.g.:"
echo "  chore: bump entire-agent-goose to $target"
