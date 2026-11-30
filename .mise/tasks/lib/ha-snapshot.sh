#!/usr/bin/env bash
#MISE hide=true
#MISE description="⚠️ internal helper (sourced by device tasks, not runnable on its own)"
# Device-state snapshots for restorable deploys: `snapshot_capture` records the device's pre-deploy state
# for one app (every installed copy: version, options, run state, install attributes) as JSON under
# `.mise/state/`, `snapshot_restore` converges the device back onto it (idempotent – safe to re-run, and a
# no-op for anything already matching). The restore reuses the `deploy:registry` task for the reinstall
# (the supervisor only ever installs a store's LATEST version – exact-version restoral is impossible,
# root KNOWLEDGE.md §"Supervisor: app install/update is latest-version only") and the `apply-options` task
# for drifted options. Sourced by `deploy:local --restorable`, `test:live` and `deploy:restore` – call
# `ha_connect <host-arg>` first (sets the contract variables `host` + SSH_OPTS; facts and task semantics:
# skill ha-app-device-testing).

# shellcheck shell=bash
# shellcheck disable=SC2154  # host + SSH_OPTS are set by ha_connect
# shellcheck disable=SC2029  # the remote commands intentionally embed client-side values

snapshot_path() { # snapshot_path <app> <hostname>: the snapshot file path for an app on a named device
  local sanitized
  sanitized=$(printf '%s' "$2" | tr -c 'A-Za-z0-9._-' '_')
  printf '%s/.mise/state/%s@%s.json' "${MISE_PROJECT_ROOT:?}" "$1" "$sanitized"
}

device_hostname() { # device_hostname: the connected device's hostname ('' when unreadable; retried –
  # test:live reads it right after the deploy, before any supervisor-wait of its own)
  local out
  for _ in 1 2 3; do
    out=$(ssh "${SSH_OPTS[@]}" "$host" "ha host info --raw-json" 2>/dev/null | jq -r '.data.hostname // empty') || out=""
    if [ "$out" != "" ]; then
      printf '%s\n' "$out"
      return 0
    fi
    sleep 2
  done
  return 0 # '' – the callers handle the empty case
}

snapshot_find() { # snapshot_find <app>: path of this device's snapshot for the app ('' when none; rc 1 when
  # the device hostname cannot be read – snapshot safety rests on the hostname check)
  local app="$1" hostname f match=""
  hostname=$(device_hostname)
  [ "$hostname" != "" ] || {
    echo "ERROR: cannot read the device hostname (needed to locate its state snapshot)" >&2
    return 1
  }
  for f in "${MISE_PROJECT_ROOT:?}"/.mise/state/"$app"@*.json; do
    [ -f "$f" ] || continue
    if [ "$(jq -r '.device.hostname // empty' "$f")" = "$hostname" ]; then
      [ "$match" = "" ] || {
        echo "ERROR: several snapshots for '$app' on '$hostname': $match and $f – delete all but one" >&2
        return 1
      }
      match="$f"
    fi
  done
  printf '%s\n' "$match"
}

