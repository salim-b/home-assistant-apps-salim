#!/usr/bin/env bash
#MISE description="Check the ha-blog-apps-review recipe's apps enum against the repository's actual app directories (drift alarm)"
# The enum is the one deliberate hardcoded app list in the blog watch; everything else discovers
# apps dynamically. Runs inside `mise run check`, so adding/removing an app fails the PR gate
# until the recipe's enum is updated.

set -euo pipefail

ROOT="${MISE_PROJECT_ROOT:?}"
RECIPE="$ROOT/.agents/recipes/ha-blog-apps-review.yaml"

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

echo "validate:watch-blog OK"
