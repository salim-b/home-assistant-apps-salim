#!/usr/bin/env bash
#MISE description="Watch the HA contributors blog ('apps' RSS category): convert new posts to Markdown and review each headless with the ha-blog-apps-review goose recipe (LLM token spend only for new posts). Records verdicts in .github/ha-blog-watch.json, prints a Markdown summary (appended to GITHUB_STEP_SUMMARY when set), sets GITHUB_OUTPUT counters, optionally writes machine-readable verdicts."
#MISE tools = { "github:aaif-goose/goose" = "1.61.1", "github:letmutex/htmd-cli" = "0.5.6", "conda:xee-rust" = "0.1.6" }
#USAGE flag "--dry-run" help="Fetch and diff only: no recipe runs, no state update – lists what would be processed"
#USAGE flag "--seed" help="Mark ALL unprocessed 'apps' posts as processed without recipe runs (backlog absorption)"
#USAGE flag "--limit <n>" help="Process at most <n> new posts this run, newest first (default: all)"
#USAGE flag "--verdicts-out <file>" help="Write per-post verdict/error records as a JSON array to <file> (CI machine input)"

set -euo pipefail

ROOT="${MISE_PROJECT_ROOT:?}"
RECIPE="$ROOT/.agents/recipes/ha-blog-apps-review.yaml"
STATE="$ROOT/.github/ha-blog-watch.json"
FEED_URL="https://contributors.home-assistant.io/blog/rss.xml"

say() { printf '%s\n' "$*"; }
die() {
  printf 'ERROR: %s\n' "$*" >&2
  exit 1
}
md_escape() { # md_escape <text> – escape Markdown link-text/table-cell metacharacters
  printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/\[/\\[/g' -e 's/\]/\\]/g' -e 's/|/\\|/g'
}
html_escape() { # html_escape <text> – escape HTML text/attribute metacharacters
  printf '%s' "$1" | sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g' -e 's/"/\&quot;/g'
}
date_part() { # date_part <rfc3339> – the YYYY-MM-DD part, for human-readable tables
  printf '%s' "${1%%T*}"
}

for tool in curl xee htmd goose jq yq; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool not on PATH"
done
[ -f "$RECIPE" ] || die "recipe missing: $RECIPE"

DRY_RUN="${usage_dry_run:-false}"
SEED="${usage_seed:-false}"
LIMIT="${usage_limit:-}"
VERDICTS_OUT="${usage_verdicts_out:-}"
if [ "$LIMIT" != "" ]; then
  case "$LIMIT" in
    '' | *[!0-9]*) die "--limit must be a positive integer: '$LIMIT'" ;;
  esac
fi
# The state file starts empty; --seed (explicit operator intent) creates it, a plain run refuses
# (a missing state on a review run is a mistake, not a fresh start).
if [ ! -f "$STATE" ]; then
  if [ "$SEED" = "true" ]; then
    printf '{\n  "version": 1,\n  "posts": {}\n}\n' >"$STATE"
  else
    die "state file missing: $STATE (run watch-blog --seed once to create it)"
  fi
fi

export GOOSE_MODE=auto
# Pin provider/model from the recipe settings – the single source of truth – so CI needs only the
# provider key and local runs cannot drift to the session's active provider.
provider="$(yq '.settings.goose_provider // ""' "$RECIPE")"
if [ "$provider" != "" ]; then
  export GOOSE_PROVIDER="$provider"
fi
model="$(yq '.settings.goose_model // ""' "$RECIPE")"
if [ "$model" != "" ]; then
  export GOOSE_MODEL="$model"
fi
if [ "${KEENABLE_API_KEY:-}" = "" ]; then
  say "note: KEENABLE_API_KEY not set – the recipe's keenable web-search extension is unusable (the recipe falls back to curl)"
fi

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

## Feed fetch + 'apps'-category extraction via xee XPath. The feed is one complete RSS document
## (no pagination); items arrive newest first. xee prints the sequence as a JSONiq-style
## parenthesized list; the tab delimiters must be escaped for JSON validity and are decoded back
## by jq (normalize-space() guarantees no whitespace runs – hence no tabs – inside the fields).
say "-- fetching $FEED_URL"
curl -fsSL --max-time 60 "$FEED_URL" -o "$WORK/feed.xml" || die "fetching the feed failed"
xee xpath "//item[category = 'apps']/concat(normalize-space(link), codepoints-to-string(9), normalize-space(pubDate), codepoints-to-string(9), normalize-space(title))" \
  "$WORK/feed.xml" >"$WORK/items.raw" || die "xee xpath over the feed failed"
