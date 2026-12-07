#!/usr/bin/env bash
#MISE hide=true
#MISE description="⚠️ internal helper script"
# shellcheck shell=bash
## nfs-server's unit-suite runner, executed INSIDE the app image by .mise/tasks/test/unit.sh. The
## bats suite lives in ./nfs-server/ (mounted read-only at /unit-suite); bats and the assertion
## libraries come from the vendored tree .mise/tasks/test/unit/vendor/ (mounted at /unit-vendor).
## Scope: nfsd-apply's option-validation matrix, exit codes, the --check detection contract, the
## full-apply lifecycle (exports, mirrors, baseline state) and the boot-gated reconciliation; the
## boot lab covers the full server stack end to end. Facts: nfs-server/KNOWLEDGE.md §"Automatic
## mirror refresh (nfsd-watch)", §"Export-cache and fsid semantics".
set -euo pipefail

export PATH="/unit-vendor/bats-core/bin:$PATH"
export BATS_LIB_PATH="/unit-vendor"

command -v bats >/dev/null || {
  echo "bats not found – is .mise/tasks/test/unit/vendor vendored?" >&2
  exit 1
}
exec bats /unit-suite
