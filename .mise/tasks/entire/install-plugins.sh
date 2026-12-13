#!/usr/bin/env bash
#MISE description="Make the entire plugins (**graph**, **investigate**, **run**, **brain**) match the `mise.toml` (`[vars]`) pins: no-op at pin, first-install at the pin, and a brain version change over an existing store pauses background work and backs up the store before the swap (in spirit of https://docs.entire.com/guides/brain/upgrade). Never touches repo files – run `entire:setup-plugins` afterwards to refresh the generated agent instruction files. Facts: root `KNOWLEDGE.md` §'Entire: plugin management'."
#USAGE flag "--dry-run" help="Print the planned actions without installing, pausing or backing up"

set -euo pipefail

## ROOT before the source so the lib resolves under both `mise run` and a direct (postinstall-fallback)
## invocation.
ROOT="${MISE_PROJECT_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)}"
source "$ROOT/.mise/tasks/lib/entire-plugins.sh"

say() { printf '%s\n' "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

dry_run="${usage_dry_run:-false}"

command -v entire >/dev/null 2>&1 || die "entire CLI not on PATH"
command -v jq >/dev/null 2>&1 || die "jq not on PATH"

## Single-flight guard: concurrent runs would race the stop/backup/install window. The lock is held for
## the whole run (fd 9 stays open) and auto-released on exit (same pattern as entire:distill).
LOCK="/tmp/entire-plugins-$(printf %s "$ROOT" | cksum | cut -d' ' -f1).lock"
exec 9>"$LOCK"
flock -n 9 || die "another entire:install-plugins run appears active (lock held: $LOCK)"

## Pins must exist and be v-prefixed release tags (the Renovate managers and bump:entire-plugins keep
## that shape).
declare -A PIN
for name in "${ENTIRE_PLUGINS[@]}"; do
  v=$(entire_pin "$name")
  [ "$v" != "" ] || die "mise.toml has no entire_${name}_version pin (run from the repo root?)"
  [[ "$v" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "pin entire_${name}_version='$v' is not a v-prefixed X.Y.Z release tag"
  PIN[$name]="$v"
done

## Planned actions: every plugin whose installed version differs from its pin (missing counts as differs).
declare -A OLD
actions=()
for name in "${ENTIRE_PLUGINS[@]}"; do
  OLD[$name]=$(entire_installed_version "$name")
  if [ "${OLD[$name]}" != "${PIN[$name]}" ]; then
    actions+=("$name")
  fi
done

if [ "${#actions[@]}" = 0 ]; then
  say "all entire plugins already at pins:"
  for name in "${ENTIRE_PLUGINS[@]}"; do
    say "  $name ${PIN[$name]}"
  done
  exit 0
fi

for name in "${actions[@]}"; do
  say "plugin $name: ${OLD[$name]:-not installed} -> ${PIN[$name]}"
done

## Brain upgrade care – only when the brain binary changes over an existing store: the store migration is
## one-way and runs on the new client's writes, so the store must be paused and backed up before the
## swap. Checkpoint refs are deliberately NOT backed up – plugin swaps never rewrite them (the git hooks
## write them; migration touches only the store); the global memory store is not backed up at all (it
## held zero records at verification – revisit if it is ever used). Both facts: root KNOWLEDGE.md
## §"Entire: plugin management".
brain_store=$(entire_brain_store)
brain_care=0
if [ "$brain_store" != "" ] && [[ " ${actions[*]} " == *" brain "* ]]; then
  entire_refuse_brain_downgrade "${OLD[brain]}" "${PIN[brain]}" "$brain_store" || exit 1
  brain_care=1
fi

backup_root="$HOME/.local/state/entire-brain-backups/$(printf %s "$ROOT" | cksum | cut -d' ' -f1)"
backup_dir="$backup_root/$(date -u +%Y%m%dT%H%M%SZ)"

if [ "$dry_run" = "true" ]; then
  say "DRY RUN – no changes made. Planned:"
  if [ "$brain_care" = 1 ]; then
    say "  record pre-state, entire brain stop, tar the store to $backup_dir (keep-last-3), verify"
  fi
  for name in "${actions[@]}"; do
    say "  entire plugin install $name --pin ${PIN[$name]} --yes --force"
  done
  if [ "$brain_care" = 1 ]; then
    say "  entire brain start, then the store-format check (EXIT trap re-runs the start on failure)"
  fi
  say "then: mise run entire:setup-plugins"
  exit 0
fi

stopped=0
resume_brain() {
  if [ "$stopped" = 1 ]; then
    if entire brain start >/dev/null 2>&1; then
      say "brain background work resumed"
    else
      printf 'ERROR: "entire brain start" failed – run it manually before working with the brain\n' >&2
    fi
  fi
}
trap resume_brain EXIT

if [ "$brain_care" = 1 ]; then
  mkdir -p "$backup_dir"
  {
    printf 'pre-upgrade state, recorded %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    entire brain version
    printf 'brain path: %s\n' "$brain_store"
    entire brain status --json
  } >"$backup_dir/pre-upgrade.txt" 2>&1
  say "pausing background brain work (entire brain stop)"
  ## Armed before the call: a failed or partial stop must still be undone by the EXIT trap.
  stopped=1
  entire brain stop
  ## One restorable artifact, verified by listing before anything is touched.
  tar czf "$backup_dir/brain-store.tar.gz" -C "$(dirname "$brain_store")" "$(basename "$brain_store")"
  tar -tzf "$backup_dir/brain-store.tar.gz" >/dev/null || die "brain store backup failed to read back – aborting before any install"
  say "brain store backed up to $backup_dir"
  ## Keep the last three backups per repo (the doc: keep the backup until the storage checks pass).
  while IFS= read -r stale; do
    [ "$stale" != "" ] || continue
    rm -rf -- "$stale"
    say "pruned old backup: $stale"
  done < <(find "$backup_root" -mindepth 1 -maxdepth 1 -type d | sort | head -n -3)
fi

for name in "${actions[@]}"; do
  say "installing $name at pin ${PIN[$name]}"
  entire plugin install "$name" --pin "${PIN[$name]}" --yes --force
done

if [ "$brain_care" = 1 ]; then
  say "resuming background brain work (entire brain start)"
  ## The store-format check follows the upgrade doc's order (start, then verify). stopped=0 disarms the
  ## EXIT trap on success; on failure the trap re-runs the start, so the paused brain is never stranded.
  entire brain start && stopped=0
  fmt=$(entire brain memories storage status --json 2>/dev/null | jq -r '.format // empty') || fmt=""
  if [ "$fmt" != "repository" ]; then
    printf 'WARNING: brain store format is %q (expected repository post-migration) – check entire brain memories storage status --json and keep the backup\n' "$fmt" >&2
  fi
fi

for name in "${ENTIRE_PLUGINS[@]}"; do
  got=$(entire_installed_version "$name")
  [ "$got" = "${PIN[$name]}" ] || die "$name is at ${got:-nothing} after the install (pin ${PIN[$name]}) – inspect manually"
done
say "entire plugins now at pins:"
for name in "${ENTIRE_PLUGINS[@]}"; do
  say "  $name ${PIN[$name]}"
done
say "next: mise run entire:setup-plugins (refresh the generated agent instruction files, then review + commit)"
