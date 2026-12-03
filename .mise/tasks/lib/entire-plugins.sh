#!/usr/bin/env bash
#MISE hide=true
#MISE description="⚠️ internal helper (sourced by the entire-plugin tasks, not runnable on its own)"
# Sourced by entire/install-plugins.sh, validate/entire-plugins.sh and bump/entire-plugins.sh (why:
# .agents/skills/ha-app-tooling, Renovate section). Facts: root KNOWLEDGE.md §"Entire: plugin management".

## The four managed plugins in install order – graph before brain (brain declares Requires: graph, so the
## pinned graph must exist when brain's dependency check resolves) and brain last (a failed brain install
## then leaves the other three updated). Keep in sync with the mise.toml [vars] pins and the Renovate
## custom managers. Consumed only by the sourcing tasks (install order, validate and bump loops).
# shellcheck disable=SC2034
ENTIRE_PLUGINS=(graph investigate run brain)

## Pin for one plugin from mise.toml [vars] (empty when unset). Prefers the task-exported MISE_VAR_* and
## falls back to `mise cfg get`, so direct non-task invocations (the entireio-cli postinstall fallback
## path) resolve pins too. `mise cfg get` exits 1 on a missing key – hence the guarded fallback.
entire_pin() {
  local name="$1" v
  local var="MISE_VAR_entire_${name}_version"
  v="${!var:-}"
  if [ "$v" = "" ]; then
    v=$(mise cfg get "vars.entire_${name}_version" 2>/dev/null) || v=""
  fi
  printf '%s' "$v"
}

## Installed version of one plugin ("vX.Y.Z", empty when missing). `entire plugin info` exits 0 even for
## unknown plugins, so the Installed: line – not the exit code – decides.
entire_installed_version() {
  local out
  out=$(entire plugin info "$1" 2>/dev/null) || true
  sed -n 's/^Installed:[[:space:]]*\(v[0-9][0-9.]*\).*/\1/p' <<<"$out" | head -n1
}

## Refuse brain downgrades over an existing store: older clients cannot reopen a migrated store
## (docs.entire.com/guides/brain/upgrade – "Do not point an older client at the upgraded directory").
## Callers pass the old pin, the target pin and the discovered store path ("" = none).
entire_refuse_brain_downgrade() {
  local old="$1" target="$2" store="$3" lower
  [ "$old" != "" ] && [ "$store" != "" ] || return 0
  lower=$(printf '%s\n%s\n' "$target" "$old" | sort -V | head -n1)
  if [ "$lower" = "$target" ] && [ "$target" != "$old" ]; then
    printf 'ERROR: brain downgrade %s -> %s over an existing store is unsupported (the migrated store is one-way) – pin >= %s\n' "$old" "$target" "$old" >&2
    return 1
  fi
}

## Path of the repository's brain store ("" when there is none – including when the brain plugin itself is
## absent, since only the CLI can name the path).
entire_brain_store() {
  local store
  store=$(entire brain status --json 2>/dev/null | jq -r '.brain.path // empty') || store=""
  [ -d "$store" ] || store=""
  printf '%s' "$store"
}
