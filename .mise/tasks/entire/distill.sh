#!/usr/bin/env bash
#MISE description="Guarded entire-brain distillation: distills ONLY derivably-pending sessions (one pinned per-session run each, failed sessions retried twice), then hands the new-fact delta to the brain-dedup goose recipe for hygiene, and finalizes with 'refresh delta'. Never runs a bare/cached-blind distill: with a cold distill cache that would re-extract already-curated sessions (the duplicate-flood trap)."
#USAGE flag "--dry-run" help="Pre-flight only: CLI distill totals, derived pending set, cross-checks – no distill, no backup, no spend"
#USAGE flag "--session <session>" help="Distill only this session id (deliberate one-off, same pinned invocation), then still run the delta snapshot + dedup recipe + finalize over the result"

set -euo pipefail

## Hard rule (root cause of the 2026-11 duplicate flood): never vary agent/model/effort across
## distill runs of the same corpus. The cache KEY is parameter-free (branch/session), but the
## skip decision compares fingerprints whose cache salt hashes the run parameters (agent, model,
## effort, prompts, threshold) – varying any of them invalidates every cached session, so the
## next run re-distills the whole corpus, --session runs included. Source-verified: entire-brain
## v0.6.0 internal/cli/distill_cmd.go (distillCacheSalt feeds distillFingerprintForSession), 2026-12-01.
## Pin codex + low here and in any manual run.
DISTILL_AGENT=codex
DISTILL_EFFORT=low

ROOT="${MISE_PROJECT_ROOT:?}"
RECIPE="$ROOT/.agents/recipes/brain-dedup.yaml"

say() { printf '%s\n' "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}
## Rollback guidance for a failed/unknown dedup state. The re-derive note matters because the
## task's pending derivation marks the run's sessions done – it will never re-distill them.
rollback_hint() {
  say "       rollback: cp '$PRE_DEDUP_BAK' '$STORE' && entire brain memories sync" >&2
  say "       (the restore also discards this run's newly distilled facts – re-derive any of them later with: entire brain distill --session <id> --agent=$DISTILL_AGENT --effort=$DISTILL_EFFORT --force)" >&2
}

command -v entire >/dev/null 2>&1 || die "entire CLI not on PATH"
command -v goose >/dev/null 2>&1 || die "goose CLI not on PATH"
command -v jq >/dev/null 2>&1 || die "jq not on PATH"
[ -f "$RECIPE" ] || die "brain-dedup recipe missing: $RECIPE"

## Single-flight guard: concurrent runs would distill the same pending sessions twice and mint
## duplicate facts – the exact flood this task exists to prevent. The lock is held for the whole
## run (fd 9 stays open) and auto-released on exit.
LOCK="/tmp/entire-distill-$(printf %s "$ROOT" | cksum | cut -d' ' -f1).lock"
exec 9>"$LOCK"
flock -n 9 || die "another entire:distill run appears active (lock held: $LOCK)"

## Env-relative store discovery (works in whichever environment invokes the task); the CLI is the
## only source of truth for the paths – never hardcode them.
IFS=$'\t' read -r BRAIN repo_root < <(entire brain status --json | jq -r '[.brain.path, .repo.root] | @tsv') || true
[ -d "$BRAIN" ] || die "brain dir not found: '$BRAIN' (run from the repo? is 'entire brain status' healthy?)"
[ "$repo_root" = "$ROOT" ] || die "brain repo root '$repo_root' != task project root '$ROOT'"
MANIFEST="$BRAIN/manifest.json"
CACHE="$BRAIN/facts/distill-cache.json"
STORE="$BRAIN/facts/store.json"
for f in "$MANIFEST" "$CACHE" "$STORE"; do
  [ -f "$f" ] || die "missing brain file: $f"
done

DRY_RUN="${usage_dry_run:-false}"
ONE_SESSION="${usage_session:-}"

## Step 1 – pre-flight totals. 'entire brain distill --dry-run' is zero-spend by design (no agent
## call). Its cached/to_distill view reads only the cache, which cannot distinguish "pending"
## from "distilled-but-evicted" – that is what step 2's derivation is for.
read -r dry_total dry_cached dry_todo < <(
  entire brain distill --dry-run --json | jq -r '[.sessions, .cached_sessions, .sessions_to_distill] | @tsv'
) || true
[ "$dry_total" != "" ] || die "could not parse 'entire brain distill --dry-run --json'"
say "CLI distill view: units=$dry_total cached=$dry_cached to_distill=$dry_todo (cache-blind: see pending derivation below)"

## Step 2 – derive the pending set at SESSION level.
##   U: every session id in the manifest (one unit per session × branch).
##   D: sessions known distilled – distill-cache keys ('<branch>/<session>', any entry means the
##      session completed distillation once) plus the provenance of store facts, tombstones
##      included: a session whose every fact was curated away counts as distilled – re-distilling
##      it would resurrect exactly what the hygiene pass removed.
##   P: U minus D – each is distilled by exactly one pinned per-session run (the fast path covers
##      all branch units of that session).
U="$(jq -r '.sessions[] | .session_id' "$MANIFEST" | sort -u | sed '/^$/d')"
D="$(
  {
    jq -r '.sessions | keys[] | sub(".*/"; "")' "$CACHE"
    jq -r '.records[] | .provenance[]?.session_id // empty' "$STORE"
  } | sort -u | sed '/^$/d'
)"
P="$(comm -23 <(printf '%s\n' "$U") <(printf '%s\n' "$D") | sed '/^$/d')"

