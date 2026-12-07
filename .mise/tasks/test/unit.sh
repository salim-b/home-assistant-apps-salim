#!/usr/bin/env bash
#MISE description="Unit tests: per-app script suites executed inside the app image runtime, testing the working-tree rootfs"
#MISE depends="build {{ usage.app }}"
#USAGE arg "[app]" help="App to unit-test (default: all apps with a unit hook)" {
#USAGE   complete run="git ls-files | grep -E '^[^/]+/config.yaml$' | cut -d/ -f1"
#USAGE }

## Per-app suites: .mise/tasks/test/unit/<app>.sh, executed INSIDE the app image – the image only
## provides the runtime under test's real dependencies (bashio, busybox, the app's packages), while
## the app's working-tree rootfs is mounted read-only at /app-rootfs so the current tree is tested,
## not the image copy. A hook may also be a shim delegating to a bats suite in its sibling <app>/
## directory: the suite is mounted read-only at /unit-suite, the vendored bats tooling
## (.mise/tasks/test/unit/vendor, per vendir.yml) at /unit-vendor. The suite runs as root in a
## privileged container: bind-mount scenarios need mount(2), and the scripts' `with-contenv`
## shebang helper needs S6_KEEP_ENV=1 to pass the inherited environment (CACHE_DIR et al.) through
## – root KNOWLEDGE.md §"HA base image: shell gotchas".
## Hook contract mirrors the boot lab's (skill ha-app-lab-testing): convention over configuration,
## hook files never inside the app dir (app-dir contents get copied to devices by deploy).

set -euo pipefail

if [ "${usage_app:-}" != "" ]; then
  apps=("$usage_app")
else
  mapfile -t apps < <(git ls-files | grep -E '^[^/]+/config.yaml$' | cut -d/ -f1 | sort -u)
fi

declare -a hooked=()
for app in "${apps[@]}"; do
  [ -f ".mise/tasks/test/unit/${app}.sh" ] && hooked+=("$app")
done
if [ "${#hooked[@]}" = 0 ]; then
  echo "No unit-test hooks found (.mise/tasks/test/unit/<app>.sh) – nothing to do."
  exit 0
fi

repo_root=$(git rev-parse --show-toplevel)

## Vendored bats tooling (shared across bats-based hooks) and per-app bats suites are mounted
## read-only only when present – hooks must tolerate their absence with a clear diagnostic.
vendor_mount=()
if [ -d ".mise/tasks/test/unit/vendor" ]; then
  vendor_mount=(-v "$repo_root/.mise/tasks/test/unit/vendor:/unit-vendor:ro")
fi

## The `build` dependency (declared in the #MISE header) rebuilds stale/missing images first; this
## preflight only guards `mise run test:unit --skip-deps` runs against docker's raw "no such image"
## error mid-run (same pattern as the boot lab).
missing=()
for app in "${hooked[@]}"; do
  version=$(yq -r '.version' "$app/config.yaml")
  docker image inspect "local/$app:$version" >/dev/null 2>&1 || missing+=("$app")
done
if [ "${#missing[@]}" -gt 0 ]; then
  echo "ERROR: no repo-built image for: ${missing[*]}" >&2
  if [ "${#missing[@]}" -eq 1 ]; then
    echo "       build it first: mise run build ${missing[0]}" >&2
  else
    echo "       build them first: mise run build" >&2
  fi
  exit 1
fi

start=$SECONDS
ts() { echo "[t+$((SECONDS - start))s] $1"; }

fails=0
for app in "${hooked[@]}"; do
  version=$(yq -r '.version' "$app/config.yaml")
  ts "-- unit tests: $app (runtime: local/$app:$version, code: $app/rootfs mounted at /app-rootfs)"
  suite_mount=()
  if [ -d ".mise/tasks/test/unit/$app" ]; then
    suite_mount=(-v "$repo_root/.mise/tasks/test/unit/$app:/unit-suite:ro")
  fi
  if out=$(docker run --rm --privileged \
    -e S6_KEEP_ENV=1 \
    -v "$repo_root/$app/rootfs:/app-rootfs:ro" \
    -v "$repo_root/.mise/tasks/test/unit/$app.sh:/unit-hook.sh:ro" \
    "${suite_mount[@]}" \
    "${vendor_mount[@]}" \
    --entrypoint /bin/bash \
    "local/$app:$version" /unit-hook.sh 2>&1); then
    echo "$out"
    ts "-- $app: unit tests passed"
  else
    rc=$?
    echo "$out"
    ts "-- $app: unit tests FAILED (exit $rc)"
    fails=$((fails + 1))
  fi
done

if [ "$fails" -gt 0 ]; then
  echo "ERROR: $fails app(s) failed their unit tests" >&2
  exit 1
fi
