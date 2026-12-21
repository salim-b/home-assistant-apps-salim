# Development knowledge (repository-wide)

Non-obvious facts and gotchas that apply to **Home Assistant apps in general** – supervisor behaviors, AppArmor, the HA
base image, HAOS specifics – for human developers and agents alike. Procedures (how to do things step by step) live in
the skills under `.agents/skills/` (see AGENTS.md §"Skills"); app-specific facts in `<app>/KNOWLEDGE.md`; open work
items in `TODO.md`.

Facts about version-sensitive components (supervisor, AppArmor, HAOS kernels) cite their source (URL plus ref) and must
be re-verified before relying on them for new work (skill `ha-app-workflow`). Supervisor facts below were verified at
refs 2026.09.3–2026.11.0 (Renovate keeps the `mise.toml` `supervisor_ref` pin fresh – re-check against the current pin
when relying on them), some at specific refs as noted.

## Supervisor: app security rating

`supervisor/apps/utils.py::rating_security` starts at **5** (1–8 clamp) and adjusts:

- AppArmor: disabled −1 / custom profile **+1** (not +2 – easy to miscount)
- Ingress +2; *else* no host network **and no published ports** +2; *else* supervisor-auth-API access +1
- signed +1 – **unreachable**: `AppModel.signed` is a hardcoded `False` stub ("Currently no signing support"; supervisor
  2026.09.3 and 2026.10.1). Images may well be cosign-signed (our CI does keyless signing), but the supervisor cannot
  credit it – treat signing as supply-chain hygiene only.
- High-risk capabilities −1 (a single deduction for the whole branch): `BPF`, `CHECKPOINT_RESTORE`, `DAC_READ_SEARCH`,
  `NET_ADMIN`, `NET_RAW`, `PERFMON`, `SYS_ADMIN`, `SYS_MODULE`, `SYS_PTRACE`, `SYS_RAWIO` – or `kernel_modules: true`
- `hassio_role` manager/admin −1/−2
- host networks −1 (net) / −2 (pid) / −1 (uts + `SYS_ADMIN`)
- docker-API access or `full_access` → **forced to 1** – and `full_access` (with docker API / host PID) requires
  protection mode to be disabled by the user, which the `privileged` capability list does not (only those keys are gated
  by protection mode; host UTS is granted regardless; supervisor `docker/app.py`).

Store listing vs. installed app can differ by the AppArmor +1 – expected, not a device quirk: `AppModel.apparmor`
(supervisor `apps/model.py`) returns `SECURITY_PROFILE` only when a profile *for this app is already installed on the
host* (`sys_host.apparmor.exists(slug)` checks the supervisor's AppArmor profile store, filled during app
install/update). A store-listed app has no profile on the host yet → `SECURITY_DEFAULT` → the branch contributes 0 → the
store shows one less than the installed rating. Hosts without AppArmor support don't show different ratings; they reject
installing such apps outright (`UnsupportedReason.APPARMOR`).

- App containers run **without seccomp** (`DockerInterface.security_opt`: "Disable Seccomp / We don't support it
  official and it causes problems on some types of host systems", supervisor `docker/interface.py` 2026.10.2) – so no
  `no_new_privs` from a seccomp policy. The Docker default capability set is only trimmed by opt-in feature flags:
  `APP_DROP_NET_RAW` (NET_RAW) and `APP_REDUCED_CAPABILITIES` (`REDUCED_CAPABILITIES_DROP` = AUDIT_WRITE, MKNOD, SETFCAP
  – `docker/const.py`). Capabilities outside those lists (`setuid`/`setgid`/`setpcap`/`net_bind_service` among them)
  survive every flag – apps relying on them need no `privileged:` entries.

## Supervisor: option schema quirks

- `match(...)` regexes in `config.yaml` schema fields use voluptuous `Match` (*start-anchored `re.match` semantics, not
  fullmatch*) – an unanchored pattern still matches any string with a matching prefix; always anchor with explicit
  `^…$`.
- The supervisor's schema-element parser breaks the parse on a literal `\n` inside YAML double-quoted scalars (it
  becomes a real control character the regex element cannot represent) and silently injects a real tab on a literal `\t`
  (a semantic trap) – express whitespace classes as `\\s` instead.
- The options DSL (`supervisor/apps/options.py` `RE_SCHEMA_ELEMENT`) has **no uniqueness construct** – list-of-objects
  options are validated entry by entry, cross-entry constraints cannot be expressed (the supervisor itself uses
  `vol.Unique()`, but only in its *own* config schemas). Cross-entry guards therefore belong in the app's runtime
  scripts (defense in depth), backed by `match()` regexes on the fields.
- There is **no single-value select matcher**: `list(a|b|c)` validates with `vol.In` (a single value out of the
  alternatives) and the UI renders it as a single-value dropdown – also inside list-of-object items
  (`supervisor/apps/options.py` at 2026.10.2; frontend `supervisor-app-config.ts` passes the UI schema's non-`multiple`
  select through as-is). Dropdown values get no labels: the translation schema (`SCHEMA_TRANSLATION_CONFIGURATION`)
  supports only `name`/`description`/`fields`, so the UI shows the raw values. The UI schema has **no conditional
  visibility** – a field cannot be shown only when another field has a particular value; use the field description
  instead ("ignored unless …").
- Empty optional fields inside list-of-object items are save-safe: the frontend emits `undefined` for cleared
  number/select inputs and skips untouched optional fields entirely (`computeInitialHaFormData` does nothing for
  non-required fields), and JSON serialization drops those keys; cleared *text* inputs emit `""`, which passes `str`
  validation – app code should treat `""` like unset.
- Options are validated **at save time** (schema incl. device-path existence) and delivered to the running app only at
  its next (re)start – option values cannot change under a running app (`supervisor/api/apps.py` options endpoint →
  `app.save_persist()`).
- Installed options are **user data**: `config.yaml` default changes do NOT reach existing installs – an app's manifest
  data (defaults included) is snapshotted into the apps data store at install/update (`supervisor/apps/data.py`
  `install`/`update`), so the validated options merge that `App.start()` writes to `options.json` at every start
  (`supervisor/apps/app.py` `write_options`, verified at 2026.10.2) keeps using the installed version's defaults until
  the app is updated. New options without a `config.yaml` default need absent-key handling in app code
  (`bashio::config '<key>' <default>`), and changing a default is not a behavior change for existing users.
- `bool` options validate through `vol.Boolean()` (`supervisor/apps/options.py` `_validate_typed`, verified at
  2026.10.2; voluptuous 0.16.0): the case-insensitive strings `1`/`true`/`yes`/`on`/`enable` and
  `0`/`false`/`no`/`off`/`disable` coerce to real booleans, other strings fail validation, non-string values are cast
  with `bool()`. Since the validated result is what lands in `options.json` (bullet above), the app never sees raw
  string booleans.
- Options REMOVED from the schema stay in stored `options.json` and are simply inert: the supervisor logs a one-line
  warning ("Option 'X' does not exist in the schema") on each options read until the user re-saves – device-verified
  2026-10-16 (hd-idle 0.1.5 dropping `mode`; the stale key never broke the boot, only warned).
- A fresh options POST replaces the whole set and silently DROPS keys unknown to the schema (a set missing required keys
  is rejected) – a migration tool therefore filters to the target's schema keys to make the drops explicit and reported.
- `ha apps uninstall` purges the app's OPTIONS in every case (device-verified 2026-10-16 with a same-slug
  uninstall+reinstall: the reinstall had the app's DEFAULT options, not the previously stored ones) – the
  `--remove-config` flag only additionally deletes the app's persistent `/data` config folder. Consequently: a reinstall
  ("fresh install") always runs the app's default options, update and rebuild preserve stored options, and a tool that
  keeps options across an uninstall must read + re-POST them (the deploy:registry migration does; task semantics: skill
  `ha-app-device-testing`).

## Supervisor: device access

- Every app container gets the **host `/dev` bind-mounted read-only** (`supervisor/docker/const.py` `MOUNT_DEV`, with
  `read_only_non_recursive=True`), so the udev symlink trees (`/dev/disk/by-id`, `by-uuid`, `by-partlabel`, …) are
  visible to the app on a real device. Plain Docker containers get a tmpfs `/dev` with bare device nodes instead – no
  `/dev/disk` (the lab mirrors it; skill `ha-app-lab-testing`). What actually gates access are Docker
  `DeviceCgroupRules`, computed per app from the sources below.
- **Device-typed option fields** (`device` schema type, optionally `device(subsystem=<udev-subsystem>)` – values from
  `hardware/const.py` `UdevSubsystem`, e.g. `block`, `usb`, `tty`) grant the cgroup rules (`c`/`b <major>:<minor> rwm`).
  `AppOptions._collect_device_paths` **recurses into list-of-objects schemas**, so `disks[].device` fields of a list
  option grant access per entry. The UI renders them as a dropdown of `(device.by_id or device.path)` values; the option
  schema's filter regex accepts `subsystem=<subsystem>` only (`apps/options.py`), so filtering is by udev subsystem only
  – for `block` partitions leak into the dropdown (by-id `...-partN` links), while loop devices are already hidden by
  `_RE_HIDE_SYSFS` (`hardware/helper.py`: `/sys/devices/virtual/block/*`; supervisor main @ b8d32f2, 2026-10-28; the
  frontend renders the supervisor-provided options verbatim).
- **Hotplug**: `docker/app.py::_hardware_events` listens for HARDWARE_NEW_DEVICE and re-grants the cgroup rule when a
  new device matches one of the configured paths against `device.path`, `device.sysfs` or **`device.links`** (the udev
  symlinks – hence by-id paths match after re-plugging even when the kernel letter changed). No app restart needed.
- **System-disk rail**: `hardware/policy.py::allowed_for_access` refuses devices where
  `sys_hardware.disk.is_used_by_system(device)` – at container start and in the hotplug listener alike. Devices the
  system uses cannot be granted to an app, period.
- Validation timing: the `device` type validates existence on every options validation – saving a config while the
  device is detached fails with a clear message, and so does every start: `write_options()` runs `schema.validate`
  unsuppressed (call site in `start()`), a failure aborts the start, and at boot the supervisor records a boot-failed
  issue with `EXECUTE_START`/`DISABLE_BOOT` suggestions (`supervisor/apps/app.py`/`apps/manager.py`, verified at ref
  2026.11.0). The suppressed read (`App.devices` does `with suppress(vol.Invalid)`) only feeds the cgroup-rule
  computation.

## Device SSH: sessions run in the Terminal & SSH app

