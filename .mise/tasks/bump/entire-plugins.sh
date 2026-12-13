#!/usr/bin/env bash
#MISE description="Bump entire-plugin pins in `mise.toml` (`[vars]`) to explicit versions or the latest stable release (manual local bumps; the Renovate custom managers own the usual weekly cadence). Afterwards run `entire:install-plugins` and `entire:setup-plugins`."
#USAGE arg "[plugin]" help="Plugin to bump: graph, brain, investigate or run (empty = all four)"
#USAGE arg "[version]" help="Target release tag, e.g. v0.7.0 (v prefix tolerated). Defaults to the latest stable GitHub release per plugin."
#USAGE flag "--dry-run" help="Print the planned changes without writing files"

set -euo pipefail

ROOT="${MISE_PROJECT_ROOT:?}"
source "$ROOT/.mise/tasks/lib/entire-plugins.sh"

api() { printf 'https://api.github.com/repos/entireio/entire-%s/releases' "$1"; }

target_plugin="${usage_plugin:-}"
target_version="${usage_version:-}"
dry_run="${usage_dry_run:-false}"

## Resolve the selection: no plugin = all four; an explicit version requires exactly one plugin (the four
## latest releases are independent, so one version cannot apply to several).
if [ "$target_version" != "" ] && [ "$target_plugin" = "" ]; then
  echo "ERROR: an explicit version needs a plugin argument (mise run bump:entire-plugins brain v0.7.0)" >&2
  exit 1
fi
selected=("${ENTIRE_PLUGINS[@]}")
if [ "$target_plugin" != "" ]; then
  [[ " ${ENTIRE_PLUGINS[*]} " == *" $target_plugin "* ]] || {
    echo "ERROR: unknown plugin '$target_plugin' (choose from: ${ENTIRE_PLUGINS[*]})" >&2
    exit 1
  }
  selected=("$target_plugin")
fi
if [ "$target_version" != "" ]; then
  target_version="v${target_version#v}"
  if ! [[ "$target_version" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo "ERROR: '$target_version' is not a version of the form vX.Y.Z" >&2
    exit 1
  fi
fi

declare -A OLD TARGET
for name in "${selected[@]}"; do
  OLD[$name]=$(entire_pin "$name")
  [ "${OLD[$name]}" != "" ] || {
    echo "ERROR: mise.toml has no entire_${name}_version pin" >&2
    exit 1
  }
  target="$target_version"
  if [ "$target" = "" ]; then
    echo "No version given for $name – looking up the latest stable release"
    meta=$(curl -fsSL --max-time 30 --retry 2 --retry-all-errors "$(api "$name")/latest") || {
      echo "ERROR: could not query GitHub for the latest entire-$name release" >&2
      exit 1
    }
    target=$(jq -r .tag_name <<<"$meta")
    ## Same shape the explicit-version path enforces – an off-shape tag here would be written to
    ## mise.toml by the sed below and pass its post-conditions.
    [[ "$target" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      echo "ERROR: latest entire-$name release tag is '${target:-empty}', expected vX.Y.Z" >&2
      exit 1
    }
    jq -e 'any(.assets[]; .name != "")' <<<"$meta" >/dev/null || {
      echo "ERROR: release $target ships no assets (plugin install would fail)" >&2
      exit 1
    }
  fi
  if [ "$name" = brain ]; then
    ## Downgrades over an existing store are refused (older clients cannot reopen a migrated store).
    ## Without the brain plugin the store cannot be discovered (the CLI is the only source of truth
    ## for its paths), and the check degrades to a no-op.
    store=$(entire_brain_store)
    entire_refuse_brain_downgrade "${OLD[$name]}" "$target" "$store" || exit 1
  fi
  TARGET[$name]="$target"
  if [ "${OLD[$name]}" = "$target" ]; then
    echo "$name is already pinned to $target – skipping"
  fi
done

plan=()
for name in "${selected[@]}"; do
  [ "${OLD[$name]}" != "${TARGET[$name]}" ] || continue
  plan+=("$name")
done
if [ "${#plan[@]}" = 0 ]; then
  echo "nothing to bump – all selected plugins already at their targets"
  exit 0
fi

if [ "$dry_run" = "true" ]; then
  echo "DRY RUN – no files changed. Would apply:"
  for name in "${plan[@]}"; do
    echo "  mise.toml: entire_${name}_version = \"${OLD[$name]}\"  ->  \"${TARGET[$name]}\""
  done
  echo "then: mise run entire:install-plugins && mise run entire:setup-plugins"
  exit 0
fi

for name in "${plan[@]}"; do
  ## Pre-condition: exactly one canonical pin line (tombi keeps the shape stable).
  count=$(rg -c "^\s*entire_${name}_version = " mise.toml || true)
  [ "$count" = "1" ] || {
    echo "ERROR: mise.toml has ${count:-no} entire_${name}_version lines – reconcile manually first" >&2
    exit 1
  }
  echo "Rewriting pin: $name ${OLD[$name]} -> ${TARGET[$name]}"
  ## The capture preserves the [vars] entry's indentation.
  sed -i "s|^\([[:space:]]*\)entire_${name}_version = .*|\1entire_${name}_version = \"${TARGET[$name]}\"|" mise.toml
  ## Post-conditions: the new pin present exactly once, the old one gone.
  [ "$(rg -F -c "entire_${name}_version = \"${TARGET[$name]}\"" mise.toml || true)" = "1" ] || {
    echo "ERROR: the new $name pin is not present exactly once after the rewrite – inspect manually" >&2
    exit 1
  }
  if rg -F -q "entire_${name}_version = \"${OLD[$name]}\"" mise.toml; then
    echo "ERROR: mise.toml still references the old $name pin after the rewrite – inspect manually" >&2
    exit 1
  fi
done

echo
pairs=""
for name in "${plan[@]}"; do
  pairs+=" $name=${TARGET[$name]}"
done
echo "Pins bumped:${pairs}"
echo "Next: mise run entire:install-plugins && mise run entire:setup-plugins, review with 'git diff',"
echo "run 'mise run check', then commit, e.g.:"
echo "  chore: bump entire plugins"