sed -e 's/\t/\\t/g' -e '1s/^[[:space:]]*(/[/;' -e '$s/)[[:space:]]*$/]/;' "$WORK/items.raw" \
  | jq -r 'if type == "array" then .[] else . end' >"$WORK/items.tsv" \
  || die "parsing the xee extraction failed (feed format or xee serialization changed?)"
feed_count="$(xee xpath "count(//item[category = 'apps'])" "$WORK/feed.xml")"
tsv_count="$(wc -l <"$WORK/items.tsv" | tr -d ' ')"
if [ "$tsv_count" != "$feed_count" ]; then
  die "extracted $tsv_count item(s) but the feed declares $feed_count 'apps' item(s)"
fi
if [ "$tsv_count" -eq 0 ]; then
  die "no 'apps' items in the feed – category renamed or feed format changed?"
fi

## Diff against the processed URLs (feed order = newest first).
declare -A seen=()
while IFS= read -r url; do
  if [ "$url" != "" ]; then
    seen["$url"]=1
  fi
done < <(jq -r '.posts | keys[]' "$STATE")
: >"$WORK/pending.tsv"
new_count=0
while IFS=$'\t' read -r -u 3 link pubdate title; do
  if [ "$link" = "" ]; then
    continue
  fi
  if [ "${seen[$link]:-}" != "" ]; then
    continue
  fi
  if [ "$SEED" != "true" ] && [ "$LIMIT" != "" ] && [ "$new_count" -ge "$LIMIT" ]; then
    break
  fi
  ## The feed carries RFC 822 pubDates; the state stores RFC 3339 (harmonized with processed_at).
  if ! pubdate="$(date -u -d "$pubdate" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null)" || [ "$pubdate" = "" ]; then
    die "cannot parse the feed pubDate into RFC 3339 – feed format changed?"
  fi
  printf '%s\t%s\t%s\n' "$link" "$pubdate" "$title" >>"$WORK/pending.tsv"
  new_count=$((new_count + 1))
done 3<"$WORK/items.tsv"

relevant_count=0
actionable_count=0
fail_count=0
state_wrote=0
printf '| Published | Post | Relevant | Actionable | Apps |\n|---|---|---|---|---|\n' >"$WORK/table.md"
: >"$WORK/details.md"
: >"$WORK/failures.md"
: >"$WORK/verdicts.jsonl"

seed_entry() { # seed_entry <link> <pubdate> <title> – mark one post processed without a review
  local now
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq --arg url "$1" --arg title "$3" --arg pub "$2" --arg now "$now" \
    '.posts[$url] = {title: $title, published: $pub, processed_at: $now, seeded: true}
      | .posts |= (to_entries | sort_by(.key) | from_entries)' "$STATE" >"$WORK/state.new" \
    || die "state update failed for $1"
  mv "$WORK/state.new" "$STATE"
  state_wrote=1
}

verdict_invariant() { # verdict_invariant <verdict-json> – prints OK or the violated invariant
  jq -r '
    if (.is_actionable and (.is_relevant | not)) then "is_actionable without is_relevant"
    elif (.is_relevant and (.report | length) == 0) then "is_relevant without a report"
    elif ((.is_relevant | not) and (.apps | length) > 0) then "apps named while not relevant"
    elif (.is_relevant and (.apps | length) == 0) then "is_relevant without affected apps"
    else "OK" end' <<<"$1"
}

record_failure() { # record_failure <link> <pubdate> <title> <reason>
  fail_count=$((fail_count + 1))
  say "   FAILED: $4" >&2
  printf '%s\t%s\n' "$1" "$4" >>"$WORK/failures.tsv"
  jq -cn --arg url "$1" --arg title "$3" --arg pub "$2" --arg error "$4" \
    '{url: $url, title: $title, published: $pub, error: $error}' >>"$WORK/verdicts.jsonl"
  printf '| [%s](%s) | %s |\n' "$(md_escape "$3")" "$(md_escape "$1")" "$(md_escape "$4")" \
    >>"$WORK/failures.md"
}

record_verdict() { # record_verdict <link> <pubdate> <title> <verdict-json (compact)>
  local rel act apps_json report now
  rel="$(jq -r '.is_relevant' <<<"$4")"
  act="$(jq -r '.is_actionable' <<<"$4")"
  apps_json="$(jq -c '.apps' <<<"$4")"
  report="$(jq -r '.report' <<<"$4")"
  now="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  jq --arg url "$1" --arg title "$3" --arg pub "$2" --arg now "$now" \
    --argjson rel "$rel" --argjson act "$act" --argjson apps "$apps_json" \
    '.posts[$url] = {title: $title, published: $pub, processed_at: $now,
        is_relevant: $rel, is_actionable: $act, apps: $apps}
      | .posts |= (to_entries | sort_by(.key) | from_entries)' "$STATE" >"$WORK/state.new" \
    || die "state update failed for $1"
  mv "$WORK/state.new" "$STATE"
  state_wrote=1
  jq -cn --arg url "$1" --arg title "$3" --arg pub "$2" --arg report "$report" \
    --argjson rel "$rel" --argjson act "$act" --argjson apps "$apps_json" \
    '{url: $url, title: $title, published: $pub, is_relevant: $rel,
      is_actionable: $act, apps: $apps, report: $report}' >>"$WORK/verdicts.jsonl"
  if [ "$rel" = "true" ]; then
    relevant_count=$((relevant_count + 1))
  fi
  if [ "$act" = "true" ]; then
    actionable_count=$((actionable_count + 1))
  fi
  printf '| %s | [%s](%s) | %s | %s | %s |\n' \
    "$(html_escape "$(date_part "$2")")" "$(md_escape "$3")" "$(md_escape "$1")" "$rel" "$act" \
    "$(printf '%s' "$apps_json" | jq -r 'if length == 0 then "–" else join(", ") end')" \
    >>"$WORK/table.md"
  if [ "$rel" = "true" ]; then
    {
      printf '<details>\n<summary><a href="%s">%s</a> – %s</summary>\n\n%s\n\n</details>\n\n' \
        "$(html_escape "$1")" "$(html_escape "$3")" "$(html_escape "$(date_part "$2")")" "$report"
    } >>"$WORK/details.md"
  fi
}

