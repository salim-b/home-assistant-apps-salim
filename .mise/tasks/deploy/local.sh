#!/usr/bin/env bash
#MISE description="Deploy an app to a real HAOS device: copy to `/local_apps`, install/update/rebuild as needed and ensure it's running"
#USAGE arg "<app>" help="App to deploy (repo subfolder name)" {
#USAGE   complete run="git ls-files | grep -E '^[^/]+/config.yaml$' | cut -d/ -f1"
#USAGE }
#USAGE arg "<host>" help="SSH target of the Home Assistant OS device, e.g. `root@homeassistant.local` or just `homeassistant.local` (bare host defaults to `root`)"
#USAGE flag "--replace" help="Uninstall an existing repository-installed copy of the app before deploying"
#USAGE flag "--restorable" help="Record the device's pre-deploy state in a snapshot file under `.mise/state/` before the deploy touches the device: a failed deploy restores it automatically; a successful one leaves the snapshot for `deploy:restore` to restore on demand. A pending snapshot blocks the next restorable deploy – restore or delete it first."
#USAGE flag "--config <mode>" help="""
#USAGE   Fate of the previous app installation's options:
#USAGE   - `migrate`: carry the repository-installed copy's options over to the local install (filtered to the target's schema); only effective with `--replace`
#USAGE   - `reset`: wipe the local install's options; it runs with the app's `config.yaml` default options afterwards
#USAGE   - ***unset*** (default): leave the local install's options untouched unless the app is `--replace`d (options do not survive an uninstall, so the backup file keeps the only copy)
#USAGE """ {
#USAGE   choices "migrate" "reset"
#USAGE }
# shellcheck disable=SC2029  # remote commands intentionally embed client-side values ($local_slug)

set -euo pipefail

app="${usage_app:?}"

CONFIG_MODE="${usage_config:-}"
case "$CONFIG_MODE" in
  "" | migrate | reset) ;;
  *)
    echo "ERROR: invalid --config value '${CONFIG_MODE}' (valid: migrate, reset)" >&2
    exit 1
    ;;
esac

# shellcheck source=.mise/tasks/lib/ssh-ha.sh
source "$MISE_PROJECT_ROOT/.mise/tasks/lib/ssh-ha.sh"
# shellcheck source=.mise/tasks/lib/ha-snapshot.sh
source "$MISE_PROJECT_ROOT/.mise/tasks/lib/ha-snapshot.sh"
ha_connect "${usage_host:?}"
slug=$(ha_app_slug "$app")
version=$(yq -r '.version' "$app/config.yaml")
local_slug="local_${slug}"
wait_supervisor

SNAPSHOT_FILE=""   # this deploy's pre-deploy snapshot ('' when not restorable or a kept one is the target)
SNAPSHOT_TARGET="" # a deliberately kept (--keep) snapshot from an earlier run, still the restore target

deploy_exit_restore() { # failure self-heal: converge the device back onto the recorded device state –
  # this deploy's own snapshot, or a kept one it left as the restore target. On deploy success nothing
  # is restored here: the snapshot stays what deploy:restore and test:live restore.
  [ "${DEPLOY_OK:-}" = "true" ] && return 0
  local target="${SNAPSHOT_FILE:-${SNAPSHOT_TARGET:-}}"
  [ "$target" != "" ] || return 0
  echo "WARNING: the deploy failed after mutating the device – restoring the recorded device state" >&2
  if snapshot_restore "$target"; then
    rm -f "$target"
    echo "-- recorded device state restored"
  else
    echo "WARNING: the restore did not fully converge – the snapshot stays at $target" >&2
    echo "         retry with: mise run deploy:restore $app ${usage_host:?}" >&2
  fi
}

snapshot_ensure() { # write the pre-deploy snapshot once, right before the first device mutation
  [ "${usage_restorable:-false}" = "true" ] || return 0
  [ "${SNAPSHOT_FILE:-}" != "" ] && return 0
  [ "${SNAPSHOT_TARGET:-}" != "" ] && return 0 # a kept snapshot remains the restore target
  SNAPSHOT_FILE=$(snapshot_capture "$app" "$store_apps") || exit 1
  echo "-- pre-deploy device state recorded: $SNAPSHOT_FILE"
  echo "   (restore later: mise run deploy:restore $app ${usage_host:?})"
}

