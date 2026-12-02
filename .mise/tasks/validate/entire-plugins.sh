#!/usr/bin/env bash
#MISE description="Drift alarm: every entire plugin's installed version must equal its mise.toml [vars] pin. Local-only – CI installs no plugins (the entireio-cli postinstall's CI guard), so this never runs in the CI gate; the weekly entire-plugins workflow covers the generated-file side there instead."

set -euo pipefail

source "$MISE_PROJECT_ROOT/.mise/tasks/lib/entire-plugins.sh"

command -v entire >/dev/null 2>&1 || {
  echo "ERROR: entire CLI not on PATH" >&2
  exit 1
}

fail=0
for name in "${ENTIRE_PLUGINS[@]}"; do
  pin=$(entire_pin "$name")
  got=$(entire_installed_version "$name")
  if [ "$pin" = "" ]; then
    echo "ERROR: mise.toml has no entire_${name}_version pin" >&2
    fail=1
  elif [ "$got" = "" ]; then
    echo "ERROR: entire plugin $name is not installed (pin $pin) – run 'mise run entire:install-plugins'" >&2
    fail=1
  elif [ "$got" != "$pin" ]; then
    echo "ERROR: entire plugin $name is at $got, pin says $pin – run 'mise run entire:install-plugins'" >&2
    fail=1
  fi
done
[ "$fail" = 0 ] || exit 1

printf 'validate:entire-plugins OK:'
for name in "${ENTIRE_PLUGINS[@]}"; do
  printf ' %s=%s' "$name" "$(entire_installed_version "$name")"
done
printf '\n'