post_no=0
while IFS=$'\t' read -r -u 3 link pubdate title; do
  post_no=$((post_no + 1))
  if [ "$DRY_RUN" = "true" ]; then
    kind="pending (dry-run)"
    if [ "$SEED" = "true" ]; then
      kind="pending (dry-run seed)"
    fi
    printf '| %s | [%s](%s) | %s | – | – |\n' \
      "$(html_escape "$(date_part "$pubdate")")" "$(md_escape "$title")" "$(md_escape "$link")" \
      "$kind" >>"$WORK/table.md"
    if [ "$SEED" = "true" ]; then
      say "-- would seed: $title ($link)"
    else
      say "-- would review: $title ($link)"
    fi
    continue
  fi
  if [ "$SEED" = "true" ]; then
    seed_entry "$link" "$pubdate" "$title"
    say "-- seeded: $title"
    printf '| %s | [%s](%s) | seeded | – | – |\n' \
      "$(html_escape "$(date_part "$pubdate")")" "$(md_escape "$title")" "$(md_escape "$link")" \
      >>"$WORK/table.md"
    continue
  fi
  say "-- reviewing [$post_no/$new_count]: $title"
  postdir="$WORK/post-$post_no"
  mkdir -p "$postdir"
  if ! curl -fsSL --max-time 60 "$link" -o "$postdir/post.html"; then
    record_failure "$link" "$pubdate" "$title" "download failed"
    continue
  fi
  if ! htmd --ignored-tags="head,script,style,header" --heading-style=setex \
    "$postdir/post.html" >"$postdir/post.md"; then
    record_failure "$link" "$pubdate" "$title" "htmd conversion failed"
    continue
  fi
  verdict=""
  reason=""
  for attempt in 1 2; do
    say "   recipe run (attempt $attempt of 2)"
    if ! timeout 900 goose run --recipe "$RECIPE" --no-session --quiet --output-format=json \
      --params "markdown_file=$postdir/post.md" \
      --params "post_url=$link" \
      --params "post_title=$title" \
      >"$postdir/result.json" 2>"$postdir/goose.err"; then
      reason="goose run failed: $(tail -n 1 "$postdir/goose.err")"
      continue
    fi
    if ! verdict="$(jq --raw-output --compact-output '
        select(.metadata.status == "completed")
          // error("goose run failed: status=\(.metadata.status)")
        | .messages[-1].content[0].text
        | try fromjson catch error("final output is not valid JSON: \(.)")
        | if type == "object" and has("is_relevant") and has("is_actionable")
            and has("apps") and has("report") then .
          else error("final output does not carry the schema fields: \(.)")
          end' "$postdir/result.json" 2>"$postdir/jq.err")"; then
      reason="verdict extraction failed: $(head -n 1 "$postdir/jq.err")"
      verdict=""
      continue
    fi
    invariant="$(verdict_invariant "$verdict")"
    if [ "$invariant" = "OK" ]; then
      reason=""
      break
    fi
    reason="recipe verdict violates its contract: $invariant"
    verdict=""
  done
  if [ "$verdict" = "" ]; then
    if [ "$reason" = "" ]; then
      reason="unknown failure"
    fi
    record_failure "$link" "$pubdate" "$title" "$reason"
    continue
  fi
  record_verdict "$link" "$pubdate" "$title" "$verdict"
