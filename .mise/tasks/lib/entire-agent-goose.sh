#!/usr/bin/env bash
#MISE hide=true
#MISE description="⚠️ internal helper (sourced by the entire-agent-goose pin tasks, not runnable on its own)"
# Sourced by bump/entire-agent-goose.sh and validate/entire-agent-goose-pin.sh (why: .agents/skills/ha-app-tooling,
# Renovate section).

# shellcheck shell=bash

EAG_REPO="entireio/external-agents"
EAG_PATH="agents/entire-agent-goose"

# GitHub API GET with optional auth: CI passes GH_TOKEN/GITHUB_TOKEN (the shared runner IP would exhaust the
# anonymous 60 req/hr limit), local runs fall back to anonymous – two calls per task run.
eag_gh_api() { # eag_gh_api <path>: GET https://api.github.com/$1 on stdout
  local token
  token=${GH_TOKEN:-${GITHUB_TOKEN:-}}
  # --retry-all-errors: TLS resets (the common runner blip) are not in curl's default transient set.
  local -a curl_args=(-fsSL --max-time 30 --retry 2 --retry-all-errors)
  if [ "$token" != "" ]; then
    curl_args+=(-H "Authorization: Bearer $token")
  fi
  curl "${curl_args[@]}" "https://api.github.com/$1"
}

# Latest commit on the default branch touching the module subtree: the pin tracks it so the pseudo-version
# identifies the latest module content change. (go derives a pseudo-version from the queried commit itself,
# even one that doesn't touch the subtree – verified via go list – so a non-path pin would be non-canonical.)
eag_resolve_commit() { # eag_resolve_commit [sha]: latest path commit, or the given commit (any SHA prefix);
  #                      sets eag_sha (full 40-char) + eag_time (committer date, ISO-8601 Z)
  local json
  if [ "$1" = "" ]; then
    json=$(eag_gh_api "repos/$EAG_REPO/commits?path=$EAG_PATH&per_page=1") || return 1
    eag_sha=$(jq -r '.[0].sha // empty' <<<"$json")
    eag_time=$(jq -r '.[0].commit.committer.date // empty' <<<"$json")
  else
    json=$(eag_gh_api "repos/$EAG_REPO/commits/$1") || return 1
    eag_sha=$(jq -r '.sha // empty' <<<"$json")
    eag_time=$(jq -r '.commit.committer.date // empty' <<<"$json")
  fi
  [ "$eag_sha" != "" ] && [ "$eag_time" != "" ]
}

# Pseudo-version for a commit: v0.0.0-<committer time, UTC compact>-<12-char SHA> – the canonical form while the
# module has no tags (eag_module_has_tags guards the base; post-tag commits would take the latest tag as base).
eag_pseudo_version() { # eag_pseudo_version <sha> <committer-time>: print the pseudo-version
  local ts
  ts=$(date -u -d "$2" +%Y%m%d%H%M%S)
  echo "v0.0.0-$ts-${1:0:12}"
}

# Whether the module has version tags: go versions a nested module only from tags named <module-path>/vX.Y.Z
# (repo-level tags don't version it) – with any such tag, go resolves the module to real semver, the pin switches
# to real semver, the Renovate enabled:false packageRule is dropped, and these pseudo-version tasks refuse.
eag_module_has_tags() { # eag_module_has_tags: exit 0 when the upstream repo has tags at the module path
  local refs
  refs=$(eag_gh_api "repos/$EAG_REPO/git/matching-refs/tags/$EAG_PATH/v") || return 1
  [ "$(jq 'length' <<<"$refs")" -gt 0 ]
}

# The pinned pseudo-version from mise.toml – the v0.0.0- shape is unique to this entry. Yields empty when the
# pin is absent or no longer pseudo-version-shaped (never fails: the tasks report an empty result).
eag_current_pin() { # eag_current_pin: print the pinned version (empty when absent), e.g. v0.0.0-20260912195008-9b268b339e17
  rg -A1 'entire-agent-goose/cmd/entire-agent-goose" = \{' mise.toml \
    | rg -o 'v0\.0\.0-[0-9]{14}-[0-9a-f]{12}' || true
}
