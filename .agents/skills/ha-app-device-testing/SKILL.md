---
name: ha-app-device-testing
description: How to verify Home Assistant apps on a real HAOS device – the deploy:local/deploy:registry/apply-options/test:live
  tasks, stored-options fate and backups, and the per-app live-test hook contract. Use when the user asks for on-device
  testing or when lab verification is insufficient.
---

# Device testing

Tasks: `mise run deploy:local`, `mise run deploy:registry`, `mise run deploy:restore`, `mise run apply-options`,
`mise run test:live`, `mise run hd-idle:regen-drives.md`. Usage and flags via `mise run <task> --help` – not duplicated
here. Device access over SSH only on explicit user request (skill `ha-app-workflow`); otherwise hand the user exact
commands to run.

## Semantics that outlive the flags

- **Remote evidence model**: SSH sessions run inside the Terminal & SSH app, not the HAOS host (facts: root
  `KNOWLEDGE.md` §"Device SSH: sessions run in the Terminal & SSH app") – assert process/socket-level behavior from the
  app's own log and network behavior from client probes on the dev host.

- **Stored options are user data**: `config.yaml` default changes never reach existing installs (facts: root
  `KNOWLEDGE.md` §"Supervisor: option schema quirks").

- **An uninstall purges stored options** in every case, so a reinstall always runs the app's default options (facts:
  root `KNOWLEDGE.md` §"Supervisor: option schema quirks"). Any option set that would die with an uninstall is archived
  to a local backup file first (path printed) – that backup is the only surviving copy.

- **`apply-options`** applies a JSON (or YAML) options file to an installed copy as its complete options –
  schema-filtered with dropped keys reported (facts: root `KNOWLEDGE.md` §"Supervisor: option schema quirks"), with the
  copy's current options backed up locally first (path printed).

- **Deploy tasks build from your working tree, not GHCR** (they comment out the top-level `image:` key in the
  *device-side* `config.yaml` copy, and pin the copy's `FROM` refs to the device-arch manifest digests so the on-device
  build skips its DNS-broken registry-metadata path) and refuse on a conflicting repository-installed copy – facts: root
  `KNOWLEDGE.md` §"Deploy tasks: local builds and store-copy conflicts", §"Supervisor: DNS resolution chain (CoreDNS)".

## test:live specifics

- Deploys (forwarding `--replace`) plus live checks, then **fully restores the device's pre-test state** on every exit
  path: the deploy runs with `--restorable`, which snapshots every installed copy of the app (version, options, run
  state, install attributes) into `.mise/state/<app>@<hostname>.json` before the first mutation, and the harness's EXIT
  trap converges the device back onto it (implementation: `.mise/tasks/lib/ha-snapshot.sh`). What the restore does per
  recorded state: a registry-installed copy is reinstalled via `deploy:registry --leave-stopped` (the store's LATEST
  version – exact-version restoral is impossible, facts: root `KNOWLEDGE.md` §"Supervisor: app install/update is
  latest-version only") with options via `apply-options` (only when drifted) and attributes
  (boot/watchdog/auto-update/protected/ports) diff-posted, and a leftover `/local_apps/<app>` folder is removed when
  none existed before; a locally installed copy is kept at the dev version with its options/state/attributes restored;
  an app that was not installed is removed completely (including the `/local_apps/<app>` folder). `--keep` opts out (dev
  version stays; the snapshot is kept for a later `mise run deploy:restore <app> <host>`, which performs the same
  convergence manually).
- `deploy:local --restorable` also self-heals: a deploy that fails after its first mutation converges the device back
  onto the snapshot. An un-converged *pending* snapshot makes the next restorable deploy refuse (run `deploy:restore`
  first, or delete the file if the device is already in the desired state); a *kept* one stays the restore target.
- `--test-options` applies the app's test options (`.mise/tasks/test/live/<app>.yaml`, top-level key override) to the
  device app for the run only, with an options backup restored on exit. When the snapshot records no pre-existing local
  install – a replaced registry copy or a fresh device – that options restore is skipped (the install is removed anyway)
  and the device-side backup file is dropped with it.
- Per-app hook: `.mise/tasks/test/live/<app>.sh` with the contract `live_prepare`, optional `live_cleanup` (undo
  `live_prepare`'s device mutations – e.g. nfs-server removes the share dirs it created and restores chowned
  pre-existing dirs' ownership, consulting `LIVE_ORIGINAL_OPTIONS`), `live_runtime_check`, `LIVE_*` vars – analogous to
  the lab hooks (skill `ha-app-lab-testing`). Apps without a hook get deploy plus state-wait only.
- Hooks may define their own env knobs; example: hd-idle's `LIVE_HDIDLE_LABEL_GLOB` selects the drives to exercise by
  filesystem label and generates the test options on the fly. Not restorable by automation: the operator-paced rename
  check (`LIVE_HDIDLE_RENAME_DISK`) moves a physical drive.
- The deploy runs as a mise `depends` edge with native arg forwarding (`{{ usage.* }}` templates; `--replace`
  conditionally and `--restorable` unconditionally via Tera templates). `mise tasks deps` hides the edge while the
  templates are unresolved (mise skips usage-templated deps until args are known); `mise run --dry-run` shows the
  rendered deploy command. Verified against released mise 2026.10.6, 2026.10.21 and 2026.10.23 (feature added upstream
  2026.4, jdx/mise#8893; its historical silent-drop bug for omitted optional values, jdx/mise#13569, was fixed before
  2026.10.6).