u_count="$(printf '%s\n' "$U" | sed '/^$/d' | wc -l)"
d_count="$(printf '%s\n' "$D" | sed '/^$/d' | wc -l)"
p_count="$(printf '%s\n' "$P" | sed '/^$/d' | wc -l)"
say "derived: sessions_total=$u_count distilled_seen=$d_count pending=$p_count"

manifest_units="$(jq '.sessions | length' "$MANIFEST")"
[ "$manifest_units" = "$dry_total" ] \
  || say "WARNING: manifest units ($manifest_units) != dry-run units ($dry_total) – manifest changed mid-run?" >&2

## Cross-check the derivation against 'brain status' (unit-level, cache-based; warn-only).
cached_keys="$(jq '.sessions | length' "$CACHE")"
pending_units=$((manifest_units - cached_keys))
status_line="$(entire brain status | grep -Eo '[0-9]+/[0-9]+ distilled, [0-9]+ pending' | head -1 || true)"
status_pending="$(printf '%s' "$status_line" | sed -E 's/.*distilled, ([0-9]+) pending/\1/')"
case "$status_pending" in
  '' | *[!0-9]*) say "WARNING: could not parse the status pending count from: $status_line" >&2 ;;
  *)
    if [ "$status_pending" != "$pending_units" ]; then
      say "WARNING: status reports $status_pending pending units, cache math says $pending_units – cache/status drift?" >&2
    fi
    ;;
esac

## Session-level pendingness leaves residue by design: units whose session was distilled on
## another branch. They are NOT re-distilled (that is the whole point); surface the count.
P_FILE="$(mktemp)"
trap 'rm -f "$P_FILE"' EXIT
printf '%s\n' "$P" | sed '/^$/d' >"$P_FILE"
p_json="$(sed '/^$/d' "$P_FILE" | jq -R . | jq -s -c .)"
units_in_p="$(jq -r --argjson p "$p_json" '[.sessions[] | select(.session_id == $p[])] | length' "$MANIFEST")"
if [ "$pending_units" -gt "$units_in_p" ]; then
  say "note: $((pending_units - units_in_p)) pending unit(s) belong to session(s) already distilled on another branch – left alone (session-level rule)"
fi

## --session sanity: refuse ids the manifest has never heard of (typo protection, zero spend).
if [ "$ONE_SESSION" != "" ]; then
  if ! printf '%s\n' "$U" | grep -Fxq "$ONE_SESSION"; then
    die "session '$ONE_SESSION' is not in the manifest – typo? (very new session: run 'entire brain refresh' first)"
  fi
  if printf '%s\n' "$D" | grep -Fxq "$ONE_SESSION"; then
    say "WARNING: session '$ONE_SESSION' already looks distilled (cache/provenance) – expect a cache-hit no-op; the dedup pass catches anything that slips through" >&2
  fi
fi

