<!-- https://contributors.home-assistant.io/apps/guides/presentation/#changelog -->

# Changelog

## 0.7.12

- Internals: no behavior change – the `Dockerfile` pins the base image to the `3.24` branch tag plus its digest: the
  mutable branch tag tracks the branch's newest point release, the digest fixes the image content, so rebuilds are
  reproducible and future base-image updates arrive as deliberate app releases. No configuration change.

## 0.7.11

- New: the app brings a replugged drive back by itself – it periodically triggers the system's automount for shares
  whose drive has not remounted yet (about every 2.5 minutes), so recovery no longer waits for something else to access
  the drive first. A replugged share serves its content again within about three minutes at worst.

## 0.7.10

- Fix: the mirror of a share removed from the configuration is now removed with it – previously its empty directory
  stayed visible to NFS clients under the exported tree forever. Directories a remaining nested share needs stay in
  place (as plain directories), and everything the pseudo root no longer needs is cleaned up on the next app start. The
  cleanup runs only at app start (it can never have work while the app runs) and never touches anything inside a live
  share's mirror.
- Fix: a drive unplug/replug now really swaps the share's export mirror – a mount-state check never matched, so the
  fresh mirror was stacked on top of the stale one (leaking one hidden mount per cycle). An unplug that also removes the
  share's mountpoint directory is now detected: previously such a share kept serving the detached drive's stale content
  until the app was restarted.
- Fix: a configured share whose directory does not exist yet (drive not plugged in at app start) now gets its empty
  fallback directory created on first apply, instead of exporting a path that does not exist. HAOS keeps the automount
  placeholder for an unplugged media drive in place; the app now treats it as "drive detached" instead of failing on it.
- Fix: share paths with `.` or `..` components are rejected (they could resolve a mirror outside the exported tree), and
  a missing `shares` configuration key is reported as "no shares configured" instead of a confusing path error.

## 0.7.9

- Internals: no behavior change – dash punctuation in comments, log messages and `config.yaml` is normalized to the
  repository's spaced en dash, and the `apparmor.txt`/`config.yaml` §-citations name the real section (en dash, not em
  dash). No configuration change.

## 0.7.8

- Internals: no behavior change – the `Dockerfile` is reformatted to the repository's uniform `dockerfmt` style
  (continuation-line indentation; the built image is unchanged). No configuration change.

## 0.7.7

- Internals: no behavior change – `config.yaml` is reformatted to the repository's uniform `ryl format` style (quote
  normalization; the parsed configuration is unchanged). No configuration change.

## 0.7.6

- Internals: no behavior change – the four privileged-binary AppArmor sub-profiles (`exportfs`, `nfsd`, `mountd`,
  `nfsdcld`) no longer carry the unscoped `signal (send)` grant. None of them sends signals to other processes
  (s6-supervise signals the daemons from the top profile label, which the peer-scoped receive rules already cover, and
  the nfsd-watch change cycle re-runs the nfsd-start script instead of signaling anything); same-process signal delivery
  stays covered by each sub-profile's `<abstractions/base>` include. The grants were docs-template headroom only. No
  configuration change.

## 0.7.5

- Maintainability: no behavior change – the `config.yaml` image comment matches the repository's one-line pointer style
  (CI image-name contract: README §"CI") instead of spelling out the per-arch image names.
- Maintainability: the remaining comment-hygiene items, no behavior change – the shares-schema comment points at its
  canonical `KNOWLEDGE.md` section instead of restating it; the `apparmor.txt` mountd network comment now matches the
  run script (no ports bound – export-cache upcalls) instead of contradicting it; the "Official docs template"
  signal-receive note is stated once in the sub-profile header instead of four times; and a dangling busybox-applet
  citation plus an episodic release-breakage parenthetical in `nfsd-start` are gone.

## 0.7.4

- Fix: board support information corrected. The `nfsd` kernel module the app requires is also present on Raspberry Pi
  3/4/5 and Home Assistant Yellow (the upstream kernel defconfigs of those boards enable it), not only on the
  Rockchip-based boards (ODROID-M1/M1S, Home Assistant Green). `DOCS.md`, `README.md` and the startup error message now
  state which Home Assistant OS boards ship the module (missing: generic-aarch64/generic-x86-64, OVA, ODROID-C2/C4/N2,
  Khadas VIM3) and link the upstream proposal to enable it everywhere. Raspberry Pi/Yellow support is derived from
  kernel configuration analysis, not verified on a device – please report if it does not hold.