- HAOS' host SSH server is not enabled by default (and would listen on port 22222); the standard SSH port 22 is mapped
  from the host into the running *Terminal & SSH* app ([`home-assistant/addons` `ssh/DOCS.md`
  §"Network"](https://github.com/home-assistant/addons/blob/master/ssh/DOCS.md)). An `ssh root@<host>` session therefore
  runs INSIDE that app's container: s6 is PID 1 and the session sees the SSH app's own PID namespace only.
- Consequences for live testing (the hooks' evidence model, skill `ha-app-device-testing`): processes of other apps are
  invisible – `ps`/`pgrep`/`pidof` list the SSH app's namespace, `/proc/<pid>` of an app daemon is unreachable;
  `netstat`/`/proc/net` reflect the SSH app's network namespace (with default port publishing, not the host's); there is
  no docker CLI. What works: the `ha` CLI (supervisor API), the `/local_apps` mount (app-store writes), `ha apps logs`
  and `ha host logs` (§"Supervisor: app and host logs are served from systemd-journald"). So: process/socket-level
  assertions come from the app's own log, network-level ground truth from client probes run on the dev host.

## Supervisor: app and host logs are served from systemd-journald

- Every `/logs` REST endpoint (`ha apps logs`, `ha host logs`, plugins, core, …) is served from the host's
  systemd-journald via systemd-journal-gatewayd (supervisor `api/host.py` `advanced_logs`; home-assistant/supervisor
  #4972). Docker's journald driver tags entries `SYSLOG_IDENTIFIER` = container name; the app endpoints query both
  `app_<slug>` and `addon_<slug>` (dual identifiers across the container-name migration).
- The default window is the LAST 100 entries (supervisor `api/host.py` `DEFAULT_LINES`). The `ha` CLI widens it with
  `--lines` (a `Range: entries=:-N:` header) and scopes it with `--boot <offset|id>`, where `0` is the current HOST boot
  – container restarts do not reset it. `--verbose` renders `identifier[pid]` per entry (the fastest way to see where an
  entry actually lives).
- One host boot's app log therefore interleaves every container boot (install, options changes, restarts).
  Per-container-boot segmentation needs an in-log anchor – the app's own cont-init banner line – and the anchor must
  track the app's actual logging: an anchor outliving its banner line silently broadens the segment to the whole fetch
  and corrupts per-boot assertions (launch-line counts, hygiene greps).
- Boot output before the first service line can be large (hickory-dns 0.26.3 logs ~85 zone-loading lines before binding
  :53), so small default windows drop early-boot lines even within the current boot.
- bashio log lines carry raw ANSI color escapes unconditionally (no TTY check) – journal-export binary fields. They pass
  the supervisor 2026.11.0 pyjournalexport reader (verified on-device 2026-11-14), but log assertions should prefer
  plain-text daemon output where one exists.

## Supervisor: health events and the app watchdog

- The supervisor does not poll Docker HEALTHCHECK status – it listens to Docker events: `docker/monitor.py` translates
  `health_status: healthy|unhealthy` into `DOCKER_CONTAINER_STATE_CHANGE` bus events (the exit code is populated only
  for `die` transitions; supervisor 2026.10.2).
- The restart decision is per-component: each component registers its own `watchdog_container` on that bus event – for
  apps it is `apps/app.py::watchdog_container`, which restarts on FAILED/STOPPED/UNHEALTHY only when the app's
  `watchdog` option is enabled and the container was not manually stopped.
- Consequence for app design: s6 supervises processes *inside* the container, but only a HEALTHCHECK turns a
  persistently wedged or crash-looping daemon into a container-level signal the supervisor can act on (hd-idle relies on
  exactly this: hd-idle/KNOWLEDGE.md §"Daemon failure semantics").

## Supervisor: store slugs (in-app documentation links)

- Installing an app **from an app repository** gives it the installed slug `<hash>_<slug>` where hash = the first 8 hex
  of `sha1(lowercased_repository_url)` (`supervisor/store/utils.py` `get_hash_from_repository`; verified numerically
  2026-10: `sha1("https://github.com/salim-b/home-assistant-apps-salim")[:8]` = `f8b2d53d`). Local test installs under
  `/local_apps/` get `local_<slug>`. App slugs may themselves contain underscores, so installed-copy detection matches
  the store slug's suffix (`endswith("_" + slug)`) – never split on the separator.
- In-app links (`README.md`/`DOCS.md` `/config/app/<hash>_<slug>/...`) must use the hashed form to work for the
  repository install (the normal user case); they are dead links for local test installs – expected, those are dev-only.

## Deploy tasks: local builds and store-copy conflicts

With a top-level `image:` key set, the supervisor **pulls that image from GHCR** instead of building the app folder
locally – an image-based app never rebuilds from source (see the [dev docs on testing on a
device](https://contributors.home-assistant.io/apps/guides/testing/#a-real-device)). The repo's device deploy tasks
(`deploy:local`, and `test:live` through it) therefore comment the key out in the *device-side* copy of the app's
`config.yaml`.

The device copy's Dockerfile also gets its tag-form `FROM` refs rewritten to the device architecture's manifest digests
(resolved by the workstation, whose DNS works; ghcr.io refs only – the Docker-Hub build-time ban lives in skill
`ha-app-scaffolding`): a digest-pinned `FROM` resolves the base image from the device's local image store, skipping the
registry-metadata DNS path the supervisor's build otherwise depends on (facts: §"Supervisor: DNS resolution chain
(CoreDNS)"; device-verified 2026-11-30).

Two installations of the same app cannot coexist on one device – they conflict on the app's published ports. A
repository-installed copy (hashed store slug: §"Supervisor: store slugs (in-app documentation links)") therefore makes
`deploy:local` refuse: uninstall it first (the error message shows the exact `ha apps uninstall` command) or pass
`--replace` to have the task uninstall it automatically. `deploy:registry` switches a device from a local install by
uninstalling it, but refuses while a local and a repository-installed copy both exist (no flag – uninstall one by hand).
Whether a device can build at all depends on its DNS chain – see §"Supervisor: DNS resolution chain (CoreDNS)".

## Supervisor: ha CLI HTTP client timeouts

Every `ha` CLI API call is capped by a hard-coded per-command HTTP client timeout – no flag or env var overrides it
(home-assistant/cli `client/helper.go`, ref `bf6d59f`, checked 2026-11-02): commands using plain `GetJSONRequest()` get
**30 s** (`DefaultTimeout` – among them `ha apps start`), container operations (`apps restart/stop/uninstall/ rebuild`,
`core start/stop/check`…) get **10 min** (`ContainerOperationTimeout`), and downloads (`apps install/ update`, plugin/OS
updates) get **1 h** (`ContainerDownloadTimeout`). The 30 s cap is far below hd-idle's app-start spin-up of many drives,
so the device tasks must not use `ha apps start` for slow-starting apps: `ha_app_start` in `.mise/tasks/lib/ssh-ha.sh`
POSTs the supervisor REST API (`POST /addons/<slug>/start`, whose response the supervisor holds until the app reaches
the started state) with `curl --max-time $APP_START_TIMEOUT` (300 s) instead. Version-sensitive: re-verify against
home-assistant/cli before relying.

## Supervisor: app install/update is latest-version only

Neither `ha apps install` nor `ha apps update` accepts a version – the supervisor always installs/updates to the store's
latest version (the CLI's own `ha apps update --help` states "It is currently not possible to upgrade/downgrade to a
specific version"; source: `supervisor/api/store.py` `apps_app_install` → `sys_apps.install(app.slug)` with no version
argument, ref `2026.11.0`, checked 2026-11-29). Consequence: after a `--replace`-based test run, an exact-version
restoral of the replaced registry install is impossible – the restore (`deploy:restore`) reinstalls the store's latest
and re-applies the snapshotted options/attributes instead (facts: §"Supervisor: install attributes via the REST API";
task semantics: skill `ha-app-device-testing`). Version-sensitive: re-verify against home-assistant/supervisor before
relying.

## Supervisor: store metadata staleness (reload before version reads)

The store reads (`GET /store/addons`, the whole `ha store` surface) serve the supervisor's cached repository metadata: a
push to a repository's default branch does not refresh it – `version_latest` only changes on a store reload
(`ha store reload` → `POST /store/reload`), a supervisor restart, a repository add, or the supervisor's scheduled
3-hourly reload (`RUN_RELOAD_APPS = 10800` in `supervisor/misc/tasks.py`, ref `main`, checked 2026-12-09). A device that
has not reloaded since before a release's push therefore keeps reporting the previous version, and device tasks that act
on the store's latest version must reload first (`ha_store_reload` in `.mise/tasks/lib/ssh-ha.sh` – `deploy:registry`
does). `POST /store/reload` properties (source: `supervisor/api/store.py` `APIStore.reload` → `sys_store.reload()`, ref
`main`, checked 2026-12-09): the supervisor holds the response until every repository is fetched, so the ha CLI's 30 s
API cap (§"Supervisor: ha CLI HTTP client timeouts") can expire first – POST it directly with a controlled curl timeout;
per-repository fetch failures are logged only and the response still says ok, so success is no proof a specific
repository refreshed; there is no per-repository reload endpoint (only `repair`, which resets a broken clone). The
`installed` and `version` fields of the listing are live app-manager state – staleness affects the store-metadata fields
(`version_latest`) only.

## Supervisor: install attributes via the REST API

An uninstall resets an app's install attributes; they are readable from `ha apps info` (`boot`, `watchdog`,
`auto_update`, `protected`, `network` port mappings) and writable over the supervisor REST API:
`POST /addons/<slug>/options` accepts – besides `options` – `boot` (`auto`/`manual`; rejected for apps whose
`boot_config` is `manual_only`), `watchdog`, `auto_update`, `network`, `audio_input`/`audio_output` and `ingress_panel`,
while `POST /addons/<slug>/security` accepts `protected` (source: `supervisor/api/apps.py` `options`/`security` handlers
with `SCHEMA_OPTIONS`/`SCHEMA_SECURITY` in `supervisor/api/const.py`, ref `2026.11.0`, checked 2026-11-29). The
device-state snapshot/restore (`.mise/tasks/lib/ha-snapshot.sh`) uses these to re-apply
boot/watchdog/auto-update/protected/port settings across a replace. Version-sensitive: re-verify against
home-assistant/supervisor before relying.

## Supervisor: DNS resolution chain (CoreDNS)

The HAOS host and containers resolve through the CoreDNS plugin, whose forward priority is: manual `servers` (the DNS
options), then `locals` (the host's NetworkManager/DHCP-learned DNS servers, exposed as `dns://<ip>` entries), then
CloudFlare DoT when `fallback` is true (`supervisor/plugins/dns.py::_write_config`, ref `6556811`, checked 2026-11-02).
`GET /dns/info` returns `data.servers`, `data.locals` and `data.fallback`; the device's own LAN IPs come from
`GET /network/info` (`data.interfaces[].ipv4.address` / `.ipv6.address`, CIDR-suffixed strings, v1 shape; the v2 shape
nests them under `state`/`config` instead). If the device's DNS servers include the device's own IP, the device resolves
through whatever app serves :53 on it – uninstalling that app (e.g. a locally installed hickory-dns) cuts the
supervisor's own DNS off mid-task, so subsequent registry downloads fail.

The HAOS host itself binds nothing on :53 (systemd-resolved runs with `DNSStubListener=no`).

Setting a host DNS server equal to the CoreDNS plugin's own address (`GET /dns/info` `data.host`, `172.30.32.3` on
standard installs) is fatal: CoreDNS's loop probe detects the self-loop and the container exits (CoreDNS log
`plugin/loop: Loop` → exit 1). The supervisor raises the `dns_loop` issue and rewrites the config dropping both
`servers` and `locals` (fallback-DoT-only config, `supervisor/plugins/dns.py::_write_config`, ref `6556811`), but the
watchdog does not reliably revive the dead container – observed on-device 2026-11-12, where it stayed dead across two
network reconfigurations until `ha dns restart`. Since `locals` always mirrors the host's NetworkManager nameservers,
the CoreDNS plugin can therefore never be the host's own resolver. Recovery order after such an outage: restore the host
DNS servers (`ha network update <iface> --ipv4-method auto --ipv4-nameserver <ip>…`; omitting `--ipv4-method` defaults
the update to static method `manual`, which NetworkManager rejects for an address-less profile), then `ha dns restart`.

The same mirroring also constrains on-device image builds (`deploy:local`) on devices whose only working plaintext
resolver is the device itself; the build has two DNS consumers, both device-verified 2026-11-30. The build RUN steps run
on the docker0 bridge – HAOS pins it to `172.30.232.1/23` via the docker daemon's `bip`
(`buildroot-external/rootfs-overlay/etc/docker/daemon.json`, checked 2026-11-30 at dev) – and copy the host's
`resolv.conf` verbatim. A host-networked resolver answers container-sourced UDP queries with the egress route's gateway
address as source IP (per-route source selection), and source-validating clients (musl: apk, busybox `nslookup`) discard
such replies, so apk cannot fetch the Alpine package index; queries aimed at the bridge's own gateway address work (the
reply source then matches), while CoreDNS is unaffected outright – with the DoT fallback disabled it still resolved
through the app, i.e. it does not source-validate. The registry-metadata step (`load metadata for <base image>`)
resolves through the docker embedded-DNS proxy in the host netns, whose upstreams come from the host's `resolv.conf`; it
fails whenever that file lists the device's own addresses (both orderings of `[192.168.1.11, 172.30.232.1]` observed
failing).

`deploy:local` therefore rewrites the device copy's `FROM` refs to the device architecture's manifest digests: the build
then resolves the base image from the device's local image store with no registry round-trip, and the host's nameserver
list only has to satisfy the RUN steps – a bridge-gateway entry does (internet egress from build containers is
available; LAN destinations were refused in the same probes, cause undetermined). A base image the device has never
pulled must be pulled once by other means first. Substituting `172.30.32.3` as the host resolver triggers the loop death
above instead.