snapshot_capture() { # snapshot_capture <app> [store-apps-json]: record the device's pre-deploy state for the
  # app; prints the snapshot path. The store listing may be passed through (the deploy task has it anyway).
  local app="$1" store="${2:-}" slug local_slug hostname outfile inst_slugs
  slug=$(ha_app_slug "$app")
  local_slug="local_${slug}"
  if [ "$store" = "" ]; then
    store=$(ssh "${SSH_OPTS[@]}" "$host" 'ha store apps --raw-json' 2>/dev/null || true)
  fi
  [ "$store" != "" ] || {
    echo "ERROR: cannot list the app store on $host (the snapshot needs the installed-copy detection)" >&2
    return 1
  }
  jq -e '.data.addons | type == "array"' <<<"$store" >/dev/null || {
    echo "ERROR: the app store listing on $host is unusable – not recording an incomplete snapshot" >&2
    return 1
  }
  hostname=$(device_hostname)
  [ "$hostname" != "" ] || {
    echo "ERROR: cannot read the device hostname (snapshot device verification would be impossible)" >&2
    return 1
  }
  outfile=$(snapshot_path "$app" "$hostname")

  # every installed copy of the app: the local one ('local_<slug>') plus repository installs (suffix match,
  # the same conflict rule deploy:local applies)
  inst_slugs=$(jq -c --arg local "$local_slug" --arg suffix "$slug" \
    '[.data.addons[] | select(.installed == true and (.slug == $local or (.slug | endswith("_" + $suffix)))) | .slug]' \
    <<<"$store") || {
    echo "ERROR: cannot determine the installed copies of '$slug' – not recording an incomplete snapshot" >&2
    return 1
  }

  # per-copy detail in one remote pass over the installed slugs (version, run state, options and the
  # install attributes an uninstall resets – root KNOWLEDGE.md §"Supervisor: install attributes via the
  # REST API"). An unreadable copy aborts the capture: a skeleton entry would make the restore apply
  # empty options over real ones.
  local details
  details=$(printf '%s\n' "$(jq -r '.[]' <<<"$inst_slugs")" | ssh "${SSH_OPTS[@]}" "$host" '
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      raw=$(ha apps info "$s" --raw-json) || raw=""
      detail=""
      if [ -n "$raw" ]; then
        detail=$(printf "%s\n" "$raw" | jq -c --arg s "$s" "{slug: \$s, version: .data.version, state: .data.state, options: (.data.options // null), boot: .data.boot, auto_update: .data.auto_update, watchdog: .data.watchdog, protected: .data.protected, network: .data.network}" 2>/dev/null) || detail=""
      fi
      if [ -n "$detail" ]; then
        printf "%s\n" "$detail"
      else
        jq -cn --arg s "$s" "{slug: \$s, unreadable: true}"
      fi
    done') || {
    echo "ERROR: cannot read the installed copies' details on $host – not recording an incomplete snapshot" >&2
    return 1
  }
  local details_arr
  details_arr=$(jq -cs '.' <<<"$details") || {
    echo "ERROR: cannot parse the installed copies' details – not recording an incomplete snapshot" >&2
    return 1
  }
  if jq -e 'any(.[]; .unreadable == true)' <<<"$details_arr" >/dev/null; then
    echo "ERROR: could not read the details of $(jq -r 'map(select(.unreadable == true) | .slug) | join(", ")' <<<"$details_arr") on $host – not recording an incomplete snapshot" >&2
    return 1
  fi

  local local_json repo_json dir_existed
  if jq -e --arg l "$local_slug" 'map(select(.slug == $l)) | length > 0' <<<"$details_arr" >/dev/null; then
    local_json=$(jq -c --arg l "$local_slug" 'map(select(.slug == $l))[0] + {existed: true}' <<<"$details_arr")
  else
    local_json='{"existed": false}'
  fi
  repo_json=$(jq -c --arg l "$local_slug" 'map(select(.slug != $l))' <<<"$details_arr")
  dir_existed=$(ssh "${SSH_OPTS[@]}" "$host" "test -d '/local_apps/$app' && echo true || echo false") || {
    echo "ERROR: cannot check /local_apps/$app on $host – not recording an incomplete snapshot" >&2
    return 1
  }

  local tmp
  tmp=$(mktemp "${TMPDIR:-/tmp}/ha-snapshot-XXXXXX.json")
  if ! jq -n \
    --arg created "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --arg app "$app" --arg slug "$slug" --arg local_slug "$local_slug" \
    --arg hostname "$hostname" --arg devhost "$host" \
    --argjson dir "$dir_existed" \
    --argjson local "$local_json" --argjson repos "$repo_json" \
    '{schema: 1, created: $created, status: "pending", app: $app, slug: $slug, local_slug: $local_slug,
      device: {hostname: $hostname, host: $devhost}, local_apps_dir_existed: $dir,
      local_install: $local, repo_installs: $repos}' >"$tmp"; then
    rm -f "$tmp"
    echo "ERROR: assembling the state snapshot failed" >&2
    return 1
  fi
  mkdir -p "$(dirname "$outfile")"
  mv "$tmp" "$outfile"
  printf '%s\n' "$outfile"
}