# An un-converged pending snapshot from an earlier run must be resolved first (the device may still
# deviate from it – ignoring it would record the deviation as the new "original" state); a deliberately
# kept one stays the restore target and this deploy records nothing new.
if [ "${usage_restorable:-false}" = "true" ]; then
  trap deploy_exit_restore EXIT
  stale=$(snapshot_find "$app") || exit 1
  if [ "$stale" != "" ]; then
    case "$(jq -r '.status // "pending"' "$stale")" in
      kept)
        SNAPSHOT_TARGET="$stale"
        echo "-- note: a kept device-state snapshot exists ($stale) – it stays the restore target;"
        echo "        this deploy records no new snapshot (restore: mise run deploy:restore $app ${usage_host:?})"
        ;;
      *)
        echo "ERROR: an un-restored device-state snapshot exists: $stale" >&2
        echo "       (an earlier test:live/deploy run ended without restoring the device state)" >&2
        echo "       Converge the device to it first:  mise run deploy:restore $app ${usage_host:?}" >&2
        echo "       – or, if the device is already in the desired state, delete the file." >&2
        exit 1
        ;;
    esac
  fi
fi

echo "== deploying $app v$version to $host (store slug: $local_slug) =="

# Repository installs get the hashed store slug
# (fact: root KNOWLEDGE.md §"Supervisor: store slugs (in-app documentation links)");
# a second installation would conflict on the published port, so refuse (or --replace). Matching by
# slug suffix instead of reproducing the hash keeps working when the app moves between repositories.
store_apps=$(ssh "${SSH_OPTS[@]}" "$host" 'ha store apps --raw-json' 2>/dev/null || true)
repo_installs=$(echo "$store_apps" | jq -c --arg slug "$slug" --arg local "$local_slug" \
  '[.data.addons[] | select(.installed == true and .slug != $local and (.slug | endswith("_" + $slug)))]' 2>/dev/null || true)
if [ "$repo_installs" != "" ] && [ "$repo_installs" != "[]" ]; then
  mapfile -t repo_slugs < <(echo "$repo_installs" | jq -r '.[].slug')
  echo "-- repository-installed copy of '$app' found on $host:"
  echo "$repo_installs" | jq -r '.[] | "  - \(.slug) (installed version \(.version))"'
  if [ "${usage_replace:-false}" = "true" ]; then
    echo "-- --replace given: uninstalling the repository-installed copy first"
    # --- hickory-dns: uninstalling the store copy can cut the DEVICE's own DNS ---------------------------------
    # (the store reload and the local image build below need DNS – device_resolves_through_self)
    if [ "$app" = "hickory-dns" ]; then
      rc=0
      device_resolves_through_self || rc=$?
      case "$rc" in
        0)
          echo "   WARNING: the device itself resolves through the hickory-dns app being uninstalled below (its"
          echo "            configured DNS servers include the device's own IP). Without it the device has no DNS"
          echo "            left: the store reload and the local install's on-device image build will fail, and the"
          echo "            device – plus any LAN client using it as a resolver – ends up with broken DNS. Re-point"
          echo "            the device's DNS servers first (router DHCP or the HA network settings)."
          printf '   Are you sure you want to continue? (yes/no) '
          if ! read -r reply </dev/tty; then
            echo >&2
            echo "ERROR: aborted (no answer read) – nothing was changed on the device." >&2
            exit 1
          fi
          case "${reply,,}" in
            yes | y) ;;
            *)
              echo "-- aborted – nothing was changed on the device."
              exit 1
              ;;
          esac
          ;;
        2) echo "-- (could not determine the device's DNS servers – skipping the DNS-outage check)" ;;
      esac
    fi
    snapshot_ensure # before the first device mutation (the uninstall below)
    for repo_slug in "${repo_slugs[@]}"; do
      # Options die with the uninstall – back them up first (--config migrate additionally carries them over).
      repo_opts=$(ha_app_options "$repo_slug")
      if [ "$repo_opts" != "" ] && [ "$repo_opts" != "{}" ]; then
        if [ "${usage_restorable:-false}" = "true" ]; then
          echo "-- options of $repo_slug recorded in the pre-deploy snapshot"
        else
          echo "-- options of $repo_slug backed up locally: $(ha_backup_options "$app" "$repo_opts")"
        fi
        [ "$CONFIG_MODE" = "migrate" ] && MIGRATE_OPTIONS="$repo_opts"
      fi
      ha_retry 120 ssh "${SSH_OPTS[@]}" "$host" "ha apps uninstall $repo_slug"
    done
  else
    echo "ERROR: two installations would conflict on the app's published port. Uninstall it first, e.g." >&2
    echo "       \`ssh $host 'ha apps uninstall ${repo_slugs[0]}'\` – or re-run with \`--replace\`." >&2
    exit 1
  fi
fi

echo "-- copying app folder to /local_apps (removing existing copy first)"
snapshot_ensure # restorable deploys without a replaced registry copy: still record the pre-deploy state
ssh "${SSH_OPTS[@]}" "$host" 'mkdir -p /local_apps'
ssh "${SSH_OPTS[@]}" "$host" "rm -rf /local_apps/$app"
scp -r "${SSH_OPTS[@]}" "$app" "$host:/local_apps/"

