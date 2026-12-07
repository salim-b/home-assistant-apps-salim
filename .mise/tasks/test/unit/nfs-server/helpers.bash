# Shared helpers for the nfs-server bats suite, sourced by every .bats via `load helpers`. bats
# evaluates this file once per test plus once per file: definitions only, no side effects.

bats_require_minimum_version 1.5.0

APPLY=/app-rootfs/usr/bin/nfsd-apply

## bashio::config is stubbed at the Supervisor-API cache – it never reads /data/options.json: seed
## ${CACHE_DIR}/addons.self.options.config.cache with the options JSON. S6_KEEP_ENV=1 (set by the
## harness) keeps the environment through the scripts' with-contenv shebang helper – root
## KNOWLEDGE.md §"HA base image: shell gotchas", §"bashio option consumption".
CACHE_DIR=/tmp/bashio-cache
export CACHE_DIR
OPTIONS_CACHE="${CACHE_DIR}/addons.self.options.config.cache"

# Test constants, consumed by the .bats files (bats `load` is invisible to shellcheck).
# shellcheck disable=SC2034
NET1=192.168.1.0/24
# shellcheck disable=SC2034
NET2=10.0.0.0/8
# shellcheck disable=SC2034
OPTS=rw,no_subtree_check

# share <path> <network> <options> – one shares[] element (values must be JSON-escaped!)
share() {
  printf '{"path":"%s","network":"%s","options":"%s"}' "$1" "$2" "$3"
}

# opts <shares-array-json> – the full options document, matching config.yaml's schema types
opts() {
  printf '{"default_uid":1000,"default_gid":1000,"default_permissions":"755","n_threads":8,"lease_time":300,"shares":%s}' "$1"
}

# seed_options <options-json|NONE> – seed the bashio cache stub; NONE removes it, so a run that
# still reads options fails visibly (check-only runs must never read options)
seed_options() {
  if [ "$1" = NONE ]; then
    rm -f "$OPTIONS_CACHE"
  else
    mkdir -p "$CACHE_DIR"
    printf '%s' "$1" >"$OPTIONS_CACHE"
  fi
}

# reset_runtime – fresh container-like state: no mirrors, no recorded baseline, no generated files,
# no options cache
reset_runtime() {
  # Leftover mirror/replug binds are mounts: drop them deepest-first (a mountpoint blocks both the
  # removal and the next scenario's fresh bind). Raw /proc/mounts field matching – not the script's
  # is_mounted (its semantics are under test here, not assumed).
  local mnt
  while IFS= read -r mnt; do
    umount "$mnt" 2>/dev/null || true
  done < <(awk '$2 ~ /^\/(data\/pseudo_root|share|media)(\/|$)/ { print length($2), $2 }' /proc/mounts \
    | sort -rn | cut -d' ' -f2-)
  rm -rf /data/pseudo_root /var/lib/nfs /etc/exports /etc/nfsd.args
  rm -f "$OPTIONS_CACHE"
  mkdir -p /share /media
  find /share /media -mindepth 1 -delete
}

# run_apply <options-json|NONE> [nfsd-apply args...] – bats run: result in $status/$output
run_apply() {
  local options=$1
  shift
  seed_options "$options"
  run "$APPLY" "$@"
}

# assert_mounted <count> <path> – /proc/mounts field-2 match count for the mirror path
assert_mounted() {
  run awk -v p="$2" '$2 == p { c++ } END { print c + 0 }' /proc/mounts
  assert_output "$1"
}

# assert_exports_has <string> – /etc/exports contains it
assert_exports_has() {
  run cat /etc/exports
  assert_output --partial "$1"
}

# refute_exports_has <string> – /etc/exports does not contain it
refute_exports_has() {
  run cat /etc/exports
  refute_output --partial "$1"
}
