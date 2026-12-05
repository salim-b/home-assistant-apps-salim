#!/usr/bin/env bash
#MISE description="Check the ha-blog-apps-review recipe's apps enum against the repository's actual app directories (drift alarm)"
# The enum is the one deliberate hardcoded app list in the blog watch; everything else discovers
# apps dynamically. Runs inside `mise run check`, so adding/removing an app fails the PR gate
# until the recipe's enum is updated.

set -euo pipefail

ROOT="${MISE_PROJECT_ROOT:?}"
RECIPE="$ROOT/.agents/recipes/ha-blog-apps-review.yaml"
STATE="$ROOT/.github/ha-blog-watch.json"

command -v yq >/dev/null 2>&1 || {
  echo "ERROR: yq not on PATH" >&2
  exit 1
}

enum="$(yq -r '.response.json_schema.properties.apps.items.enum[]' "$RECIPE" | sort)"
if [ "$enum" = "" ]; then
  echo "ERROR: $RECIPE has no apps enum under response.json_schema.properties.apps.items" >&2
  exit 1
fi
actual="$(find "$ROOT" -mindepth 2 -maxdepth 2 -name config.yaml -not -path '*/.*' -printf '%h\n' \
  | sed "s|^$ROOT/||" | sort)"
if [ "$enum" != "$actual" ]; then
  echo "ERROR: the ha-blog-apps-review recipe's apps enum diverges from the repository's app directories:" >&2
  diff <(printf '%s\n' "$actual") <(printf '%s\n' "$enum") >&2 || true
  echo "       update the enum (and, if needed, the recipe's app guidance) when adding or removing an app" >&2
  exit 1
fi

## Timestamp contract: both datetime fields are RFC 3339 UTC – `published` is the feed's
## RFC 822 pubDate converted at ingest, `processed_at` the processing moment.
if [ ! -f "$STATE" ]; then
  echo "ERROR: state file missing: $STATE" >&2
  exit 1
fi
bad="$(jq -r '
  [.posts | to_entries[]
    | (.value.published // "") as $p | (.value.processed_at // "") as $t
    | select((($p | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))
      and ($t | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$"))) | not)
    | .key] | sort | join(", ")' "$STATE")"
if [ "$bad" != "" ]; then
  echo "ERROR: state file timestamps violate the RFC 3339 contract: $bad" >&2
  exit 1
fi

echo "validate:watch-blog OK"