# DEVICE copy only: the Supervisor must build locally instead of pulling GHCR (an image-based app
# would never rebuild) – see .agents/skills/ha-app-device-testing.
if ssh "${SSH_OPTS[@]}" "$host" \
  "sed -i 's|^image:|#image:|' /local_apps/$app/config.yaml && grep -q '^#image:' /local_apps/$app/config.yaml"; then
  echo "-- commented out top-level 'image:' key in the device copy (forces local build)"
else
  echo "-- no top-level 'image:' key in config.yaml (apps without one always build locally)"
fi

# --- device-copy only: pin FROM refs to the device-arch manifest digest -----------------------
# A digest-pinned FROM makes the supervisor's build resolve the base image from the device's local
# store, skipping the registry-metadata DNS path that fails on devices whose resolver answers are
# source-mismatched for container clients (root KNOWLEDGE.md §"Supervisor: DNS resolution chain
# (CoreDNS)"). Digests are resolved HERE, where DNS works; refs that cannot be resolved keep their
# tag form. ghcr.io only – Docker Hub is banned from app Dockerfiles.
bf_path="/local_apps/$app/Dockerfile"
bf_content=$(ssh "${SSH_OPTS[@]}" "$host" "cat '$bf_path' 2>/dev/null") || bf_content=""
bf_arch=$(ssh "${SSH_OPTS[@]}" "$host" 'uname -m' 2>/dev/null) || bf_arch=""
case "$bf_arch" in
  aarch64)
    bf_docker_arch=arm64
    bf_variant=""
    ;;
  x86_64)
    bf_docker_arch=amd64
    bf_variant=""
    ;;
  armv7*)
    bf_docker_arch=arm
    bf_variant=v7
    ;;
  armv6*)
    bf_docker_arch=arm
    bf_variant=v6
    ;;
  *) bf_docker_arch="" ;;
esac
bf_pinned=0
if [ "$bf_content" != "" ] && [ "$bf_docker_arch" != "" ]; then
  bf_new=$bf_content
  while IFS= read -r bf_from; do
    [ "$bf_from" != "" ] || continue
    case "$bf_from" in *@sha256:* | scratch) continue ;; esac
    bf_ref=$bf_from
    bf_var=$(sed -n 's/^\${\([A-Za-z_][A-Za-z0-9_]*\)}$/\1/p' <<<"$bf_from")
    if [ "$bf_var" != "" ]; then
      bf_ref=$(sed -n -E "s/^[[:space:]]*ARG[[:space:]]+$bf_var=\"?([^\"[:space:]]+).*$/\1/p" <<<"$bf_content" | head -1)
      [ "$bf_ref" != "" ] || continue
    fi
    case "$bf_ref" in
      */*) ;;
      *) continue ;;
    esac
    [ "${bf_ref%%/*}" = "ghcr.io" ] || continue
    bf_repo_path=${bf_ref#*/}
    case "$bf_repo_path" in
      *:*)
        bf_repo=${bf_repo_path%:*}
        bf_tag=${bf_repo_path##*:}
        ;;
      *) continue ;;
    esac
    bf_token=$(curl -fsSL "https://ghcr.io/token?service=ghcr.io&scope=repository:${bf_repo}:pull" 2>/dev/null | jq -r '.token // empty') || bf_token=""
    bf_digest=""
    if [ "$bf_token" != "" ]; then
      bf_body=$(mktemp)
      bf_headers=$(mktemp)
      if curl -fsSL -o "$bf_body" -D "$bf_headers" \
        -H "Authorization: Bearer $bf_token" \
        -H 'Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json' \
        "https://ghcr.io/v2/${bf_repo}/manifests/${bf_tag}"; then
        if jq -e 'has("manifests")' "$bf_body" >/dev/null 2>&1; then
          if [ "$bf_variant" = "" ]; then
            bf_digest=$(jq -r --arg arch "$bf_docker_arch" '.manifests[] | select(.platform.architecture == $arch) | .digest' "$bf_body" | head -1)
          else
            bf_digest=$(jq -r --arg arch "$bf_docker_arch" --arg variant "$bf_variant" \
              '.manifests[] | select(.platform.architecture == $arch and (.platform.variant // "") == $variant) | .digest' "$bf_body" | head -1)
          fi
        else
          bf_digest=$(awk 'tolower($1) == "docker-content-digest:" {print $2}' "$bf_headers" | tr -d '\r')
        fi
      fi
      rm -f "$bf_body" "$bf_headers"
    fi
    if [ "$bf_digest" = "" ]; then
      echo "   (could not resolve the $bf_docker_arch manifest digest of $bf_ref – FROM keeps its tag form)"
      continue
    fi
    bf_new=$(awk -v ref="$bf_from" -v pinned="ghcr.io/${bf_repo}@${bf_digest}" \
      '{ for (i = 2; i <= NF; i++) if ($i == ref) { $i = pinned; break } } { print }' <<<"$bf_new")
    bf_pinned=1
  done < <(sed -n -E 's/^[[:space:]]*FROM[[:space:]]+(--[a-z-]+=[^[:space:]]+[[:space:]]+)?([^[:space:]]+).*/\2/p' <<<"$bf_content" | sort -u)
  if [ "$bf_pinned" = 1 ]; then
    printf '%s\n' "$bf_new" | ssh "${SSH_OPTS[@]}" "$host" "cat > '$bf_path'"
    echo "-- pinned FROM refs to $bf_docker_arch manifest digests in the device copy (skips the registry-metadata DNS path)"
  fi