## Recovery surface: a dedup pass that died mid-recipe (crash, turn exhaustion) leaves a delta
## file without a report, and a STOP-AND-ASK verdict leaves one unresolved – in both cases the
## delta's facts are distilled but never fully hygiene-checked, and their sessions no longer
## appear in P. Surface both instead of letting the gap pass silently; a manual re-run over the
## same delta file is safe (already-retracted ids surface as ALREADY-RETRACTED).
warn_stale() { # warn_stale <delta-file> <ts> <reason>
  say "WARNING: $3: $1 – re-run the dedup pass manually:" >&2
  say "  GOOSE_MODE=auto goose run --recipe '$RECIPE' --params 'delta_file=$1' --params 'store_backup=/tmp/store-backup-$2-pre-dedup.json' --params 'report_file=${1%.txt}.dedup-report.md' --no-session" >&2
}
for stale in /tmp/brain-delta-[0-9]*.txt; do
  [ -f "$stale" ] || continue
  ## An empty delta carries nothing to hygiene-check (defensive – current task runs no longer
  ## write one, older ones may have).
  [ -s "$stale" ] || continue
  stale_ts="${stale#/tmp/brain-delta-}"
  stale_ts="${stale_ts%.txt}"
  ## Only the delta file itself (ts = digits plus the 'T' separator); the recipe's artifact
  ## siblings share the prefix and would otherwise match with garbled reconstructed names.
  case "$stale_ts" in *[!0-9T]*) continue ;; esac
  report="${stale%.txt}.dedup-report.md"
  if [ -f "$report" ] && [ "$(head -1 "$report")" = "VERDICT: OK" ]; then
    continue
  fi
  if [ -f "$report" ]; then
    warn_stale "$stale" "$stale_ts" "dedup pass ended unresolved ($(head -1 "$report"))"
  else
    warn_stale "$stale" "$stale_ts" "stale delta without a dedup report (facts distilled but never hygiene-checked)"
  fi
done

## Step 3 – guard.
if [ "$DRY_RUN" = "true" ]; then
  if [ "$ONE_SESSION" != "" ]; then
    say "dry-run: ignoring --session $ONE_SESSION (no distill in dry-run mode)"
  fi
  say "pending sessions (P):"
  if [ "$p_count" -eq 0 ]; then
    say "  (none – everything derivable is distilled)"
  else
    sed 's/^/  /' "$P_FILE"
  fi
  say "dry-run: stopping before any distill (zero spend)"
  exit 0
fi

if [ "$ONE_SESSION" = "" ] && [ "$p_count" -eq 0 ]; then
  say "nothing to distill – no pending sessions (P is empty)"
  exit 0
fi

## Step 4 – the distill loop: one pinned per-session run each; a failed session is retried at
## most twice (chunk failures are designed to be retried on the next run); permanent failures
## abort the run cleanly (completed sessions drop out of P automatically on re-run).
ts="$(date +%Y%m%dT%H%M%S)"
PRE_DISTILL_BAK="/tmp/store-backup-$ts-pre-distill.json"
cp "$STORE" "$PRE_DISTILL_BAK"
say "pre-distill store backup: $PRE_DISTILL_BAK"
before_ids="$(jq -r '.records[] | select(.status != "retracted") | .id' "$STORE" | sort | sed '/^$/d')"
before_retracted="$(jq -r '.records[] | select(.status == "retracted") | .id' "$STORE" | sort | sed '/^$/d')"

mapfile -t P_IDS < <(sed '/^$/d' "$P_FILE")
if [ "$ONE_SESSION" != "" ]; then
  P_IDS=("$ONE_SESSION")
fi

declare -a FAILED=()
for id in "${P_IDS[@]}"; do
  ok=0
  for attempt in {1..3}; do
    say "-- distill session $id (attempt $attempt of 3, agent=$DISTILL_AGENT effort=$DISTILL_EFFORT)"
    if entire brain distill --session "$id" --agent="$DISTILL_AGENT" --effort="$DISTILL_EFFORT"; then
      ## Post-check: the dry-run view is cache-blind, so success is read from the artifacts a
      ## completed run leaves behind – a cache key for the session, or provenance on a live
      ## fact it contributed.
      cache_hit="$(jq -r --arg id "$id" '[.sessions | keys[] | select(endswith("/" + $id))] | length > 0' "$CACHE")"
      prov_hit="$(
        jq -r --arg id "$id" \
          '[.records[] | select(.status != "retracted") | .provenance[]?.session_id // empty] | index($id) != null' \
          "$STORE"
      )"
      if [ "$cache_hit" = "true" ] || [ "$prov_hit" = "true" ]; then
        ok=1
        break
      fi
      say "   distill exited 0 but left no cache/provenance marker – retrying" >&2
    else
      say "   distill run failed – retrying" >&2
    fi
  done
  if [ "$ok" -ne 1 ]; then
    FAILED+=("$id")
    say "PERMANENT FAILURE: session $id after 3 attempts (continuing with the rest; dedup still runs over what succeeded)" >&2
  fi
done