snapshot_restore() { # snapshot_restore <snapshot-file>: converge the device onto the snapshot's recorded
  # state (idempotent). Fails (rc 1) when a step could not be applied – the caller then KEEPS the snapshot
  # for a retry (deploy:restore).
  local file="$1" app slug local_slug
  app=$(jq -r '.app' "$file")
  slug=$(jq -r '.slug' "$file")
  local_slug=$(jq -r '.local_slug' "$file")

  local now_hostname snap_hostname
  snap_hostname=$(jq -r '.device.hostname // empty' "$file")
  now_hostname=$(device_hostname)
  if [ "$now_hostname" != "$snap_hostname" ]; then
    echo "ERROR: the snapshot belongs to device '${snap_hostname:-?}', but '$host' is '${now_hostname:-?}' –" >&2
    echo "       refusing to restore it here. If the device was renamed, delete the snapshot file." >&2
    return 1
  fi

  local store installed_slugs
  store=$(ssh "${SSH_OPTS[@]}" "$host" 'ha store apps --raw-json' 2>/dev/null || true)
  if ! jq -e '.data.addons | type == "array"' <<<"$store" >/dev/null; then
    echo "ERROR: cannot list the app store on $host (needed to see what is installed) – the snapshot stays for a retry" >&2
    return 1
  fi
  installed_slugs=$(jq -c --arg local "$local_slug" --arg suffix "$slug" \
    '[.data.addons[] | select(.installed == true and (.slug == $local or (.slug | endswith("_" + $suffix)))) | .slug]' \
    <<<"$store")

  local repo_json repo_count local_json
  repo_json=$(jq -c '.repo_installs' "$file")
  repo_count=$(jq 'length' <<<"$repo_json")
  local_json=$(jq -c '.local_install' "$file")

  # --- the app was not installed at all: remove everything the run created -------------------------
  if [ "$repo_count" -eq 0 ] && [ "$(jq -r '.existed' <<<"$local_json")" = "false" ]; then
    echo "-- snapshot: the app was not installed before – removing the test install"
    if jq -e --arg s "$local_slug" 'any(. == $s)' <<<"$installed_slugs" >/dev/null; then
      ha_retry 120 ssh "${SSH_OPTS[@]}" "$host" "ha apps uninstall $local_slug" || return 1
    fi
    ssh "${SSH_OPTS[@]}" "$host" "rm -f '/local_apps/$app/.test-options-original.json'"
    if [ "$(jq -r '.local_apps_dir_existed' "$file")" = "false" ]; then
      ssh "${SSH_OPTS[@]}" "$host" "rm -rf '/local_apps/$app'" || return 1
      ha_retry 180 ssh "${SSH_OPTS[@]}" "$host" 'ha store reload' || return 1
    fi
    echo "-- device state restored (nothing of the app remains)"
    return 0
  fi

  # --- a registry copy existed: bring it back (deploy:registry removes the local copy en route) ----
  if [ "$repo_count" -gt 0 ]; then
    if [ "$repo_count" -gt 1 ]; then
      echo "WARNING: the snapshot records $repo_count registry-installed copies of '$app' – restoring only" >&2
      echo "         the first one" >&2
    fi
    local repo_slug
    repo_slug=$(jq -r '.[0].slug' <<<"$repo_json")
    if ! jq -e --arg s "$repo_slug" 'any(. == $s)' <<<"$installed_slugs" >/dev/null; then
      echo "-- restoring the registry-installed copy ($repo_slug) via deploy:registry"
      echo "   (the supervisor installs the store's LATEST version – root KNOWLEDGE.md §\"Supervisor: app"
      echo "    install/update is latest-version only\" –; the snapshotted options and install attributes are"
      echo "    re-applied below)"
      mise run deploy:registry "$app" "$host" --leave-stopped || {
        echo "ERROR: the registry reinstall failed – the snapshot stays for a retry" >&2
        return 1
      }
    else
      echo "-- registry copy $repo_slug already installed"
      if jq -e --arg s "$local_slug" 'any(. == $s)' <<<"$installed_slugs" >/dev/null; then
        echo "ERROR: '$local_slug' and '$repo_slug' are both installed (they conflict on the app's published" >&2
        echo "       port). Uninstall one first, then re-run the restore." >&2
        return 1
      fi
    fi
    ssh "${SSH_OPTS[@]}" "$host" "rm -f '/local_apps/$app/.test-options-original.json'"
    restore_install_state "$app" "$host" "$repo_slug" "$(jq -c '.[0]' <<<"$repo_json")" || return 1
    if [ "$(jq -r '.local_apps_dir_existed' "$file")" = "false" ] \
      && ssh "${SSH_OPTS[@]}" "$host" "test -d '/local_apps/$app'"; then
      echo "-- removing the leftover /local_apps/$app (the snapshot recorded none)"
      ssh "${SSH_OPTS[@]}" "$host" "rm -rf '/local_apps/$app'" || return 1
      ha_retry 180 ssh "${SSH_OPTS[@]}" "$host" 'ha store reload' || return 1
    fi
    echo "-- registry copy restored (version $(ha_app_version "$repo_slug"))"
    return 0
  fi

  # --- only a local copy existed: keep the (now dev-version) install, restore its configuration ----
  if [ "$(jq -r '.existed' <<<"$local_json")" = "true" ]; then
    if ! jq -e --arg s "$local_slug" 'any(. == $s)' <<<"$installed_slugs" >/dev/null; then
      echo "ERROR: the snapshot records a local install of '$app', but '$local_slug' is not installed" >&2
      echo "       anymore – its version cannot be restored (the dev deploy replaced it). Re-deploy it" >&2
      echo "       manually, e.g.: mise run deploy:local $app $host" >&2
      return 1
    fi
    echo "-- the app was locally installed before: keeping the deployed dev version, restoring its state"
    restore_install_state "$app" "$host" "$local_slug" "$(jq -c 'del(.existed)' <<<"$local_json")" || return 1
    echo "-- local install's configuration restored (its version is now the deployed dev version)"
    return 0
  fi

  echo "ERROR: the snapshot records neither a local nor a registry install – cannot converge" >&2
  return 1
}