done 3<"$WORK/pending.tsv"

## Summary: stdout always, GITHUB_STEP_SUMMARY when present.
SUMMARY="$WORK/summary.md"
{
  printf '## HA contributors blog watch – %s\n\n' "$(date -u +%Y-%m-%d)"
  if [ "$new_count" -eq 0 ]; then
    printf "No new posts in the contributors blog's \`apps\` category (%s processed to date).\n" \
      "$(jq '.posts | length' "$STATE")"
  else
    if [ "$SEED" = "true" ] && [ "$DRY_RUN" != "true" ]; then
      printf 'Seeded %s post(s) as already processed (no review runs).\n\n' "$new_count"
    elif [ "$DRY_RUN" != "true" ]; then
      printf '**%s new** post(s): %s relevant, %s actionable, %s failed.\n\n' \
        "$new_count" "$relevant_count" "$actionable_count" "$fail_count"
    else
      printf '%s post(s) pending (dry-run – nothing processed).\n\n' "$new_count"
    fi
    cat "$WORK/table.md"
    printf '\n'
    if [ -s "$WORK/details.md" ]; then
      printf '### Reports\n\n'
      cat "$WORK/details.md"
    fi
    if [ -s "$WORK/failures.md" ]; then
      printf '### Failed reviews (left unprocessed – retried next run)\n\n'
      printf '| Post | Reason |\n|---|---|\n'
      cat "$WORK/failures.md"
      printf '\n'
    fi
  fi
} >"$SUMMARY"
cat "$SUMMARY"
if [ "${GITHUB_STEP_SUMMARY:-}" != "" ]; then
  cat "$SUMMARY" >>"$GITHUB_STEP_SUMMARY"
fi

if [ "${GITHUB_OUTPUT:-}" != "" ]; then
  if [ "$state_wrote" = "1" ]; then
    state_changed="true"
  else
    state_changed="false"
  fi
  {
    printf 'new=%s\n' "$new_count"
    printf 'relevant=%s\n' "$relevant_count"
    printf 'actionable=%s\n' "$actionable_count"
    printf 'failed=%s\n' "$fail_count"
    printf 'state_changed=%s\n' "$state_changed"
  } >>"$GITHUB_OUTPUT"
fi

if [ "$VERDICTS_OUT" != "" ]; then
  mkdir -p "$(dirname "$VERDICTS_OUT")"
  jq -s '.' "$WORK/verdicts.jsonl" >"$VERDICTS_OUT" || die "writing $VERDICTS_OUT failed"
fi

if [ "$fail_count" -gt 0 ]; then
  exit 1
fi