fi

echo "-- reloading app store metadata (rescans /local_apps; that only happens on store reload/boot)"
ha_retry 180 ssh "${SSH_OPTS[@]}" "$host" 'ha store reload'

store_info=$(ssh "${SSH_OPTS[@]}" "$host" "ha apps info $local_slug --raw-json" 2>/dev/null || true)
if [ "$store_info" = "" ] || ! echo "$store_info" | jq -e '.result == "ok"' >/dev/null 2>&1; then
  echo "ERROR: $local_slug not found in the app store after reload." >&2
  echo "       Usually the device-side app config is invalid – check the Supervisor logs." >&2
  exit 1
fi

installed_version=$(echo "$store_info" | jq -r '.data.version // empty')
if [ "$installed_version" = "" ]; then
  echo "-- not installed yet: installing"
  ha_retry 900 ssh "${SSH_OPTS[@]}" "$host" "ha apps install $local_slug"
  action="installed"
elif [ "$installed_version" != "$version" ]; then
  echo "-- version changed ($installed_version -> $version): updating"
  ha_retry 900 ssh "${SSH_OPTS[@]}" "$host" "ha apps update $local_slug"
  action="updated"
else
  echo "-- version unchanged ($version): rebuilding image"
  ha_retry 900 ssh "${SSH_OPTS[@]}" "$host" "ha apps rebuild --force $local_slug"
  action="rebuilt"
fi

# --- --config handling -------------------------------------------------------
# Stored options are user data (survive update/rebuild); POSTed options apply at the app's next
# start – restart after posting. Reset posts the config.yaml DEFAULTS, never {} (rejected for
# schemas with required keys; the defaults always satisfy it) – see .agents/skills/ha-app-device-testing.
if [ "$CONFIG_MODE" = "reset" ]; then
  old=$(ha_app_options "$local_slug")
  if [ "$old" != "" ] && [ "$old" != "{}" ]; then
    echo "-- --config reset: previous options backed up locally: $(ha_backup_options "$app" "$old")"
  fi
  ha_post_options "$local_slug" "$(yq -o json '.options' "$app/config.yaml" | jq -c .)" \
    || {
      echo "ERROR: resetting the options failed (the previous options are backed up above)" >&2
      exit 1
    }
  echo "-- --config reset: options set to the app's default options"
  ha_retry 120 ssh "${SSH_OPTS[@]}" "$host" "ha apps restart $local_slug"
fi
if [ "$CONFIG_MODE" = "migrate" ] && [ "${MIGRATE_OPTIONS:-}" != "" ]; then
  echo "-- --config migrate: applying the replaced copy's options (filtered to the app's schema)"
  filtered=$(ha_filter_options "$MIGRATE_OPTIONS" "$local_slug")
  dropped=$(ha_dropped_keys "$MIGRATE_OPTIONS" "$local_slug")
  [ "$dropped" != "" ] && echo "   (dropped, unknown to the app's schema: $dropped)"
  if [ "$filtered" != "{}" ]; then
    ha_post_options "$local_slug" "$filtered" \
      || {
        echo "ERROR: migrating the options failed (the replaced copy's options are backed up above)" >&2
        exit 1
      }
    echo "-- options migrated"
    ha_retry 120 ssh "${SSH_OPTS[@]}" "$host" "ha apps restart $local_slug"
  else
    echo "-- (no options left after filtering – nothing to migrate)"
  fi
fi

state=$(ssh "${SSH_OPTS[@]}" "$host" "ha apps info $local_slug --raw-json" 2>/dev/null \
  | jq -r '.data.state // empty') || state=""
case "$state" in
  started | startup) ;;
  *)
    echo "-- ensuring app is started (install never auto-starts; update/rebuild only restart when it was running)"
    ha_app_start "$local_slug"
    ;;
esac
state=$(ssh "${SSH_OPTS[@]}" "$host" "ha apps info $local_slug --raw-json" 2>/dev/null \
  | jq -r '.data.state // empty') || state=""

echo "-- $action $local_slug v$version (state: $state)"

DEPLOY_OK=true
echo "deploy:local OK"