## 0.7.3

- Maintainability: no behavior change – removed the stale `# hadolint ignore=DL3059` pragma from the Dockerfile (droast
  has no rule with an equivalent finding, so it was dead weight).

## 0.7.2

- Internals: pinned the nfs-utils apk package (2.6.4-r6): Alpine-side package updates now become explicit app releases
  guided by the CI drift check and auto-bumped by Renovate (like hd-idle's pins), instead of silently changing released
  images' package content on rebuilds. The app's runtime logic encodes nfs-utils's interface (exportfs's
  export-table/fsid semantics, the rpc.nfsd CLI, nfsdcld's client-tracking store format) – see the repository-root
  `KNOWLEDGE.md` apk package version policy.

## 0.7.1

- Maintainability: no behavior change (the comment-stripped scripts and the AppArmor rule lines are unchanged) – code
  comments slimmed to purpose + references, `KNOWLEDGE.md` tightened to durable facts and `TODO.md` pruned to open
  items. The narratives and procedures now live in the repository's `KNOWLEDGE.md` and agent skills, their single
  canonical homes.

## 0.7.0

- New: automatic drive remount handling (`nfsd-watch`). Shares backed by drives that are unplugged and replugged no
  longer need a manual app restart: the watcher detects mount changes at the configured share paths within its 30-second
  poll interval, refreshes the export configuration and restarts the kernel NFS server. While a drive is detached, its
  shares temporarily export an empty directory (previously the stale, detached filesystem content was served until the
  next app restart). Connected clients keep working across these restarts via NFSv4 state recovery.
- Internals: the nfsd-watch poll interval is overridable via the `NFSD_WATCH_INTERVAL` environment variable (integer
  seconds, minimum 5, default 30) – the lab harness sets it to 5 s (the floor) to keep its full-interval waits short.
  Regular installs are unaffected (the variable is unset there).
- Change: share paths, client networks and export options must not contain backslashes anymore; such configurations are
  rejected with a clear error at startup (and at save time by the schema). Backslash values could not be handled
  reliably by the mount-state detection that powers the watcher.

## 0.6.2

- Fix: every start failed with `rpc.nfsd   --no-nfs-version 3 …: command not found` – 0.6.1's shell-quoting reformat
  made the start script execute the whole command string as a single command name. All configurations were affected
  (found on-device after an auto-update); no configuration or data was touched.
- Diagnostics: start failures now state their actual cause. Failed setup steps (exports table refresh, the nfsd and
  rpc_pipefs mounts, the per-share mirror bind-mounts, the rpc.nfsd invocation) capture and log their error output;
  rpc.nfsd's exit status and command line are logged with the failure instead of the generic "check the app
  configuration" hint.

## 0.6.1

- Internals: the app's scripts were reformatted and quoting-hardened by the repository's new shell tooling (shfmt,
  shellharden, shellcheck) – no functional changes.

## 0.6.0

- Rename: the app's slug changed from `nfs` to `nfs-server` to match the app folder and image name. The slug surfaces in
  the installed slug, container and DNS names, the AppArmor profile name and the app's UI URLs (`/config/app/...`). The
  AppArmor profile's signal-receive peer globs (`*_nfs` → `*_nfs-server`) were adjusted to the new installed-slug form.
- Upgrade note: the Supervisor treats the renamed slug as a new app – existing installs must be uninstalled and
  reinstalled, and stored options do not survive an uninstall. Note your options before uninstalling. NFS clients are
  unaffected (they mount the host's IP on port 2049, not the app slug).

## 0.5.4

- Maintainability: code comments slimmed to purpose + references (the narratives now live in `KNOWLEDGE.md`, their
  single canonical home) – no behavior change (the comment-stripped scripts are byte-identical).

## 0.5.3

- Minor documentation fix.

## 0.5.2

- Report share bind-mount failures with an explanatory message.
- Move the lab fixture adapter out of the app dir.
- Improve docs.

## 0.5.1

- Reject duplicate share entries at startup: one option set applies per path and network pair (the kernel keeps a single
  export cache entry for it and silently applies the last `/etc/exports` line), so a second entry for the same path and
  network is now a configuration error with an explanatory message – identical duplicates (redundant) and same-path
  same-network entries with conflicting options alike. The same path with *different* networks remains valid
  (per-network options). The app configuration schema cannot express this cross-entry constraint (supervisor options DSL
  has no uniqueness construct).

## 0.5.0

- NFSv4 client state recovery: the app now runs the client-recovery tracker daemon (`nfsdcld`, part of the
  already-installed `nfs-utils` package) with its persistent sqlite store on the app's data volume, and mounts the
  per-network-namespace rpc_pipefs upcall channel it needs. NFSv4 clients that are connected across an app (re)start
  keep their state – open files, byte-range locks and delegations – reclaiming it from the tracker's records during the
  grace period, instead of losing it (previously, client recovery tracking could not work in a container).
- The grace period is only paid when there is client state to reclaim: after a boot with no recorded clients the server
  skips it entirely (the kernel's own fast path), and it ends early once all recorded clients have reclaimed. The
  default `grace_time` therefore grows from 10 seconds to the `lease_time` value (matching the kernel's 1:1 default
  ratio): idle clients (their state-manager renewals fire at ~lease/3 intervals) now get a full grace window to recover
  in, while fresh boots and restarts without connected clients stay instant.

## 0.4.0

- AppArmor support: ships a custom, tightened AppArmor profile (`apparmor: true` instead of disabled) – single top-level
  profile with per-binary sub-profiles for `exportfs`, `rpc.nfsd` and `rpc.mountd`, modeled on the official dev-docs
  template and the shipped dnsmasq app's profile:
  - the nfsd filesystem mount is restricted to the `nfsd` filesystem type (exact source string and mountpoint); the
    per-share bind-mount mirrors and their unmount are scoped accordingly
  - capabilities are granted explicitly and minimally (`sys_admin` for the mounts;
    `net_bind_service`/`setgid`/`setuid`/`dac_override` in the daemon sub-profiles) – note that AppArmor mediates
    capabilities even when the corresponding operation rule (e.g. the mount rule) already passes
  - network access is mediated (a profile without any network rules would leave it unmediated entirely): allowlists for
    inet/inet6 stream+dgram (supervisor API, DNS, the healthcheck probe, RPC sockets) plus `netlink raw` for address
    detection; `rpc.nfsd` gets a blanket network deny (it only configures the kernel via procfs and creates no sockets)
  - verified on-device in enforcing mode: full boot, NFS client roundtrips (writable / read-only / pseudo-root exports)
    and a fresh reboot with the nfsd kernel module unloaded
- Drop the app-level module loading: the kernel's mount-time autoload loads the nfsd module itself (in kernel context,
  outside the AppArmor label – device-verified by rebooting with the module unloaded). The app no longer runs
  `modprobe`, and the configuration no longer maps `/lib/modules` into the app or grants the `SYS_MODULE` capability
  (`kernel_modules` removed).
- Slim the image: drop the unused tempio download (the app's rootfs contains no templates for it to render).

## 0.3.3

- Share configuration is now validated in the UI with regex constraints: share paths must be clean absolute paths under
  `/share` or `/media`, and the client network and export options must not contain whitespace or parentheses (defense in
  depth against malformed `/etc/exports` entries; see the option descriptions in the configuration dialog)
- Default share options no longer enable `async` (synchronous writes are the `exports(5)` default and much safer against
  data loss on crash; `async` remains available per share)
- New "Security notes" section in the documentation (authentication, access control, read-only defaults, identity
  mapping)

## 0.3.2

- Fixed clients' first write attempt after an app (re)start stalling for ~90 seconds: the server now always starts with
  a short grace period (10 seconds by default instead of the kernel's 90; configurable via the `grace_time` option) –
  the full-length grace only protects client state recovery, which the containerized server cannot provide (see the
  app's source repository knowledge file for details)

## 0.3.1

- Migrated to the current s6-overlay layout: the user bundle is now declared in
  `/etc/s6-overlay/user-bundles.d/user/contents.d/` (service definitions stay in `/etc/s6-overlay/s6-rc.d/`), removing
  the "defining user bundles in /etc/s6-overlay/s6-rc.d is deprecated" startup warning

## 0.3.0

- Fixed NFSv4 client mounts hanging forever: the kernel's nfsd resolves NFSv4 paths via export-cache upcalls that are
  serviced by `rpc.mountd` – the app now runs a `mountd` service (no network ports, legacy MOUNT protocol disabled)
- Fixed NFSv4 path resolution: the pseudo file system root now lives on the app's persistent `/data` volume
  (`/data/pseudo_root`, per-share bind mounts), as the container's root filesystem cannot be exported; client paths are
  unchanged (`host:/share/nfs`, …) and per-share options are now actually enforced
- Shares are exported with distinct numeric `fsid`s to keep the filehandle mapping unambiguous across the bind-mounted
  exports; the pseudo file system root itself is exported read-only without `crossmnt` (an NFSv3-only flag)
- Shares must be clean absolute directories (no empty path components); whitespace in share path/network/options is
  rejected with an explanatory error
- The default share options no longer enable `pnfs` (no benefit with a single server)
- Note: NFSv4 client state recovery after server restarts is not available for the containerized server (the kernel
  refuses the legacy/upcall-helper tracking outside the host's network namespace; see `KNOWLEDGE.md`) – fresh mounts and
  writes are unaffected

## 0.2.7

- No functional changes: comment cleanup, app design notes moved to the repository's `KNOWLEDGE.md`

## 0.2.6

- Share paths are now validated at startup: paths outside of `/share/` or `/media/` abort the app with an explanatory
  error (unmapped paths can never work and nonexistent ones would silently be created in the app's ephemeral filesystem)
- Removed pointless in-container permission checks on shared directories (the container runs as root, so they could
  never fire) – see `DOCS.md` for the permissions that actually matter (the client-side ones)

## 0.2.5

- Fixed the configuration option labels/descriptions in the UI: the translations file did not parse as YAML at all (a
  `:` inside a plain scalar string), the port label key used the wrong case (`2049/TCP` instead of `2049/tcp`) and the
  `shares` sub-option labels were nested at the wrong level (they must live under the option's `fields` key)

## 0.2.4

- Fixed the CI image build: the Dockerfile no longer relies on the `BUILD_FROM` build argument being provided by the
  builder actions (it isn't anymore), instead the base image (`ghcr.io/home-assistant/base`, multi-arch manifest) is
  pinned in the Dockerfile; the deprecated `build.yaml` was removed (base image, build arguments and labels now live in
  the Dockerfile, architectures are taken from `arch` in `config.yaml`)

## 0.2.3

- Removed the redundant kernel-level NFS version configuration from the startup script: `rpc.nfsd` configures the
  kernel's version set itself (and the shell's `echo`/`printf` in the app image can't write to `/proc/fs/nfsd` files
  anyway, as they issue a `writev(2)` which those files reject with `EINVAL` – that's what the misleading "Invalid
  argument" error was about)
- The NFS versions now get verified and logged after server start

## 0.2.2

- The app image is now built and published to `ghcr.io/salim-b/app-nfs-server` on CI: installing the app from the
  repository uses the prebuilt image instead of building it locally (local apps under `/local_apps/` are still always
  built locally)

## 0.2.1

- Fixed the kernel-level NFS version configuration: kernels may reject version writes that reference non-available
  versions with `EINVAL` instead of ignoring them; only the versions the kernel actually offers are disabled now, and
  the outcome is verified
- Replaced the obsolete `watchdog` option with a native Docker `HEALTHCHECK`

## 0.2.0

- Fixed startup failure: mount the kernel's `nfsd` filesystem at `/proc/fs/nfsd` (and try to load the `nfsd` kernel
  module) before configuring NFS versions and shares
- Fixed service definition to match `rpc.nfsd`'s behavior (it configures the in-kernel NFS server and then exits): the
  service is now an s6-rc `oneshot` instead of a supervised `longrun` with readiness polling that could never succeed
- Narrowed app privileges: replaced `full_access` with `kernel_modules` (maps host kernel modules into the app
  read-only, grants `SYS_MODULE`) and the `SYS_ADMIN` capability (required for mounting the `nfsd` filesystem)
- Disabled deprecated `armhf`, `armv7` and `i386` architectures.

## 0.1.0

- Initial release