restore_install_state() { # restore_install_state <app> <host> <slug> <snapshot-install-json>: make one
  # installed copy match its recorded state – install attributes (diff-posted), options (via the
  # apply-options task, only when drifted), run state (started/stopped)
  local app="$1" devhost="$2" slug="$3" snap="$4"
  local want_options now_options want_state state f options_drifted=0

  # install attributes first: the options step below restarts/starts the app, which activates them in
  # the same go – a running app only picks posted attribute changes up at its next (re)start (boot/
  # watchdog/auto_update/network via the options endpoint, protected via /security – root KNOWLEDGE.md
  # §"Supervisor: install attributes via the REST API")
  apply_install_attributes "$slug" "$snap" || return 1

  want_options=$(jq -c '.options // {}' <<<"$snap")
  now_options=$(ha_app_options "$slug")
  [ "$now_options" != "" ] || now_options="{}"
  if [ "$(jq -cS . <<<"$want_options")" != "$(jq -cS . <<<"$now_options")" ]; then
    options_drifted=1
    echo "-- options drifted: applying the snapshotted options to $slug (apply-options)"
    f=$(mktemp "${TMPDIR:-/tmp}/ha-restore-options-XXXXXX.json")
    printf '%s' "$want_options" >"$f"
    if ! mise run apply-options "$app" "$devhost" "$f" --slug "$slug"; then
      rm -f "$f"
      echo "ERROR: applying the snapshotted options to $slug failed" >&2
      return 1
    fi
    rm -f "$f"
  else
    echo "-- options of $slug already match the snapshot"
  fi

  # drifted attributes reach a running app only at its next (re)start – when the options step did not
  # already restart it, restart here so they hold now
  if [ "$ATTRS_CHANGED" -eq 1 ] && [ "$options_drifted" -eq 0 ]; then
    state=$(ha_retry 120 ssh "${SSH_OPTS[@]}" "$devhost" "ha apps info $slug --raw-json" 2>/dev/null \
      | jq -r '.data.state // empty') || state=""
    case "$state" in
      started | startup)
        echo "-- restarting $slug so the restored install attributes take effect"
        ha_retry 120 ssh "${SSH_OPTS[@]}" "$devhost" "ha apps restart $slug" || return 1
        ;;
    esac
  fi

  # run state: recorded "started" stays/becomes started, anything else recorded becomes stopped
  want_state=$(jq -r '.state // ""' <<<"$snap")
  state=$(ha_retry 120 ssh "${SSH_OPTS[@]}" "$devhost" "ha apps info $slug --raw-json" 2>/dev/null \
    | jq -r '.data.state // empty') || state=""
  case "$want_state" in
    started | startup)
      case "$state" in
        started | startup) echo "-- $slug is running (as before)" ;;
        *)
          echo "-- starting $slug (it was running before)"
          ha_app_start "$slug" || return 1
          ;;
      esac
      ;;
    *)
      case "$state" in
        started | startup)
          echo "-- stopping $slug (it was not running before)"
          ha_retry 120 ssh "${SSH_OPTS[@]}" "$devhost" "ha apps stop $slug" || return 1
          ;;
        *) echo "-- $slug is not running (as before, state: ${state:-unknown})" ;;
      esac
      ;;
  esac
}