## Step 5 – delta snapshot (new live fact ids – active or candidate) + the pre-dedup rollback point.
after_ids="$(jq -r '.records[] | select(.status != "retracted") | .id' "$STORE" | sort | sed '/^$/d')"
delta_file="/tmp/brain-delta-$ts.txt"
comm -13 <(printf '%s\n' "$before_ids") <(printf '%s\n' "$after_ids") >"$delta_file"
delta_count="$(sed '/^$/d' "$delta_file" | wc -l)"
## Upstream's reconcile adjudication retracts pre-existing cluster losers during distillation –
## invisible in the delta (which captures new live ids only). Surface them for transparency.
after_retracted="$(jq -r '.records[] | select(.status == "retracted") | .id' "$STORE" | sort | sed '/^$/d')"
reconcile_retracted="$(comm -13 <(printf '%s\n' "$before_retracted") <(printf '%s\n' "$after_retracted") | sed '/^$/d')"
reconcile_count="$(printf '%s\n' "$reconcile_retracted" | sed '/^$/d' | wc -l)"
if [ "$reconcile_count" -gt 0 ]; then
  printf '%s\n' "$reconcile_retracted" | sed '/^$/d' >"/tmp/brain-reconcile-retracted-$ts.txt"
  say "note: $reconcile_count pre-existing fact(s) retracted during distillation (upstream reconcile adjudication, outside the dedup delta) -> /tmp/brain-reconcile-retracted-$ts.txt"
fi
if [ "$delta_count" -eq 0 ]; then
  ## An empty delta must not linger: the recovery loop would flag it as report-less forever.
  rm -f "$delta_file"
  say "delta: empty – nothing new to hygiene-check"
else
  say "delta: $delta_count new active fact(s) -> $delta_file"
  PRE_DEDUP_BAK="/tmp/store-backup-$ts-pre-dedup.json"
  cp "$STORE" "$PRE_DEDUP_BAK"
  say "pre-dedup store backup: $PRE_DEDUP_BAK"
fi

## Step 6 – dedup/hygiene pass over the delta only, headless. --no-session skips goose's own
## session file but not entire's recording (the wrapper records every goose run in
## .entire/metadata) – those sessions never join the distill corpus, though: corpus membership
## follows checkpoint refs, which a headless no-commit run does not create (observed 2026-12-02:
## the first run's meta-sessions are recorded but absent from the manifest after a full
## refresh). The recipe's report file carries a VERDICT first line; the task gates on both the
## goose exit code and that verdict.
rc=0
report="${delta_file%.txt}.dedup-report.md"
if [ "$delta_count" -gt 0 ]; then
  say "-- invoking brain-dedup recipe over $delta_count fact(s)"
  if ! GOOSE_MODE=auto goose run --recipe "$RECIPE" \
    --params "delta_file=$delta_file" \
    --params "store_backup=$PRE_DEDUP_BAK" \
    --params "report_file=$report" \
    --no-session; then
    rc=1
    say "ERROR: brain-dedup recipe run failed (goose exit != 0)" >&2
    rollback_hint
  fi
  if [ "$rc" -eq 0 ]; then
    if [ ! -f "$report" ]; then
      rc=1
      say "ERROR: recipe wrote no report at $report – treat as failed" >&2
      rollback_hint
    else
      verdict="$(head -1 "$report")"
      case "$verdict" in
        "VERDICT: OK") say "dedup verdict: OK – report: $report" ;;
        "VERDICT: STOP-AND-ASK"*)
          rc=1
          say "ERROR: dedup verdict: $verdict" >&2
          say "       report: $report" >&2
          say "       re-run the pass manually once resolved (safe – already-retracted ids surface as ALREADY-RETRACTED):" >&2
          say "         GOOSE_MODE=auto goose run --recipe '$RECIPE' --params 'delta_file=$delta_file' --params 'store_backup=$PRE_DEDUP_BAK' --params 'report_file=$report' --no-session" >&2
          say "       if the stop happened after mutations, the report leads with the restore command – follow it" >&2
          ;;
        *)
          rc=1
          say "ERROR: dedup verdict: $verdict" >&2
          say "       report: $report" >&2
          rollback_hint
          ;;
      esac
    fi
  fi
else
  say "delta is empty – no dedup pass needed"
fi

## Step 7 – finalize (deterministic, no agent tokens).
if [ "$rc" -eq 0 ]; then
  say "-- finalize: entire brain refresh delta"
  if ! entire brain refresh delta; then
    say "WARNING: 'refresh delta' failed (non-fatal – the next watch/delta tick catches up)" >&2
  fi
  entire brain memories status
fi

if [ "${#FAILED[@]}" -gt 0 ]; then
  say "ERROR: ${#FAILED[@]} session(s) failed permanently: ${FAILED[*]} – re-run the task to retry (completed sessions drop out of the pending set automatically)" >&2
  exit 1
fi
exit "$rc"
