#!/usr/bin/env bash
#MISE description="Refresh the entire-generated agent instruction files: runs `entire graph setup --repo <repo root>` and `entire brain setup --no-backfill`, then reports the git state of `.entire/agent-guide.md` and the managed `AGENTS.md` block. Never commits – review and commit the diff yourself. Facts: root `KNOWLEDGE.md` §'Entire: plugin management'."
#USAGE flag "--ci" env="CI" help="Unattended mode (auto-set when the CI environment variable is defined): graph setup with --no-claude-hook, brain setup with --local-only --no-daemon (no prompts, no hosted sync, no watcher install)"

set -euo pipefail

ROOT="${MISE_PROJECT_ROOT:-$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../.." && pwd)}"

say() { printf '%s\n' "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}

## The flag auto-sets from the CI environment (usage env binding); accept the truthy spellings CI systems
## actually use and treat everything else (unset, false, 0) as off.
ci="${usage_ci:-}"
case "$ci" in
  true | 1 | yes | True | TRUE | Yes | YES) ci_mode=1 ;;
  *) ci_mode=0 ;;
esac

command -v entire >/dev/null 2>&1 || die "entire CLI not on PATH"
command -v git >/dev/null 2>&1 || die "git not on PATH"

## Single-flight guard: two concurrent setups would race the guide/block rewrites (same pattern as
## entire:distill).
LOCK="/tmp/entire-setup-plugins-$(printf %s "$ROOT" | cksum | cut -d' ' -f1).lock"
exec 9>"$LOCK"
flock -n 9 || die "another entire:setup-plugins run appears active (lock held: $LOCK)"

graph_args=(--repo "$ROOT")
brain_args=(--no-backfill)
if [ "$ci_mode" = 1 ]; then
  graph_args+=(--no-claude-hook)
  brain_args+=(--local-only --no-daemon)
fi

say "entire graph setup ${graph_args[*]}"
entire graph setup "${graph_args[@]}"

## brain setup takes no --repo flag – it reads the repository from the working directory, so pin it.
say "entire brain setup ${brain_args[*]}"
(
  cd "$ROOT"
  entire brain setup "${brain_args[@]}"
)

## Report: which of the two generated artifacts changed, if any. Drift after a version bump is the
## expected outcome – reported, not failed; the workflow turns the report into a rolling PR.
## CLAUDE.md is a symlink to AGENTS.md (the setups write through it), so it needs no separate tracking.
changed=$(git -C "$ROOT" status --porcelain -- .entire/agent-guide.md AGENTS.md)
if [ "$changed" = "" ]; then
  say "generated agent files unchanged – already in sync with the installed plugins"
else
  say "generated agent files changed:"
  git -C "$ROOT" diff --stat -- .entire/agent-guide.md AGENTS.md
  say "review and commit them (e.g. 'chore: update entire-managed docs'); reload the agents' repository instructions afterwards"
fi