## AppArmor: mediation and profile mechanics

Device-verified 2026-10 on HAOS 18.3 / OS Agent 1.14 / AppArmor 3.1.7. Authoring and denial-forensics procedures: skill
`ha-app-apparmor`.

- **Capabilities are mediated**: a profile without explicit `capability …` rules denies all capabilities it is asked
  about at the LSM hook – including the `capable(CAP_SYS_ADMIN)` check inside the mount(2) syscall path, even when the
  `mount …` rule itself grants the mount. Docker's default profile carries a blanket `capability,`, so plain Docker
  containers never hit this. List every capability the binaries need. Sub-profile subtlety: capabilities a binary needs
  *for its own self-management* also need rules – `prctl(PR_CAPBSET_DROP)` and `capset(2)` require `CAP_SETPCAP`
  (without the rule, a bounding-set-pruning daemon exits in a restart loop).
- **Signal mediation is cross-label on both sides**: a signal send needs `signal (send)` for the receiver's label in the
  sender's profile AND `signal (receive)` for the sender's label in the receiver's profile (kernel
  `security/apparmor/ipc.c::aa_may_signal` checks both directions via `xcheck_labels`; verified 2026-11 against linux
  master), and a rule without a `peer=` qualifier grants the operation against every label – the official docs
  template's sub-profile `signal (send)` grants are unscoped headroom of exactly that kind. `<abstractions/base>`
  (AppArmor 3.1.7, source `profiles/apparmor.d/abstractions/base` @ tag v3.1.7, gitlab.com/apparmor/apparmor) already
  grants the routine signal surface – same-label delivery (`signal peer=@{profile_name}`: s6-supervise signaling its
  daemon, shell job control, the Go runtime's tgkill preemption), existence probes
  (`signal (receive, send) set=("exists")`) and receive from the unconfined host runtime
  (`signal (receive) peer=unconfined` – how `docker stop`/restart reach the app's PID 1) – so an own `signal,` blanket
  adds only cross-label grants: load-bearing only where the container really has a second label (sub-profiles –
  s6-supervise runs under the top label and signals the daemon) or `host_pid: true` shares the host PID namespace
  (supervisor `docker/app.py` `pid_mode`). A single-label app without `host_pid` (hickory-dns) needs no own signal rules
  at all: kill(2) reaches only the own PID namespace and its descendants, so container-internal labels are the only
  possible send targets.
- **Errno forensics replace missing denial logs**: HAOS produces *no* AppArmor audit messages in the host journal
  (`ha host logs` carries kernel lines but nothing apparmor/DENIED – no usable audit plumbing). Useful signals: busybox
  `mount` prints `mounting SRC on DST failed: Permission denied` for **EACCES** (mount-rule denial) and
  `permission denied (are you root?)` for **EPERM** (capability denial); in-container ground truth is
  file-rule-accessible: `cat /proc/self/attr/current` (profile plus mode) and `grep CapEff /proc/self/status`.
- **Mount rule grammar** (parser `apparmor.d.pod`): the mount-flags conditional is `options=` (there is no `flags=`);
  `fstype=` matching only applies to *new* mounts – not bind/remount – so `mount --bind` rules are conditioned on
  `options=(bind)` instead. Mount sources are matched as passed: busybox passes the device string for pseudo-filesystems
  (e.g. `nfsd`, `sunrpc`, not a path).
- **Ioctls**: AppArmor mediates ioctls only via the file's r/w permission. Per-command ioctl mediation does not exist in
  any released AppArmor (re-verified 2026-11 against the AppArmor 4.0 release notes and the current upstream pulls: new
  mediation covers POSIX mqueue, user namespaces, io_uring and AF_UNIX; fine-grained inet/inet6 landed in the kernel's
  master branch (`security/apparmor/af_inet.c`, 2026-06/2026-10 commits) but is in no released kernel yet (≤ 6.18 – HAOS
  unaffected)) – e.g. `SG_IO` on disk nodes is covered by `/dev/sd* rwk`-style file rules, and no capability rules are
  needed for the ioctl itself (kernel-side `capable()` checks inside command paths are a separate gate – capabilities
  are mediated, see above).
- **Network mediation is opt-in per class**: a profile without any `network` rules has networking *entirely unmediated*
  (everything allowed) – "no rules" is not "no networking". Adding any network rule (allow or deny) enables mediation,
  and everything not matched by an allow rule is then denied; `deny network,` denies a class outright. The parser
  (5.0.2) does not support domain/type tuples – write individual rules (`network inet stream`, `network inet dgram`,
  `network inet6 …`, `network netlink raw`, …).
- **File-rule tightening is impractical**: without audit logs there is no way to iterate file rules safely, so a `file,`
  blanket is the upstream HA convention (docs template, dnsmasq, this repo's apps). The profile's confinement value sits
  in the non-file classes (network, capability, mount), which Docker's default profile would otherwise grant broadly. A
  missed rule in a tightened file set fails silently and undiagnosably on the device, while the marginal gain is near
  zero – the real boundaries are the supervisor's cgroup device rules plus the non-file classes. A strace-derived access
  inventory is not a safe basis for tightening either: the lab cannot exercise device-only paths, and AppArmor mediates
  more than strace shows (directory reads behind globs, mmap exec bits, locks, disconnected/deleted-file mediation).
  Revisit only if HAOS ever ships usable AppArmor audit plumbing.
- **Supervisor profile mechanics**: the profile is installed from the app folder's `apparmor.txt` on install/update and
  **renamed to the installed slug** (§"Supervisor: store slugs (in-app documentation links)") – the declared profile
  name is otherwise arbitrary. Requirements: exactly one top-level (non-indented) `profile` declaration (the
  supervisor's profile-name regex rejects more than one); nested sub-profiles must be indented so `^profile` doesn't
  match them. Sources: supervisor `utils/apparmor.py`, `apps/app.py`.
- **Profile changes need a `config.yaml` version bump**: the supervisor re-installs (and reloads) profiles on app
  *update*, but `App.rebuild()` does **not** call `install_apparmor()` – a no-bump change of `apparmor.txt` is silently
  not applied on the device.
- **Kernel module autoload via mount is kernel-context, outside the label**: mounting a filesystem type whose module is
  not loaded makes the kernel `request_module(...)` in kernel context (`call_usermodehelper`) – outside the container's
  AppArmor label and capability set. Consequently mounting e.g. `nfsd` needs no app-level modprobe, no `sys_module`
  capability, no `/lib/modules` access and no `kernel_modules: true` (verified on HAOS 18.3 / kernel 6.18.52-haos by
  rebooting with the module unloaded; the `kernel_modules` option only maps `/lib/modules` read-only and grants
  `SYS_MODULE` – both inert under a denying profile).
- **Never-root low-port daemons: ambient capabilities, not file capabilities.** File capabilities on a binary are
  exec-acquired and inert under `no_new_privs` (which Docker sets whenever its seccomp policy applies – not on HAOS, but
  don't rely on that). The robust pattern is util-linux `setpriv` in the s6 launcher (the busybox `setpriv` applet has
  no uid options; the apk replaces it at `/bin/setpriv`):
  `setpriv --no-new-privs --reuid 65534 --regid 65534 --clear-groups --inh-caps=+net_bind_service --ambient-caps=+net_bind_service <daemon>`
  – ambient capabilities are runtime prctl state (kernel >= 4.3), survive exec even under `no_new_privs`, and leave the
  daemon holding exactly the one capability (verified: `CapEff`/`CapPrm`/`CapAmb` = `0000000000000400`). The profile
  then grants `setuid`/`setgid`/`setpcap` for the launcher's syscalls and `net_bind_service` for the bind.

## apk package version policy

**Official apps' practice** (home-assistant/app-\* repos, verified 2026-11): apk packages **float** (`app-dnsmasq`,
`app-vlc`: bare `apk add --no-cache <pkg>`), while version-sensitive *cores* are pinned explicitly via Dockerfile ARGs
(`app-mosquitto`, `app-whisper`). Floating apk packages means released images get newer package content on rebuilds
without a version bump; existing installs keep the old digest until the next versioned release.

**Our policy** splits by coupling:

- **Pin** (full `pkgver-pkgrel`, e.g. `hd-idle=1.22-r8`, `nfs-utils=2.6.4-r6`) when the app's runtime logic encodes the
  package's interface (hd-idle's arg generator relies on hd-idle's CLI semantics; nfs-server's scripts rely on
  exportfs's export-table/fsid semantics, the rpc.nfsd CLI and nfsdcld's client-tracking store format): every package
  change becomes a deliberate app release (pin plus `config.yaml` version plus changelog). The release automation
  (Renovate apk datasource, patch-class automerge, post-merge changelog job) keeps the release cost of pinning near zero
  even for frequently-rebuilt packages.
- **Float** when the package's interface is not encoded in the app's runtime logic (a generic tool the app runs but
  never inspects): chasing pkgrel rebuilds would add version-bump churn without user value.

Enforcement: the `validate:apk-pins` task (`.mise/tasks/validate/apk-pins.py`) extracts the BUILD_FROM default branch
and the apk pins from each app's Dockerfile and compares them against the Alpine **binary indexes** (dl-cdn APKINDEX,
cached 24 h). It runs only on main pushes and the CI lint workflow's daily cron – never in the PR gate: the indexes
reflect Alpine's current publishing state, not a PR's changes, so a repoint would redden every open PR including the
bump PRs meant to resolve the drift; a PR's own pin correctness is enforced by its build instead, where
`apk add pkg=pin` resolves or fails. A red main-push or cron run is the drift alarm. The pin parser (the `pkg=version`
regex plus the `apk add` backslash-continuation state machine) and the index/arch semantics are one shared module,
`.github/scripts/apk_pins.py`, consumed by this task and both dep-bump workflow jobs alike, with its behavior locked by
canary fixtures (`mise run validate:apk-pin-parser`, part of `mise run check`). The comparison is per-arch, with the
arch list derived from each app's `config.yaml` (HA names mapped to Alpine's: amd64→x86_64, i386→x86) and against BOTH
Alpine repos merged with main winning – the deterministic tie-break mirroring the base images' repositories order (main
before community; apk's own solver prefers the highest version, so the brief window while a package moves between repos
can disagree), so a package that lives only in main is checked. The index serves only the current pkgrel (old ones
disappear), so the next build would break anyway – the alarm turns an Alpine-side repoint into a guided release instead
of silent image drift.