apply_install_attributes() { # apply_install_attributes <slug> <snapshot-install-json>: diff the install
  # attributes against the device and POST the drifted ones; sets ATTRS_CHANGED=1 when anything was posted
  local slug="$1" snap="$2" want cur body want_protected cur_protected
  ATTRS_CHANGED=0
  want=$(jq -c '{boot: .boot, watchdog: .watchdog, auto_update: .auto_update, network: .network, protected: .protected}' <<<"$snap")
  cur=$(ssh "${SSH_OPTS[@]}" "$host" "ha apps info $slug --raw-json" 2>/dev/null \
    | jq -c '{boot: .data.boot, watchdog: .data.watchdog, auto_update: .data.auto_update, network: .data.network, protected: .data.protected}') || cur="{}"

  # boot/watchdog/auto_update: post when the snapshot has a value and it differs; network: only when the
  # snapshot recorded an object (null/absent means "leave as the fresh install set it"). The val() helper
  # reads via has() – '//' would misread a recorded false as absent.
  body=$(jq -nc --argjson want "$want" --argjson cur "$cur" '
    def val($o; $k): if ($o | has($k)) then $o[$k] else null end;
    reduce ("boot", "watchdog", "auto_update") as $k ({};
      if (val($want; $k) != null and val($want; $k) != val($cur; $k))
      then . + {($k): val($want; $k)} else . end)
    | if ((val($want; "network") | type) == "object" and val($want; "network") != val($cur; "network"))
      then . + {network: val($want; "network")} else . end')
  if [ "$body" != "{}" ]; then
    echo "-- install attributes drifted: posting $(jq -r 'keys | join(", ")' <<<"$body") to $slug"
    sup_post "addons/$slug/options" "$body" || return 1
    ATTRS_CHANGED=1
  fi
  want_protected=""
  jq -e 'has("protected") and .protected != null' <<<"$want" >/dev/null \
    && want_protected=$(jq -r '.protected' <<<"$want")
  cur_protected=""
  jq -e 'has("protected") and .protected != null' <<<"$cur" >/dev/null \
    && cur_protected=$(jq -r '.protected' <<<"$cur")
  if [ "$want_protected" != "" ] && [ "$want_protected" != "$cur_protected" ]; then
    echo "-- 'protected' drifted: posting it to $slug"
    sup_post "addons/$slug/security" "$(jq -nc --argjson p "$want_protected" '{protected: $p}')" || return 1
    ATTRS_CHANGED=1
  fi
  [ "$ATTRS_CHANGED" -eq 0 ] && echo "-- install attributes of $slug already match the snapshot"
  return 0
}

ha_app_version() { # ha_app_version <slug>: the install's current version ('?' when unreadable)
  ssh "${SSH_OPTS[@]}" "$host" "ha apps info $1 --raw-json" 2>/dev/null | jq -r '.data.version // "?"' || printf '?'
}