**Renovate opens the update PRs, grouped by update type, including the `config.yaml` version bumps**: the Dockerfile
manager extracts `apk add pkg=version` pins into the `apk` datasource, and the apk packageRule in
`.github/renovate.jsonc` supplies the dl-cdn APKINDEX `registryUrls` (branch plus arch pinned – without them Renovate
silently skips the pins, it cannot infer the Alpine branch from the base-image ARG) plus a `bumpVersions` entry that
bumps the app's `config.yaml` in the same PR (bumpType templated
`{{#if isMajor}}major{{else}}{{#if isMinor}}minor{{else}}patch{{/if}}{{/if}}`, so the app's semver mirrors the apk
update scale). **matchString gotcha** (learned on the first real apk PR #48, 2026-11-29): the matchString must fit the
`config.yaml` version spelling actually in the repo – unquoted `version: X.Y.Z` in all three apps – and a no-match skip
is silent (debug-level log only): an early quoted-only matchString no-matched these spellings and shipped PR #48 without
the version bump, failing `version-guard`. Two further requirements on the matchString: it must be **RE2-compatible** –
Renovate's `regEx()` compiles patterns with RE2 whenever the module is available (the hosted app ships it), so
lookarounds and backreferences are rejected at compile time with a `config-validation` artifact error ("Invalid regular
expression (re2)") instead of a silent skip – and it must not use a `$`/`^` anchor without remembering that the
matchString compiles without the `m` flag (it binds to file offset 0/end). The working matchString
(`(?:^|\n)version:[ \t]*["']?(?<version>[^ \t"'\n#][^"'\n#]*?)["']?[ \t]*(?:#.*)?(?:\r?\n|$)`) is line-local (`[ \t]*`
not `\s*`, which would cross newlines and swallow the next line into the capture), quote-optional (either style), lazy
so trailing spaces stay out of the capture, and consumes the remainder of the line as the match tail (RE2 forbids the
lookahead that would do it cleanly). Accepted relaxation: unclosed/mismatched quotes bump the value inside a line that
is invalid YAML (RE2 has no backreferences to enforce quote pairing); the supervisor rejects such configs anyway.
Verified 2026-11-29 by compiling every regex in `.github/renovate.jsonc` and running a 19-case matrix under the real RE2
engine (re2 1.27.1 from the pinned Renovate install) against all three `config.yaml` files plus quoted (both
styles)/commented/malformed variants; also verified in a trace-level dry-run of the pinned Renovate that the config
resolves with `isPatch` present in the branch context (note local-platform dry-runs stop before the branch pipeline and
a personal-token GitHub dry-run skips `renovate[bot]`'s PRs at the PR-cache author filter – the `bumpVersions` execution
itself is only observable on the hosted app's real run). bumpVersions runs once per branch, not once per pin: the
per-upgrade configs are de-duplicated and compiled once, so two drifted pins in one app bump that app's version once
(the first grouped apk PR's observed outcome: 0.3.6 → 0.3.7), and the `filePatterns` must cover every upgraded package
file's directory in one rendered regex – a plain `{{packageFileDir}}` resolves to a single directory per branch and
would bump only the first app's version in a multi-app grouped PR (every base-image update is one: all apps share the
pinned dep) – so both bumpVersions entries render the union of the upgraded directories via the `lookupArray`/`distinct`
handlebars template in `.github/renovate.jsonc` (verified 2026-12-09 by rendering it under the pinned Renovate 45.17.1's
own `compile()` against the three apps' `config.{yaml,yml}` paths). The bumpType template renders `patch` when neither
isMajor nor isMinor applies – digest-only updates included, so a repoint's version bumps even though its tag does not
move. bumpVersions stays experimental – its first real multi-app execution is pending verification (TODO.md). Grouping
is per update type (`apk-patch-version-pins` / `apk-minor-major-version-pins` branch slugs): split packages built from
one APKBUILD share pkgver and pkgrel and drift together, so per-package PRs would leave the sibling pin stale in each
PR's own tree – its build's `apk add` cannot resolve the stale pin and the automerge deadlocks against the sibling PR –
while one grouped PR per upstream event carries every drifted pin and stays self-consistent (all updates sharing a
`groupName` go into one branch/PR; Renovate docs, configuration-options: groupName/rebaseWhen, verified 2026-11-12).
Residual edge: independent packages pinned in one Dockerfile can drift with different update types – the two group
branches then both touch that Dockerfile and the automerging patch PR stays red until the minor/major PR merges (its
build needs the newer sibling pin); the patch group then automerges once the minor/major PR lands and the branch
conflicts with base (`rebaseWhen: conflicted` – repo-level, no behind-base rebasing), so the delay is bounded by the
minor/major review. The version-guard workflow still passes on the Renovate PR as opened. The hosted app runs no custom
post-upgrade commands (facts: §"CI: Renovate post-upgrade command execution"), so the changelog entry is filled
post-merge by the CI changelog job instead. The rule's registryUrls branch value must be updated together with the
Dockerfile's `BUILD_FROM` default on an Alpine-branch bump of the pinned base image (point bumps keep the branch –
§"Base image version policy"); the validate:apk-pins task derives the branch dynamically and remains the
config-independent net, and it also cross-checks the apk rule's registryUrls branch pins against the Dockerfiles'
BUILD_FROM defaults and guards the BUILD_FROM tag shape (a dated tag stops base-image updates silently; §"Base image
version policy"). Floating apk packages are skipped (`unspecified-version`), as intended.

**Release automation**, chained apk rules in `.github/renovate.jsonc`: apk updates are unscheduled – one of the repo's
Renovate fast lanes (base-image updates are the other, §"Base image version policy"), PRs open on the next run at any
time of week – and are classified by the apk versioning, which treats the FIRST version segment as semver: patch =
pkgrel-only rebuilds (`1.22-r7` → `1.22-r8`, CLI unchanged) and upstream patch releases (`0.26.3-r0` → `0.26.4-r0`,
third pkgver segment) – patch-class bumps **automerge once CI is green** (rebase strategy – linear history);
first/second-segment pkgver changes (`0.27.x`, `1.x`) classify minor/major and stay manual under the `needs-review`
label (CLI semantics may change). Merges ride GitHub's native auto-merge, gated on branch protection's required checks
(platformAutomerge; see §"CI: Branch protection and platform-native automerge") – the required `Build gate` context
re-gates the multi-arch build at platform level. Post-merge, the dep-bump workflow's changelog job (a merged
`renovate[bot]` PR labeled `apk_pin` or `base_image`) inserts the templated `## <version>` section via the shared
`changelog:dep-bump` mise task – idempotent: a pre-written section is never re-created and an already-recorded bullet is
not duplicated. The same workflow's nudge job (apk pins only; daily 01:30 UTC, `workflow_dispatch`-able with a `dry_run`
input) comments `@renovate rebase` (capped at 3 per PR) once ALL of the app's arch indexes serve the new pin: an early
bump PR legitimately stays red until the lagging arch's index catches up, and re-running failed check runs can still
count as red in Renovate's automerge evaluation. Missed image publishes self-heal via the publish-reconcile workflow
(daily 03:15 UTC): GHCR version-tag probes for every app (per-arch tags plus the multi-arch manifest, via the shared
`.github/scripts/probe-ghcr-tag.sh`; not-found-class errors mean a missing tag, other failures are retried with backoff
then fail red) dispatch `build-app.yaml` (`workflow_dispatch`-able; publish=true, ref=main) on a genuine miss –
idempotent, a healthy registry is a green no-op. Tag existence only: stale-content tags are not detected. Tooling
landscape (researched 2026-10-18): no OSS tooling exists for apk-pin bumping with arch gates (linuxserver.io's scheduled
external-trigger workflows are the closest precedent); Dependabot cannot bump apk pins at all (dependabot-core#2129),
updatecli has no apk/APKINDEX plugin, and Chainguard's `melange bump` rewrites melange build YAML, not Dockerfiles.

Version-sensitive gotchas:

- **The aports source branch can outrun the binary index** (verified 2026-10: the `3.24-stable` APKBUILD said `pkgrel=8`
  while both arches' APKINDEX still served `1.22-r7`): a pin must be compared against what `apk add` actually resolves
  (the APKINDEX), not the APKBUILD source.
- The GitHub aports mirror (alpinelinux/aports) names stable branches `3.24-stable` (no `v` prefix, unlike the GitLab
  branches); raw fetches there are for source inspection only – version checks use dl-cdn.
- **The binary-index repush is per-arch and can skew between the arches** (verified 2026-10-16): in such a window the
  arches' indexes disagree, so *no* pin passes the strict per-arch equality check. Bump to the newest index version
  anyway: the repointed arch no longer serves the old package, so a cold-cache build of the stale pin breaks there (the
  builder's layer cache can mask this for a while), while the lagging arch's mismatch is transient and self-heals when
  its repush lands. Pinning the older version instead would leave both arches failing once the lagging arch repushes.
  During the window, a red check on the lagging arch is accurate signal.

## Base image version policy

The apps pin the HA base image to the bare Alpine branch tag plus digest in the `BUILD_FROM` default
(`ghcr.io/home-assistant/base:3.24@sha256:…`) – one step past the contributors guide's minimum ([Dockerfile
guide](https://contributors.home-assistant.io/apps/guides/dockerfile/), verified 2026-12-09: pin a version, let Renovate
update it). The official apps pin dated tags instead (`3.24-2026.11.1`, home-assistant/app-\*, verified 2026-12-09); the
bare branch tag is this repo's deliberate divergence – the branch number is the tracked version, so an Alpine branch
bump surfaces as a regular Renovate major PR instead of a manual edit. Since Supervisor 2026.04.0 the builder passes no
`BUILD_FROM` (same guide) – the ARG default is the only authority for what CI builds; nothing in this repo passes
build-args either.

- **Tag landscape** (ghcr.io/home-assistant/base, verified 2026-12-09): every branch carries a bare tag (`3.24`) that
  upstream repoints to the branch's newest point release (digest-identical to the newest dated tag in all four branches
  at verification time), dated point-release tags (`3.24-2026.11.1`) that persist once published, `latest`, and
  registry-internal digester tags (`sha256-…`). The bare tag is mutable by design – the digest is what makes the pin
  immutable.
- **Why the digest**: a tag is conventionally immutable but nothing enforces it; the digest turns a repoint into a
  visible PR instead of silent content drift. `deploy:local` re-pins the device copy's FROM refs to the device-arch
  manifest digest either way – tag+digest refs are fetched BY digest, preserving the on-device build's
  no-registry-round-trip invariant (§"Supervisor: DNS resolution chain (CoreDNS)").
- **Renovate tracking** (dockerfile manager, docker datasource; base packageRule in `.github/renovate.jsonc`): the regex
  versioning `^3\.(?<major>\d+)$` makes the branch number the comparable version (source-verified 2026-12-09, Renovate
  45.17.1: lookup filters candidates by `isVersion`, `update-type.ts` classifies by comparing the `getMajor` numbers):
  dated tags, `latest` and digester tags are not versions and never propose updates; a point release arrives as a
  digest-only update of the bare tag; an Alpine branch bump arrives as a major update PR (`3.24` → `3.25`). pep440 on
  the bare tags would be wrong instead: `3.24` → `3.25` parses as a minor there and would automerge while the apk rule's
  registryUrls stay on the old branch.
- **Update classes**: point release (digest repoint) = patch app-version bump (`bumpVersions` renders `patch` for digest
  updates – source-verified 2026-12-09, Renovate `bump-versions.ts`), automerged once CI is green (platformAutomerge;
  §"CI: Branch protection and platform-native automerge") – the same trust class as the automerged apk patch pins
  (upstream's release pipeline is the trust root either way: the dl-cdn index for apk, the branch tag's repoint for the
  base image). A branch bump = major, human review under `needs-review` (breaking userspace, s6-overlay or bashio
  potential the green build cannot certify). Existing installs receive a base update only by updating the app (the image
  is baked at build time) – the same release model as the apk pins.
- **Changelog**: post-merge, the dep-bump workflow's changelog job (label `base_image`) inserts the section via the
  shared `changelog:dep-bump` task, like the apk lane. A digest repoint's bullet names the point release: the job
  resolves the old and new digests to their dated release tags through the registry (`.github/scripts/base_release.py`;
  a Renovate digest-only PR shows digest short forms only), falling back to digest short forms when the registry lookup
  fails. No nudge analog: a released digest resolves immediately – no per-arch index race like apk's.
- **Alpine branch bump checklist** (rare, reviewer of the major PR): update the apk rule's registryUrls branch (`v3.24`
  → `v3.25`) in the PR before merge – apk update PRs would otherwise propose stale versions; app versions and changelogs
  are handled by the PR itself (`bumpVersions` renders major). The validate:apk-pins alarm derives the branch from the
  BUILD_FROM default dynamically (`apk_pins.build_branch` strips the digest) and cross-checks the apk pins against the
  new branch – pins that don't resolve there are repointed by the apk fast lane (§"apk package version policy").
- **Silent-failure net**: a BUILD_FROM default that is not the bare branch tag (a dated tag, `latest`, a digest-only
  ref) fails the regex versioning's `isVersion` check and stops base-image updates with no error at all; the
  registryUrls cross-check cannot see same-branch drift. The validate:apk-pins alarm fails on exactly that shape (tag ≠
  bare branch, or no branch derivable) and on the registryUrls cross-check.
- Cadence observed 2026-12: nine 3.24 point releases between 2026-06 and 2026-11 (~1–2 per month).

## HA base image: shell gotchas

Facts; the safe procedures (procfs writes, suppression of failed-redirection diagnostics, environment passing, PATH,
bashio stubbing): skill `ha-app-base-image`.

- **`echo`/`printf` emit a single `writev(2)`**: the base image's bash (5.3.9) implements the output of its `echo` and
  `printf` builtins as one `writev(2)` call, with the text and the trailing newline as separate iovecs. Kernel files
  that only implement the old-style single-buffer `.write` and no `.write_iter` (many procfs/sysfs transaction files,
  e.g. `/proc/fs/nfsd/*`) accept the `writev(2)` itself – `vfs_writev` falls back to looping `.write` per iovec
  (fs/read_write.c) – but the loop hands the handler a stray final write carrying only the newline, which transaction
  parsers reject (`EINVAL`; `EBUSY` for one-write-per-open guards): same misleading `write error: Invalid argument`,
  content-driven. Callers that do a single `write(2)` (busybox `echo`, `cat`, many C daemons' own writes) succeed.
  (Which files this bites in a given app: the app's `KNOWLEDGE.md`.)
- **Failed redirections bypass the command's `2>/dev/null`**: a failed redirection is diagnosed by the shell itself,
  *before* the command's own redirections are in effect.
- **`with-contenv` wipes the inherited environment unless `S6_KEEP_ENV=1`**: the s6-overlay shebang helper runs
  `emptyenv -p` and then imports only `/run/s6/container_environment` (the variables the supervisor/s6 boot provides).
  Anything exported by a calling shell or `docker run -e` is erased – unless `S6_KEEP_ENV=1` is set, which makes
  `with-contenv` pass the inherited environment through untouched (production s6-rc boots are unaffected: there the env
  arrives via `container_environment` either way).
- **PATH differs between `docker exec` and s6 services**: the image's ENV PATH (HA base image default, no `/command`) is
  what `docker exec` inherits; services started by s6-rc see an *augmented* PATH instead (s6-overlay v3's preinit writes
  `/command` into `/run/s6/container_environment`; observed 2026-10-21, hd-idle 0.1.9). Version-sensitive: re-verify
  against the s6-overlay version shipped by the base image before relying on it.
- **Stubbing `bashio::config` in bare-container script tests**: `bashio::config` fetches the app options from the
  Supervisor API (`bashio::app.config` → `GET /addons/self/options/config`), backed by a file cache – it never reads
  `/data/options.json`. Seeding `${CACHE_DIR}/addons.self.options.config.cache` (env override `CACHE_DIR`; the key is
  fixed, `bashio::cache` appends `.cache` and validates `^[A-Za-z0-9._-]+$`) with the crafted options JSON stubs the API
  exactly (the cache stores the raw response). Requires the `S6_KEEP_ENV=1` gotcha above, since `CACHE_DIR` is an
  inherited variable.
- **`timeout` is a busybox applet and reports its kill as `143`, not coreutils' `124`** (and has no `--version`): a
  wrapper testing for `124` to detect a timeout never matches – treat any nonzero status generically (observed
  2026-12-08, nfs-server 0.7.11's watcher wake guard).

## bashio option consumption

How scripts consume options through bashio – read from `/usr/lib/bashio/{config,jq}.sh` inside the built image
(ghcr.io/home-assistant/base:3.24, 2026-10). Stubbing `bashio::config` for script tests: §"HA base image: shell
gotchas".

- **Array options come out one element per line**: `bashio::config '<array option>'` iterates `.key[]` through
  `jq -r -c -M` (bashio `lib/config.sh`) – string-array options as one RAW (unquoted) element per line, object-array
  options as one compact JSON object per line (fields are then read with `bashio::jq "${entry}" '.field'`).
- **The output has NO trailing newline** (`printf '%s'` of the `$()`-stripped jq stream): a `while read` fed directly
  from `bashio::config` silently drops the last element – capture the value into a variable and feed the loop via
  `< <(echo "${RAW}")` (`echo` re-terminates the final line).
- **Raw string lines must NOT go through `bashio::jq`**: jq parses the line as JSON, so an unquoted value like
  `127.0.0.0/8` fails with `jq: parse error: Invalid numeric literal` (exit 5) – only object lines (valid JSON) do.
- **jq's `//` alternative folds `false` and `null` into the fallback**: `'<field> // empty'` cannot distinguish "absent"
  from "false" on a BOOLEAN field; for every other type it folds only absent values and is safe (hd-idle-genargs reads
  its required int fields that way). Shape optional per-item booleans so absent and false MEAN THE SAME (invert the
  polarity: the safe default is the off state, which an untouched toggle then both renders and behaves as – hd-idle's
  per-drive `keep_drive_pm`); a `list(yes|no)?` dropdown is for genuine tri-state choices where absence must differ from
  both. Read booleans WITHOUT `// empty` and match `null`/`true`/`false` explicitly: `// empty` would pass non-boolean
  values through silently, the strict match rejects them loudly (defense in depth on top of the supervisor's bool
  coercion, §"Supervisor: option schema quirks").

App-specific uses and consequences: `hd-idle/KNOWLEDGE.md` §"bashio option parsing (list-of-object options)",
`hickory-dns/KNOWLEDGE.md` §"Option consumption (bashio)".

## s6-overlay: user bundles live OUTSIDE s6-rc.d

Adding a service to a bundle (e.g. the default `user` bundle) is done via
`/etc/s6-overlay/user-bundles.d/<bundle>/contents.d/<service>` – a path that must NOT be under `s6-rc.d/`. A stray
directory under `s6-rc.d/` (e.g. `s6-rc.d/user-bundles.d/`) is scanned by `s6-rc-compile` as a *service source
directory* and fails the whole boot
(`fatal: unable to read /etc/s6-overlay/s6-rc.d/user-bundles.d/type: No such file or directory`) – the container
crash-loops at preinit while the supervisor still reports the app state as "started". The symptom is invisible to health
checks (the container never reaches them), so any change under `rootfs/etc/s6-overlay/s6-rc.d/` or `user-bundles.d/`
must be lab-booted before deploy (skill `ha-app-lab-testing`).

**User-bundle services must declare a `dependencies.d/base` dependency** (empty *file*, per s6-overlay's MOVING-TO-V3
guidance): s6-rc brings the user bundle up in dependency order, and without a dependency on the built-in `base` bundle a
longrun can start BEFORE `legacy-cont-init` (the compat oneshot running `/etc/cont-init.d/*`) has completed – observed
as a daemon crash-looping until s6-supervise's restart loop finally started it after its cont-init-generated inputs
existed. Empty dependency *directories* are equally broken in a subtler way: git does not track them, so they silently
vanish from the image.

**s6-rc is not reentrant from inside a service**: a run script cannot drive an s6-rc down/up cycle (deadlock) – services
that must restart the underlying daemon do so directly, without s6-rc (the nfs-server kernel-nfsd cycle: skill
`nfs-server-runtime`).

**Boot-completion oracle**: `legacy-services successfully started` (from
`s6-rc: info: service legacy-services successfully started`) is s6-rc's completion line for the compat oneshot that
links the classic `/etc/services.d` tree into `/run/s6/legacy-services` – the last thing s6-rc starts (after the user
bundle), and it starts and logs even when no classic services exist. That makes the line a reliable boot-complete marker
for any s6-overlay v3 container; the lab boot wait and the nfs-server live test rely on it. Version-sensitive
(s6-overlay v3 legacy compat; source: [just-containers/s6-overlay v3.2.3.2,
`doc/init.txt`](https://github.com/just-containers/s6-overlay/blob/v3.2.3.2/doc/init.txt) – re-verify on
base-image/s6-overlay bumps).

## GitHub Actions: user identity matching

When a workflow or its embedded scripts gate on or select a GitHub user or bot (Renovate, Dependabot,
`github-actions[bot]`, a human), match by the immutable user id – `github.actor_id` /
`github.event.pull_request.user.id` in workflow expressions, `user.id` in REST payloads – never by the corresponding
`login`. Logins are mutable: ordinary usernames can be renamed and are reclaimable afterwards, and bot logins are merely
`<app-slug>[bot]` – if an app is deleted, its slug can be re-registered and mints a different bot user behind the same
login string. User ids are never reissued. Comment each hardcoded id with its login (e.g. `29139614 = renovate[bot]`).

## Vendored agent skills

Eleven of the skills under `.agents/skills/` are vendored from the [entireio/skills](https://github.com/entireio/skills)
collection via vendir (`vendir.yml` config + `vendir.lock.yml` lockfile, tool pinned in mise.toml), one directory entry
per skill under an `entire-` name prefix on both the directory names and the vendored frontmatter `name:` fields
(namespacing the vendored set apart from the repo-owned skills; the `name:` fields are rewritten post-sync, see the sync
commands below): entire-address-findings, entire-explain, entire-recall, entire-replay, entire-review, entire-search,
entire-session-crosslink, entire-session-handoff, entire-session-to-skill, entire-teach, entire-what-happened. The only
upstream skill deliberately not vendored is `using-entire` (maximally broad trigger router – would double-load other
skills).

The vendored upstream `search` skill lives at `entire-search` – the same path `entire enable --search-skill` writes its
CLI-managed skill to; don't run that command here (a following `vendir sync` restores the vendored copy).

Sync manually, or replay the pinned commits on a fresh clone:

```sh
vendir sync --yes            # re-resolve the pinned refs, refresh vendored copies + lockfile
vendir sync --locked         # sync from vendir.lock.yml exactly (fresh clones)
mise run skills:prefix-names # post-sync: prefix the vendored frontmatter `name:` fields (idempotent)
```

vendir fetches upstream-verbatim copies whose frontmatter `name:` fields are unprefixed; `skills:prefix-names` (bash +
yq) rewrites them to the `entire-` prefixed form, matching the directory names. In-skill references to sibling skills
keep upstream's unprefixed spellings. The [vendir sync workflow](./.github/workflows/vendir-sync.yaml) runs the sync
weekly and opens a rolling PR when upstream moves; it also refreshes the vendored bats unit-test tooling under
.mise/tasks/test/unit/vendor/. A lockfile-only refresh (no vendored file changed) arms native auto-merge with a rebase
and disables it when a refresh includes vendored-file changes.

**Upstream-verbatim policy**: vendored skills are never hand-edited; the only sanctioned deviations from upstream bytes
are the mechanical post-sync `entire-` prefix on the frontmatter `name:` fields and yq's re-rendering of a rewritten
frontmatter, which unfolds multi-line `description: >` scalars to single lines (string values unchanged; task
`skills:prefix-names`, never a manual edit). Every lint step that could touch them excludes them, so a local fix can't
be reverted by the next sync (churn): `.panache.toml`/`.rumdl.toml` carry the per-skill excludes (the hk panache steps
pass `--force-exclude` so `.panache.toml`'s list applies to hk's explicit file arguments – skill ha-app-markdown), hk's
editorconfig-checker, final-newline and shell steps use `hk.pkl`'s `vendoredExcludes`, and `vendir.lock.yml` is excluded
from ryl (vendir rewrites it on every sync). Repo-owned skills in `.agents/skills/` stay linted.

**Design facts** (vendir 0.46.3; source: [vendir sync docs](https://carvel.dev/vendir/docs/latest/sync/), vendir.yml
`minimumRequiredVersion`):

- One directory entry per skill, each fetching the upstream `skills/<name>` subtree via `newRootPath`: vendir replaces
  its managed directory wholesale on every sync, so a single entry for all of `.agents/skills/` would wipe the
  repo-owned sibling skills (probe-verified).
- Re-syncing at an unchanged upstream commit is byte-identical (idempotent); the post-sync `name:` prefix re-applies
  deterministically, so sync + prefix together leave the tree unchanged.
- The lockfile pins each entry's resolved commit, so an upstream commit touching none of the vendored subtrees changes
  only `vendir.lock.yml` while the vendored files stay byte-identical.
- vendir fetches via the git CLI – no GitHub REST rate limits.

## CI: Branch protection and platform-native automerge

`main` is protected by two repository rulesets, both granting the repository admin role bypass (always).
`main-required-checks` carries the status gate: required status checks with no review requirement, every context pinned
to the GitHub Actions app (`integration_id`) so no foreign integration can satisfy it. `main-basic-rules` carries the
integrity rules – deletion, non-fast-forward and linear-history enforcement. `main-required-checks` also grants bypass
(always) to the GitHub App `haos-apps-committer` (`Integration` id `6254037`) – deliberately not to `main-basic-rules`,
so the app still cannot delete, force-push or create merge commits. The app mints short-lived installation tokens for
the bot writes `GITHUB_TOKEN` cannot do: the direct pushes that cannot satisfy the status gate (the `ha-blog-watch`
state commit and the `dep-bump` changelog commit), and the rolling-PR branches of `vendir-sync` and
`refresh-entire-managed-files`. `GITHUB_TOKEN` pushes are not associated with any bypass actor and suppress
push-triggered workflows, so their commits never receive the required check runs (§"CI: HA contributors blog watch",
§"apk package version policy"); and a PR created or updated by `GITHUB_TOKEN` has its `pull_request` (`opened`,
`synchronize`, `reopened`) workflow runs parked in the approval-required state (`status: completed`,
`conclusion: action_required`, no jobs and no check runs), so the required contexts never report and the PR stays
blocked forever – GitHub's documented way past that gate is a GitHub App installation token (or PAT) for the PR branch
push and PR API call (GitHub docs: GITHUB_TOKEN, verified 2026-12-21). The rolling-PR workflows request
`permission-contents: write` and `permission-pull-requests: write`; the app installation carries both. App-token pushes
are not suppressed: the bot commits on `main` trigger `lint` (no path filter), while `builder` and `version-guard`
path-filter their `push` triggers to their inputs – `builder.yaml` to its monitored app paths (`MONITORED_FILES`) plus
its workflow files, `version-guard.yaml` to the device-visible app paths (`is_device_visible`) – so the docs-only
changelog/state pushes trigger only `lint`; `mise run validate:workflow-paths` compares both filters against those
in-workflow sources and fails `mise run check` on drift. Push runs of `builder` and `version-guard` use a commit-unique
concurrency group (`github.sha`), so no push run is cancelled or replaced by a later push: a skipped push's commits
would fall outside the next push's `before..HEAD` diff (GitHub replaces a pending run in a shared concurrency group).
`builder`'s per-app builds still cancel a superseded build for the same app via `build-app.yaml`'s concurrency, so the
newest push touching an app wins and `Build gate` accepts that `cancelled` matrix on push (the `Build gate` bullet
below). The winner is the build that joins the per-app group last – normally the newest push, but a delayed older run
can join late, cancel the newer push's build and win at the older commit; the newer push's version tag is then
unpublished until publish-reconcile's daily self-heal dispatch (§"apk package version policy"). Dependency-bump PRs
merge via GitHub's **native auto-merge**: `.github/renovate.jsonc` sets `platformAutomerge: true`, the repository
setting "Allow auto-merge" is on. Renovate enables auto-merge on the PR and GitHub merges it the moment every required
check is green on the PR head – merging does not wait for the hosted Renovate app's run cadence. The required checks are
the *only* merge gate in this configuration – with none set, GitHub merges auto-merge PRs without waiting for CI (GitHub
docs' own warning) – so the required set below must stay in sync with the workflows: renaming a job, adding an app (its
`Lint app <name>` leg), or dropping a check needs the same change in the `main-required-checks` ruleset.

Required set (contexts are the job `name:` strings):

- `Find apps`, `Mise check (lint + validate)`, `Device-visible app changes require a version bump`, `Initialize builds`,
  `Build gate` – unconditional on every PR. `Build gate` (builder.yaml) folds the conditional `Build <app>` matrix into
  one static context: required checks must report on every PR, the matrix only runs when init finds changed app files,
  and the multi-arch build is a real gate for apk-pin PRs – the per-arch Alpine index race can fail one arch while the
  other passes (§"apk package version policy"). It passes on `skipped` (and on a `cancelled` matrix on push, superseded
  by a newer push's same-app build) and fails on a failed init or any other non-success matrix result.
- `Lint app hd-idle`, `Lint app hickory-dns`, `Lint app nfs-server` – the find-addons matrix is repo-static (three
  apps).
- Deliberately not required: `Action supply-chain review (shadow)` (path-filtered, shadow phase – see §"CI: AI
  supply-chain review of action bumps"), `Build <app>` (dynamic matrix names; skipped legs never report), the
  dep-bump/publish-reconcile/vendir-sync workflows (post-merge or scheduled only).

Protection specifics: `strict_required_status_checks_policy: false` – no "require branches up to date". With it on,
every merge invalidates every other in-flight PR, and each invalidation becomes a rebase plus a fresh CI cycle; without
it, a PR's CI certifies its head against the `main` of that moment and the merge lands on a newer tip. Accepted trade
for dependency bumps: file-disjoint updates re-validated against a slightly newer tip add no signal (per-dep rationale
in renovate.jsonc's rule descriptions). `main-basic-rules`' `required_linear_history` rule pairs with the top-level
`automergeStrategy: rebase` (one uniform merge method for every automerged PR: one conventional commit per bump, no
merge bubbles; GitHub replays the branch's single commit onto the tip at merge time – which also requires the repository
setting "Allow rebase merging" to stay enabled). `rebaseWhen: conflicted` keeps Renovate from force-push-rebasing
behind-but-clean branches: green check runs stay attached to the unchanged head, so a batch opens in one window and
drains in parallel – the dep-bump workflow's apk-pin nudge still forces rebase with explicit `@renovate rebase` comments
when the Alpine index race requires fresh runs.

Schedules: `after 8pm on sunday` + `before 8am on monday` (12 h strip, Europe/Zurich), owned by one packageRule matching
every manager EXCEPT the dockerfile manager – apk pin and base-image updates are unscheduled (the fast lanes: PRs open,
and automerge-class ones automerge, on the next Renovate run at any time of week). The hosted app's runs are irregular
and `updateNotScheduled` (default `true`) suppresses branch/PR creation outside the window, so a missed run pushes a
whole week's other bumps out by a week. Batch intent: non-apk PRs open Sunday evening, required checks run in parallel,
releases already old enough for the release-age floor (§"CI: Renovate release-age floor") merge before Monday 8am,
younger ones automerge mid-week once their floor elapses; apk and base-image PRs bypass the batch entirely.
`automergeSchedule` stays unset ("at any time"): a batch whose CI finishes after 8am should still land instead of
waiting a week. When changing this setup, apply the rulesets (and "Allow auto-merge") *before* flipping
`platformAutomerge` on. The GitHub-side wait exists only for an *armed* PR: with no required contexts, GitHub merges an
armed PR the moment Renovate arms it – even while its checks are still pending or yet to start – so in that window
Renovate's own observed-green is the only validation. Arming is Renovate's act: at its run cadence, and only once its
own conditions pass (release-age floor, observed green checks) – a green but unarmed PR merges nothing, however live
`platformAutomerge` is, until the next run arms it. And once a required context is added, heads that predate it can
never report it – they must be merged or rebased before the rule applies.

## CI: Renovate release-age floor

`.github/renovate.jsonc` sets a repo-wide `minimumReleaseAge` of `3 days` with `internalChecksFilter: flexible`
(mechanics verified against the [minimum release age](https://docs.renovatebot.com/key-concepts/minimum-release-age/)
and [configuration options](https://docs.renovatebot.com/configuration-options/#internalchecksfilter) docs, 2026-11-29).
The floor is a dependency cooldown in the supply-chain sense (rationale and duration guidance:
[cooldowns.dev](https://cooldowns.dev); the 3-day floor sits at that site's balanced recommendation). Every release
younger than 3 days is "pending": Renovate still opens branch and PR immediately inside the schedule windows above and
attaches a `renovate/stability-days` status check that stays pending until the release ages out, then flips to success.
Under the default `strict` filter, pending releases suppress branch/PR creation entirely (dashboard-only) and compound
with the weekly window into 3–10-day latencies; `flexible` keeps PRs visible and caps the extra latency at the floor
itself.

- The soak's sharper mechanism: a pending branch chases the newest release. A hotfix published within a broken release's
  3-day window rolls the branch forward and resets the clock to the fix's timestamp, so the broken version is never
  adopted; a `strict` filter would instead merge the aged broken release while the fix is still pending whenever the
  weekly window lands inside the fix lag.
- Accepted trade-offs: the PR path executes a pending release before the soak completes (CI runs on the freshly-opened
  PR); humans can merge a pending PR early – the check is advisory and must NOT become a required context (it exists
  only on Renovate branches and would block every human PR); merges spread mid-week instead of clustering in the Monday
  strip.
- The soak holds for every automerged class: Renovate arms GitHub's platform automerge only after its own checks –
  including the stability check – pass. Digest- and pin-typed updates are not exempt from the floor: Renovate ages them
  explicitly against the newest matching release's timestamp (source-verified 2026-12-09, Renovate `lookup/digest.ts`
  `applyMinimumReleaseAgeToDigestUpdate`; only an unversioned ref's `pinDigest` skips it) – with ghcr.io reporting no
  release timestamps they would pend exactly like version updates, so it is the floor override below, not an exemption,
  that keeps these updates out of the soak. The classes that occur here: base-image tag repoints (digest-only –
  automerged like the apk patch lane, §"Base image version policy"); version bumps carry their new digest along; and the
  one-time `pinDigest` update that digest-pins the devcontainer image (top-level `pinDigests`; manual – no automerge
  rule matches the devcontainer manager).
- The ghcr-image managers (dockerfile: base-image ARG defaults + apk pins; devcontainer: the devcontainer image)
  override the floor to `0 days`: rationale in renovate.jsonc's floor rule – in short, ghcr.io reports no release
  timestamps and the apk datasource's support is only partial, so under `timestamp-required` a nonzero floor holds these
  updates pending indefinitely over green required checks (observed: devcontainer v6 PR #84, fixed 2026-12-09), while
  the multi-arch build and human review gate the dockerfile manager's updates and the devcontainer manager stays manual
  regardless.

## CI: Renovate package-rule matching

`matchPackageNames` matches a dependency's resolved `packageName` only – never the `depName` PR titles show
(source-verified in the pinned Renovate 45.3.0, `dist/util/package-rules/package-names.js`, 2026-12-03). For custom
managers, `packageName` is the `packageNameTemplate` expansion when the manager defines one, else it defaults to
`depName`. Matching packageRules merge, and later rules override only the fields they set – a rule that omits a field
inherits it from any broader matching rule. Hence the discipline in this config: custom.regex rules match the
packageName spelling and keep no dual spellings; manager-wide rules are scoped by package; merge-critical fields
(`automerge`, labels) are set explicitly in each rule rather than left to inheritance; `automergeStrategy` is uniform,
so it lives once at top level; the weekly schedule strip is owned by one dedicated rule – a schedule mismatch across
managers would open one-sided desync PRs, so the strip must not be spread over per-manager copies.

## CI: needs-review label

The `needs-review` GitHub label marks an automated change whose merge-readiness green CI cannot certify – a human must
review it before merge. It is a disposition label, orthogonal to the Renovate category labels (`apk_pin`, `base_image`,
`github_actions`, `mise_tools`, `supervisor_pin`), and both directions of its invariant hold by construction: every
Renovate lane without a matching automerge rule carries the label (apk pin minor/major, base-image Alpine branch bumps,
devcontainer image updates, GitHub Actions majors and digest updates, the always-manual actions `home-assistant/{/,}**`
and `nick-fields/retry`, mise and hk majors, and the release-notes-only reviews `gh-actions-lock` and the entire-plugin
set), and nothing labeled `needs-review` automerges. If a lane gains automerge, removing the label from its packageRule
is part of that change. `addLabels` from multiple matching rules union (the gh-actions-lock rule's three labels prove
it), so a package scoped into several rules is labeled once. The label's GitHub description states the same semantics.

## CI: Renovate post-upgrade command execution

Renovate can run custom commands inside an upgrade PR (`postUpgradeTasks`), but only commands the Renovate operator
allowlists: `allowedCommands` in the self-hosted configuration (formerly `allowedPostUpgradeCommands`; an empty
allowlist runs none). The Mend-hosted app allowlists only its own fixed set of pre-approved commands – undocumented,
discoverable from the app's log output – and Free plans can neither modify nor request any ([Mend-hosted
FAQ](https://docs.renovatebot.com/mend-hosted/faq), verified 2026-12-03). Anything that must execute as part of an
upgrade is therefore a CI workflow: the dependency-pin changelog fill (dep-bump) and the entire-plugin agent-file
refresh (refresh-entire-managed-files).

## CI: Renovate devcontainer manager

The `devcontainer` manager covers `.devcontainer.json`'s `image` pin (`ghcr.io/home-assistant/devcontainer:5-apps`); the
`mise:latest` feature is unversioned and stays unmanaged. The image's discrete tags form an `N-<variant>` series
(`-supervisor` 1–5, `-addons` 1–3, `-apps` 3–5); docker versioning reads the leading integer as the major, so a
successor tag like `6-apps` is a major bump, while the sha-suffixed rolling tags (`apps-<sha>`) and the bare floating
tags are not versions and yield nothing (verified 2026-12-03 in Renovate 45.3.0's docker versioning and against the GHCR
tag list). No automerge rule matches the manager, so its bumps stay manual in the weekly strip, and they ride the ghcr
release-age exemption (the floor rule matching dockerfile + devcontainer) – without it a ghcr update's stability check
pends forever over green required checks (the v6 PR #84 case, fixed 2026-12-09). The image dep is digest-pinned: the
top-level `pinDigests` adds the digest via a one-time pin update and Renovate maintains tag+digest together afterward
(the manager itself hardcodes `pinDigests: false` for its feature deps; source-verified 2026-12-09).

## CI: Renovate mise manager

The `mise` manager turns every mise.toml `[tools]` pin into a dependency (datasource per backend: plain tools such as
`go`/`node` through the mise registry's own config, `go:` package paths through the go datasource, `conda:` names
through the conda datasource, `github:` through github-releases) and updates mise.lock together with the pin by running
`mise lock <bumped tools>` on the update branch (targeted, safe mode; source-verified 2026-12-13 in Renovate 45.17.1,
`dist/modules/manager/mise/`).

- **Pins are exact, never partial selectors**: with a mise.lock present, a partial selector (`<major>[.<minor>]`, e.g.
  `1.26`) becomes a lockfile-only dependency – `rangeStrategy: update-lockfile`, `isLockfileOnly`, the lockfile's
  version as `lockedVersion`, and an `allowedVersions` narrowing to the selector's line. When a newer patch is
  published, lookup generates the update with the unchanged selector as `newValue`, and the downgrade guard (it compares
  the locked version against that `newValue`) drops it with `Unexpected downgrade detected: skipping`: no patch PR is
  ever opened, and the line's newer minors are filtered out by `allowedVersions` too. Verified 2026-12-13 against this
  repo: `go = "1.26"` with mise.lock at 1.26.11 dropped the 1.26.12 update (upstream item: `TODO.md`).
- **conda pins are looked up in conda-forge**: the conda datasource's default registry is anaconda.org's unqualified
  package endpoint (`https://api.anaconda.org/package/`), which expects a channel/owner segment rather than a bare
  package name (unqualified `numpy` 404s; `conda-forge/numpy` and `anaconda/numpy` resolve), while mise's conda backend
  takes every package from a channel, `conda.channel` defaulting to conda-forge. The manager carries only the tool name
  into the packageName – mise's `channel` tool option never reaches the datasource (source-verified 2026-12-13 in
  Renovate 45.17.1, still true on `main`) – so one manager-wide packageRule routes every `mise`+`conda` lookup to
  `registryUrls: https://api.anaconda.org/package/conda-forge/`. A pin with an explicit non-default channel needs a
  later packageRule overriding `registryUrls`, since the manager cannot see the option (upstream item: `TODO.md`); the
  datasource also accepts channel-qualified packageNames (`conda-forge/numpy`, its docs' form). Verified 2026-12-13 in
  Renovate 45.17.1 by local dry-run lookup.
- **`go:` pins inside untagged nested modules stay outside Renovate**: the mise manager turns a `go:` tool into a
  dependency whose `packageName` is the package path without the `go:` prefix (PR titles show the prefixed `depName`)
  and sets `isGoPackagePath`; the go datasource then tries the package path followed by each candidate module prefix
  (`getModulePathCandidates`), longest first. Upstream `entireio/external-agents` has no tags for
  `agents/entire-agent-goose`: its `@v/list` is empty and the proxy's `@latest` is a pseudo-version for the repository
  default-branch HEAD commit, which need not touch the module subtree (verified 2026-12-16: `@latest` returned
  `v0.0.0-20261120132539-709c2a4e1801`, a merge touching only `agents/entire-agent-sarvam`). When `@v/list` is empty,
  Renovate adds that `@latest` pseudo-version as the sole release (`getVersionsWithInfo`); its semver ordering makes it
  a patch update the mise automerge rule accepts. One packageRule disables the dependency (`enabled: false`, matching
  the module-path prefix as `packageName`), keeping the pin under `bump:entire-agent-goose` /
  `validate:entire-agent-goose-pin`; delete that rule together with the tasks once upstream tags the module (the tasks'
  retirement guard). The candidate-module fallback ships in Renovate 45.30.1 (`renovatebot/renovate#48659`). Package
  paths themselves are not Go modules and return 404 from the proxy.
- **Release-aware pins are unprefixed**: `mise lock` runs in the Renovate sandbox under safe mode with the sandbox's
  default settings, so mise's built-in `minimum_release_age` (default `24h`) applies and project `[settings]` cannot
  override it – safe mode ignores them (upstream item: `TODO.md`). Release-date-aware backends (`packslip:`, `github:`)
  exempt an exact request from the cutoff only when the request string equals the release's bare version: packslip's
  `ends_at_exact` compares it against the packslip version list, and the github backend refuses a prefixed spelling with
  "install it by naming the version exactly" (source-verified 2026-12-13 in mise 2026.12.7, `src/backend/packslip.rs`,
  plus behavior probes of both backends under `MISE_SAFE=1 MISE_MINIMUM_RELEASE_AGE=24h`). A `v`-prefixed pin (`v2.7.2`)
  therefore misses the exemption, and `mise lock` fails with `no release … matching v2.7.2 can be installed` whenever
  the bumped release is younger than the cutoff. Keeping the pins bare takes a packageRule, not just a bare pin:
  `semver-coerced`'s `getNewValue` strips a tag's `v` only when the reported current version is the `v` form of the pin,
  and with a mise.lock the manager reports the lock's bare version as the current one – so Renovate rewrites even a bare
  pin with the raw tag on every bump (verified 2026-12-14 in Renovate 45.30.1 with a v-prefixed mise pin: identical
  config and pin, with vs without mise.lock → `v2.7.2` vs `2.7.2`). The `mise` `extractVersion` rule for the affected
  packages (`arbitre`, `fnox`, `goose`, `htmd-cli`, `dockerfmt`, `entireio-cli`, `rumdl`; the manager already strips the
  prefix for most registry tools and for explicit `aqua:` pins) normalizes the datasource versions instead, keeping the
  lock step's pins bare (verified: `2.7.2` with the lock in place). `entireio-cli` and `rumdl` install through aqua, so
  a `v` pin cannot break their lock step (aqua is date-blind) – they are in the rule for the spelling alone. Upstream
  item: `TODO.md`.

## CI: GitHub Actions workflow lockfiles

Workflows reference actions by version tag, and `.github/workflows/actions.lock` (machine-generated by the
`gh-actions-lock` gh extension; schema still `v0.0.x`, the format may move) records per dependency entry the `ref` the
commit resolved from, the commit itself, and `owner_id`/`repo_id` – including the transitive dependencies of composite
actions, which the workflows' own `uses:` pins cannot express. Once a workflow is onboarded (listed in the lockfile's
`workflows:` section), GitHub runs each dependency's recorded commit and rejects the run when a dependency is missing
from the lockfile, so a tag repointed upstream cannot change what runs. Local self-repository refs (`$/…`) need no lock;
reusable-workflow calls are not lockable (upstream: github/gh-actions-lock#179).

- The extension is pinned in two places that one Renovate `custom.regex` manager updates together (the hk-pair pattern):
  the `gh` tool's `postinstall` in `mise.toml` (`when = "always"`, so a pin bump applies at the next
  `mise install`/`mise use`; guarded against CI – CI never runs the extension, Renovate installs it in its own sandbox,
  and an unauthenticated install there risks API rate limits failing `mise install`) and the top-level
  `constraints.ghActionsLock`, which Renovate passes verbatim to `gh extension install --pin` (resolveToolConstraint
  returns a configured non-empty string unvalidated; verified against Renovate's source, 2026-12-01).
- The `helpers:pinGitHubActionDigests` preset is gone: the github-actions manager regenerates the lockfile once per
  update branch after writing the updated workflow, keeping every other pin as locked. Floating refs are not tolerated
  anywhere – the lint gate's `unpinned-uses` policies (`'*': hash-pin` in both linter configs, no per-org exceptions)
  fail a branch ref without a lockfile entry, so a floating ref is a gate error rather than a policy exception; and once
  onboarded, a branch ref would freeze at its recorded commit at runtime anyway.
- Upstream drift (a moved tag, a replaced repository, a commit on no branch or tag) produces no Renovate PR – no version
  change, no update. `.github/workflows/lockfile-drift.yaml` runs arbitre's online `actions-lock-drift` rule (plus the
  offline `actions-lock` sync rule) daily on main; the offline rules also run in the hk lint gate on every PR.
- The AI supply-chain review (§ below) reads its bump units from the lockfile entries, not from workflow `uses:` pins.

## CI: AI supply-chain review of action bumps

`.github/workflows/action-bump-review.yaml` has a read-only Copilot agent
(`.github/agents/action-supply-chain-review.md`, pinned model, strict JSON verdict) assess the upstream diff of every
changed lockfile entry on `renovate/*` PRs (a Renovate version bump moves the entry's ref and recorded commit together)
– except bumps of the popular actions that gate on Renovate's minimum release age instead (`.github/renovate.jsonc`'s
release-age rule: GitHub's `actions/*` and `jdx/mise-action`) – and post the verdict as a PR comment; the job's
conclusion is the check a later automerge policy gates on (shadow phase until then). The Copilot CLI comes from mise
(`[tools] copilot`, backend `aqua:github/copilot-cli`, pinned in `mise.lock`) – the mise manager bumps it and the
minor/patch automerge rule merges it like any other repo tool. Facts below verified against Copilot CLI 1.0.112
(2026-11-16), CLI-surface facts (flags, `--reasoning-effort` values, the `--max-ai-credits` minimum) re-verified against
1.0.114 (2026-11-23); CLI flags: [programmatic
reference](https://docs.github.com/en/copilot/reference/copilot-cli-reference/cli-programmatic-reference), [billing in
Actions](https://docs.github.com/en/copilot/concepts/agents/copilot-cli/copilot-cli-in-github-actions).

- Auth env precedence is `COPILOT_GITHUB_TOKEN` > `GH_TOKEN` > `GITHUB_TOKEN` > stored login: a `GITHUB_TOKEN` in the
  environment that lacks the Copilot Requests permission silently shadows an existing login and fails auth. CI relies on
  this order – passing the workflow's `GITHUB_TOKEN` bills Copilot CLI usage to the repository owner's Copilot seat on
  personally-owned repositories (no PAT needed).
- In `-p` runs every tool request that would prompt is denied. Exception: shell commands the CLI classifies as read-only
  run *without asking* – so `--deny-tool shell` (deny rules beat every allow rule and mode) is what actually closes the
  shell surface for the reviewer agent, alongside `--deny-tool write`, `--deny-tool memory`, `--disable-builtin-mcps`
  and `--disallow-temp-dir`.
- `--max-ai-credits` hard-caps a session's spend; its minimum is 30.
- `--usage-output-file` writes final usage JSON (`totalPremiumRequestCost`, `providerModelMetrics[].usage` with token
  classes) – the workflow includes it in the PR comment for cost calibration.
- Repository-level custom agents (`.github/agents/<id>.md`, id = file name without extension) are only discovered in
  prompt mode with `--trust-folder`.
- `--reasoning-effort` accepts none/minimal/low/medium/high/xhigh/max; Claude Sonnet 5.5 accepts `high`
  (smoke-verified).
- The compare API omits `files[].patch` for binary or oversized files (source: [compare
  commits](https://docs.github.com/en/rest/commits/commits#compare-two-commits)): files without a trusted-side
  reconstruction are surfaced as explicit unreviewable notes and the agent's verdict rules fail closed on them.
- The reviewer input file is capped at 500000 bytes (`.github/scripts/review_input.py enrich` assembles it): the diff
  comes first and one that does not fit is truncated with an explicit marker, which the agent must treat as
  unreviewable; context sections (upstream commits with authorship and signature state, tag/release context with release
  notes, BASE-revision workflow files referencing the action, the PR description) are appended in that priority order
  only while the budget has room – an omitted section leaves a one-line note in the file.
- Files whose patch the compare API omitted get their diffs reconstructed trusted-side: the workflow fetches the old and
  new git blobs (one `git/trees/{old}?recursive=1` call maps the old-side blob SHAs; `files[].sha` is the new side's)
  and `review_input.py` inserts capped unified diffs into the diff phase – per-file cap 128 KiB with an explicit
  truncation marker, NUL-sniff binary detection, `*.map` skipped as derivative of the `src/` patches, at most 4 files.
  Verified against nick-fields/retry v2.9.0→v3.0.0 (~1 MiB – truncates at the cap), 2026-11-17.
- Digest-to-tag matching uses `repos/{owner}/{repo}/tags?per_page=100`; its `commit.sha` is the commit the tag points
  to, so annotated tags match too (verified for both tag styles against jdx/mise-action and git/git v2.44.0, 2026-11-16;
  source: [list repository tags](https://docs.github.com/en/rest/repos/repos#list-repository-tags)).
- Renovate's update PRs regenerate the lockfile and rewrite the `uses:` refs it covers (via the gh-actions-lock
  extension), touching nothing else in a workflow (mechanics: §"CI: GitHub Actions workflow lockfiles"). The review
  workflow's tamper guard therefore normalizes everything after `@` on a `uses:` line: mechanical ref rewrites of any
  pin pass, and any other edit to the file – new steps, changed arguments, a dropped guard – trips. A ref left without a
  lockfile entry cannot float through: the runtime and the lint gate reject unrecorded refs.
- Classification is per lockfile dependency entry, grouped per slug and paired within its class (direct = listed in the
  lockfile's workflows section, else transitive – one slug can hold both, e.g. home-assistant/builder's direct tag key
  and its digest-keyed transitive self-reference): `review` (ref and commit moved together; the compare runs between the
  two recorded commits), `repointed` (commit moved while the ref stayed, or the ref moved without a commit change –
  manual review; the drift check surfaces the same event on main), `added`/`removed`, and `malformed` (a commit that is
  not a 40-hex SHA-1; fail closed).

## CI: HA contributors blog watch

The `ha-blog-watch` workflow tracks the contributors blog's `apps` category weekly (Monday 05:00 Europe/Zurich, plus
`workflow_dispatch`) so app-relevant upstream changes surface early. Facts verified 2026-12-04 and 2026-12-05 against
the live feed and goose 1.61.1:

- `mise run watch-blog` (`.mise/tasks/watch-blog.sh`) fetches `https://contributors.home-assistant.io/blog/rss.xml` –
  one complete RSS document, no pagination – filters `//item[category = 'apps']` via `xee` XPath and diffs the items
  (newest first) against the processed URLs in `.github/ha-blog-watch.json` (keys = post URLs; entries carry title,
  published, processed_at – both RFC 3339 UTC: the feed's RFC 822 pubDate converted at ingest and the processing moment,
  enforced by `validate:watch-blog` – a `seeded` marker and the verdict). Zero LLM spend when nothing is new.
- Each new post is downloaded, converted to Markdown with `htmd` (`--ignored-tags head,script,style,header`,
  `--heading-style setex`) and reviewed headless by `.agents/recipes/ha-blog-apps-review.yaml`
  (`GOOSE_MODE=auto goose run --no-session --quiet --output-format=json`). The structured verdict is extracted through
  the jq gate `metadata.status == "completed"` → `.messages[-1].content[0].text` → `fromjson` (the validated JSON is
  appended to the agent's final message, not a line of its own); goose enforces the recipe's `response.json_schema`,
  while the task re-checks the contract (actionable ⇒ relevant; relevant ⇒ non-empty report and at least one affected
  app; not-relevant ⇒ empty `apps`) with one retry. A post is marked processed only after a recorded verdict – failed
  reviews stay pending and are retried next run (task exit code 1).
- Findings surface as `::error`/`::warning` annotations (actionable / relevant-only; review failures are `::error` too)
  and in the job summary with per-post reports; the job itself stays green – a red scheduled run is reserved for
  infrastructure failure.
- Two-job split: the review job runs the agent with `persist-credentials: false`, so the agent never holds repo-write
  credentials; only the state-commit job (gated on `state_changed`, partial state included), whose `GITHUB_TOKEN` stays
  read-only, commits `chore: record processed HA contributors blog posts` to main (push races retried via rebase). It
  authenticates the push with a short-lived `haos-apps-committer` GitHub App installation token
  (`actions/create-github-app-token`; repo secrets `HAOS_APPS_COMMITTER_CLIENT_ID` and
  `HAOS_APPS_COMMITTER_PRIVATE_KEY`, synced via `fnox`) – why, §"CI: Branch protection and platform-native automerge".
- The recipe pins provider/model in its `settings` (openrouter, `z-ai/glm-5.3-flash`); the task exports them as
  `GOOSE_PROVIDER`/`GOOSE_MODEL` read back from the recipe file (single source of truth), and CI supplies the
  `OPENROUTER_API_KEY` repo secret. The recipe's keenable web-search extension authenticates via the `KEENABLE_API_KEY`
  repo secret: the recipe declares `env_keys` plus an `X-API-Key: $KEENABLE_API_KEY` header and goose substitutes it
  from the process environment (source-verified upstream, including the OS-env resolution); an unset key only degrades
  the recipe to the curl fallback (the task prints a note).
- Tooling in mise.toml `[tools]`: `github:aaif-goose/goose` and `github:letmutex/htmd-cli` (Renovate: github-releases
  datasource) plus `conda:xee-rust` (Renovate: conda datasource, channel pinned in `.github/renovate.jsonc` – §"CI:
  Renovate mise manager"; the github: backend would build from source). xee's `xslt` subcommand panics even on XSLT 1.0
  stylesheets – only `xpath` is used, whose sequence output is a JSONiq-style parenthesized list with raw
  control-character delimiters (escape the tabs for jq validity, never strip the trailing commas – they are the element
  separators; the XPath expression's `normalize-space()` guarantees no whitespace runs – hence no tabs – inside the
  fields, so jq decodes the delimiters back) and a `count()` query cross-checks the extraction. `watch-blog` re-declares
  the three task-specific tools in its `#MISE tools` header: mise auto-lazies github: tools that lack registry bin
  metadata (cosmetic shim warnings, skipped by plain `mise install`), and the task header guarantees the install at task
  start – its version pins are `mise lock`- and Renovate-covered like the top-level ones.
- The recipe's response-schema `apps` enum is the one deliberately hardcoded app list; `validate:watch-blog` (part of
  `mise run check`) diffs it against the repository's `<app>/config.yaml` directories, so adding or removing an app
  fails the gate until the enum is updated – everything else in the recipe discovers apps dynamically (`*/config.yaml`).
- Local flags: `--dry-run` (diff only, no writes), `--seed` (mark all unprocessed as processed without reviews; also
  creates the state file), `--limit <n>`, `--verdicts-out <file>` (verdict array for tooling).

## Entire: plugin management

The four entire plugins (graph, brain, investigate, run) are pinned in mise.toml `[vars]` (`entire_<name>_version` – the
single source of truth). One custom regex manager bumps all four pins as one grouped weekly PR without automerge (the
release notes are the review, as for gh-actions-lock – CI never runs the plugins); `bump:entire-plugins` is the manual
local equivalent. `entireio-cli`'s mise postinstall runs `entire:install-plugins` on every install/use (skipped in CI
like the gh extension postinstall); pinned plugins are skipped by `entire plugin upgrade`, so the task is the only
sanctioned update path. The `entireio-cli` tool pin itself keeps the mise rule's minor/patch automerge – accepted for
now that no gate executes `entire`, so a minor/patch bump lands effectively untested and the push-triggered refresh
workflow is its first real execution.

`entire:install-plugins` makes the installed plugins match the pins
(`entire plugin install <name> --pin <v> --yes --force`, dependency order graph before brain – brain declares Requires:
graph). A brain version change over an existing store follows the [upgrade
guide](https://docs.entire.com/guides/brain/upgrade) in spirit: record the pre-state, `entire brain stop`, tar the store
into `~/.local/state/entire-brain-backups/<repo-hash>/<UTC-timestamp>/` (keep-last-3, `tar -tzf`-verified, separate from
the active directory), swap the binary, and `entire brain start` before the storage checks (an EXIT trap re-runs the
start on failure, so the paused brain is never stranded). The doc's checkpoint-refs backup is deliberately dropped –
plugin swaps never rewrite those refs (the git hooks write them; migration touches only the store) – and the global
memory store is not backed up (it held zero records at verification; revisit if the global store is used). Brain
downgrades over an existing store are refused (older clients cannot reopen a migrated store); the downgrade check
degrades to a no-op when the brain plugin itself is absent, since only the CLI can name the store path.

`entire:setup-plugins` re-runs the generator commands (`entire graph setup --repo <repo root>`,
`entire brain setup --no-backfill`) so `.entire/agent-guide.md` (regenerated in full by every setup run) and the managed
`entire-agent:begin/end` block in AGENTS.md match the installed plugins, then reports the git diff without committing.
CLAUDE.md is a symlink to AGENTS.md (the setups write through it), so the refresh flow tracks AGENTS.md only. Its `--ci`
mode adds `--no-claude-hook` plus `--local-only --no-daemon` for unattended runners (no prompts, no hosted sync, no
watcher install) and auto-sets when the `CI` environment variable is defined. The `refresh-entire-managed-files.yaml`
workflow runs both tasks on every main push touching mise.toml (pin and CLI bumps alike – in-sync pushes are no-ops, and
the weekly tool-batch merges alone fire the trigger) and opens a rolling `entire-plugins-update` PR when the generated
files drifted (vendir-sync pattern). The hosted app runs no custom post-upgrade commands, so Renovate cannot generate
the files itself (§"CI: Renovate post-upgrade command execution").

`validate:entire-plugins` alarms on installed ≠ pin; it is local-only because CI installs no plugins. Verified against
entireio-cli v0.13.5 with graph/brain v0.6.0 and investigate/run v0.1.0, 2026-12-03.

## Entire: session data on entire.com

Entire stores agent checkpoints as git refs (`refs/entire/checkpoints/<2-char shard>/<ULID>`; backend in
`.entire/settings.json`, `checkpoints.primary.type`) and pushes them to every git remote together with the code.
entire.com renders session pages and the sessions list from its ingested server-side copy of that data, not live from
the git refs – deleting a checkpoint therefore needs extra steps to disappear there too:

- `entire checkpoint delete <full-id>` (full ID, no prefixes) removes a checkpoint from the repository and from every
  git remote that holds it, but not from the server-side store: already-ingested sessions keep appearing, and no CLI
  command or API endpoint deletes a server-side session (the sessions API offers rename and share/unshare only). Run
  `entire repo mirror resync /gh/OWNER/REPO` afterwards – it queues a fresh mirror sync on the repository's clusters;
  sessions whose checkpoints no longer exist anywhere in git then drop out of the repo-scoped sessions list. Orphaned
  server-side objects can keep resolving via direct URLs, and count badges may stay inflated.
- The user-scoped cross-repo index (`/me/sessions`, served by the account's home cell) is a separate copy that updates
  independently of the repo-scoped view and can keep listing deleted sessions after the repo-scoped list is clean.
- The `Entire-Checkpoint: <id>` commit trailer is the anchor that re-associates a kept checkpoint with its commit after
  a history rewrite: keep it on every commit whose checkpoint is kept. Stripping it severs the association (the
  checkpoint resolves without branch membership) and hides the session from the entire.com list after the next resync.
- `commit_linking: "always"` in `.entire/settings.json` links every commit – hand-made ones included – to the most
  recent sessions in the worktree; the default (key absent) prompts per commit instead. Keep it unset unless all commits
  in the repository are agent work.

Verified against Entire CLI (dev build) and docs.entire.com (checkpoint delete, security), 2026-11-29.
