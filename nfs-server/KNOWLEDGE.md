# Development knowledge

Non-obvious facts about this app, collected so they don't have to be re-learned the hard way. Procedures (runtime
procedures, debugging playbook, extension guidance) live in the skill `nfs-server-runtime` (`.agents/skills/`);
repository-wide facts (supervisor rating formula, option-schema quirks, AppArmor mechanics, base-image shell gotchas) in
the repository-root `KNOWLEDGE.md`.

## Security rating – this app's ceiling

For the rating formula see the repository-root `KNOWLEDGE.md` §"Supervisor: app security rating". For this app: 5 + 1
(custom profile) − 1 (`SYS_ADMIN`) = **5** – the published-port +2 branch never applies (NFS needs its port), so 5 is
the design's ceiling; dropping `SYS_ADMIN` via the host-side nfsd mount road (TODO: "Upstream: host-side nfsd mount +
supervisor bind-mount") would reach 6.

## Security hardening – posture

A root container whose only high-risk capability is `SYS_ADMIN`, needed solely to mount the nfsd control filesystem in
the app's own procfs/network namespace – the nfsd kernel module is loaded by the kernel's mount-time autoload, outside
the app and its AppArmor label (root `KNOWLEDGE.md` §"AppArmor: mediation and profile mechanics"). A custom AppArmor
profile (`apparmor.txt`) enforces the mounts and the binary capabilities – no blanket `capability,` grant (§"AppArmor
profile – app-specific grants"). No `full_access`/`docker_api`/`host_pid`, so protection mode can stay enabled (the
gating mechanics: root `KNOWLEDGE.md` §"Supervisor: app security rating").

Why dropping `SYS_ADMIN` needs upstream work: the nfsd filesystem is instantiated per network namespace, so a
bridge-network app must mount it inside its own netns – a HAOS-side automount bind-mounted in would carry the host-netns
instance, mismatching the container's nfsd. The road is supervisor support for binding the host's `/proc/fs/nfsd` into
apps on demand plus `host_network: true`; the rating math cancels out (−1 host_network replaces −1 privileged) – the win
is zero capabilities, the cost is weaker network isolation.

## Host kernel nfsd availability per HAOS board

Verified against `home-assistant/operating-system` `dev` on 2026-10-29 (kernel 6.18.59): the board kernels ship
`nfsd.ko` on odroid-m1, odroid-m1s and green (explicit `CONFIG_NFSD=m` in
`buildroot-external/kernel/v6.18.y/kernel-arm64-rockchip.config`) and on rpi3-64, rpi4-64, yellow and rpi5-64 – the
pinned upstream Raspberry Pi defconfigs set it ([bcm2711_defconfig @
60ea684a](https://github.com/raspberrypi/linux/blob/60ea684a8ace97bb0db1a16e20753bdd6ab371ff/arch/arm64/configs/bcm2711_defconfig),
`CONFIG_NFSD=m`; no HAOS kernel fragment disables it, so RPi availability is incidental to upstream defconfig contents
and can change with kernel bumps). Missing on generic-aarch64 and generic-x86-64/ova (upstream arm64 `defconfig` and
[`x86_64_defconfig` @
v6.18.59](https://git.kernel.org/pub/scm/linux/kernel/git/stable/linux.git/plain/arch/x86/configs/x86_64_defconfig?h=v6.18.59):
`CONFIG_NFS_FS=y`, no `CONFIG_NFSD`) and on odroid-c2/c4/n2
(`buildroot-external/board/hardkernel/kernel-amlogic.config`) and khadas-vim3
(`buildroot-external/board/khadas/kernel-vim.config`) – full custom kernel configs without `CONFIG_NFSD`. Upstream
proposal to make it uniform via the shared `haos.config` fragment: [home-assistant discussion
#5334](https://github.com/orgs/home-assistant/discussions/5334). Raspberry Pi/Yellow support is assumed from this
analysis – not verified on a device; the user-facing docs state plain support.

## Export-cache and fsid semantics

Runtime semantics of the generated `/etc/exports` content (schema-side constraints are repository-wide: root
`KNOWLEDGE.md` §"Supervisor: option schema quirks"):

- The kernel keeps a single export cache entry per (path, client); duplicate lines resolve by *first line wins* – later
  duplicates are logged ("duplicated export entries", incompatible ones flagged `[IGNORED]`) and ignored by `exportfs`
  and mountd (`support/export/export.c` `export_read`/`warn_duplicated_exports`). Hence duplicate (path, network) share
  entries are rejected: one option set applies per pair (the same path with different networks is legitimate).
- The per-share `fsid=` is assigned by config order (a counter): editing the share list renumbers the followers – NFSv4
  filehandles embed the fsid, so a renumber makes clients' old handles stale, including their recovery records after a
  share edit + app restart. An existing wart that only matters across share-list edits.
- Share inputs are constrained to whitespace- and backslash-free values (schema regexes, re-checked at runtime as
  defense in depth): `/etc/exports` is whitespace-separated (a newline in a value would inject an extra export line,
  parsed as a root export), and backslash paths would misjudge the mount-state detection (mountinfo escapes them as
  `\134`, `awk -v` processes escape sequences – §"Automatic mirror refresh (nfsd-watch)"). Paths: absolute, no empty or
  dot components (a `..` component would resolve the mirror path outside the pseudo root – `/share/..` is `/` – and the
  bind would shadow the pseudo root itself); `network`: the `exports(5)` machine-name charset; `options`:
  comma-separated export-option tokens, no parentheses (they delimit the option list:
  `<mirror> <network>(fsid=N,<options>)`).

## mountd and the pseudo file system root

- The kernel's nfsd resolves NFSv4 paths via export-cache upcalls serviced by `rpc.mountd` – without a running mountd,
  client mounts hang forever (NULL RPC is answered fine, which makes this hard to diagnose). v4 clients never use the
  MOUNT protocol, so the app runs `rpc.mountd -F -N 2 -N 3` (foreground, legacy listeners disabled – binds no ports,
  only services upcalls).
- The pseudo root must be exportable, and mountd's auto-created one (from exports rooted at `/`) cannot live on the
  container's overlayfs root – hence the app builds its own on `/data` (the persistent host-ext4 volume): bind mirrors
  of `/share` and `/media` at `/data/pseudo_root/{share,media}`, shares exported from the mirrored paths with their own
  client networks, the pseudo root itself read-only walkable for the union of all networks. Per-share options are
  enforced at the export boundary; client paths stay unchanged.
- Removed shares leave no mirror behind: every apply reconciles the pseudo-root tree against the current shares
  (stateless – the filesystem is the record, so leftovers from before an app update are healed too). Current mirror
  paths stay; ancestors of current mirrors stay as plain directories (a nested live mirror's mountpoint lives inside
  them) with their own stale bind dropped; everything else is unmounted if mounted and rmdir'd (failure: warning + retry
  on the next apply). A live mirror nested inside a removed/rebound mirror comes down with it (EBUSY otherwise; an
  unmounted fallback directory inside the clone would be discarded with it) and is re-bound afterwards.
- Distinct numeric `fsid=` per export is essential: mountd's synthesized intermediate pseudo entries carry the
  filesystem's UUID, and filehandles keyed by that UUID are ambiguous once multiple exports share one filesystem (binds
  of the same fs) – they resolve back to the wrong export (mounts land on the read-only pseudo root → `EROFS` on write).
- The pseudo root needs no `crossmnt` (an NFSv3-era flag for seeing mounts beneath an export point): NFSv4 clients
  switch the export at mountpoint crossings regardless (`nfsd_cross_mnt` consults the export cache for any v4 client;
  the V4ROOT pseudo entries mountd synthesizes carry only `READONLY|NOSUBTREECHECK|FSID|V4ROOT|INSECURE_PORT` – no
  `crossmnt`, `support/export/v4root.c`).

## Grace period

Every restart cycle of the kernel server (`rpc.nfsd 0` + start) starts a grace period (default 90 s) during which
clients' write opens get `NFS4ERR_GRACE` and retry – writes appear to stall; a client-side write attempt in the window
fails with `EINTR` (busybox ash: `can't create …: Interrupted system call`). With the shipped `nfsdcld` tracker the
grace is only paid when client records exist: fresh boots skip it via the kernel's fast path (needs
`track_reclaim_completes`, set by the cld-v2 tracker init – `nfs4_state_start_net`'s skip path), and the grace ends
early once all recorded clients have reclaimed. The app's `--grace-time` default matches the lease time. Writes to
`/proc/fs/nfsd/v4_end_grace` end the grace regardless of any tracker (v6.18: the guard is an initialized client tracker,
not the server's run state – `EBUSY` when no tracker is initialized, e.g. the degraded mode, or after the grace already
ended) – but that would deny late reclaimers their window, so it is not a useful lever for a server that wants clients
to recover.

## NFSv4 client state recovery (nfsdcld + per-netns rpc_pipefs)

NFSv4 is stateful: after a server restart, still-connected clients must reclaim their state (opens, locks, delegations)
during the grace period, for which the server needs a persistent store of client identities. The kernel provides three
mechanisms (`fs/nfsd/nfs4recover.c`): cld upcalls to a `nfsdcld` daemon, a UMH helper (`/sbin/nfsdcltrack`), and a
legacy recovery-directory store. The app ships the cld tracker (`nfsdcld` ships with the `nfs-utils` package the image
already installs; the daemon needs no capability grants – it prunes its own capability set at startup).

- The upcall pipe lives in the per-netns rpc_pipefs: the kernel creates `<rpc_pipefs>/nfsd/cld` inside the rpc_pipefs
  superblock registered for the server's network namespace (`rpc_get_sb_net(net)`), with the `nfsd/` subdirectory
  pre-created at mount. The container must mount one itself (`mount -t rpc_pipefs sunrpc <dir>`; `sunrpc` is built-in
  wherever the NFS client is, `CONFIG_NFS_FS=y` – every HAOS board); this mount (cont-init) is what makes the tracker
  work in a container.
- Ordering: `nfsd4_cld_tracking_init` waits only ~1 s (10 × 100 ms, `cld_running` = pipe has readers/writers) for the
  daemon to hold the pipe open. The s6-rc dependency (`nfsd` oneshot depends on the `cld` longrun) keeps the daemon
  ahead of `rpc.nfsd`; the daemon is race-tolerant anyway (inotify watch on the pipefs dir – it opens the pipe as soon
  as it appears).
- Fallback is silent degradation: a missing daemon/pipefs times the init out (`-ETIMEDOUT`) and the dispatcher falls
  back to the legacy trackers, which refuse non-init network namespaces (`net != init_net → -EINVAL`) – the "Unable to
  initialize client recovery tracking! (-2)" host-log line. The authoritative tracker messages ("NFSD: Using nfsdcld
  client tracking operations.", "no clients to reclaim, skipping NFSv4 grace period") go to the kernel log – the host
  journal/dmesg, NOT `ha apps logs`.
- Storage: `-s <dir>/main.sqlite` (per-epoch `rec-<epoch-hex>` tables plus a `grace` current/recovery-epoch table;
  unclaimed records survive only while their epoch is current or the recovery epoch), `-p` selects the pipefs root;
  nfsdcld 2.6.x answers GetVersion with upcall protocol version 2.
- Across a server recreation (connected client, held exclusive flock): the reloaded record makes the kernel run a grace
  period instead of skipping it, the client reclaims, the flock survives, the grace ends early once the reclaiming
  client is back; the store lives on `/data`, untouched by watcher cycles or app restarts.
- Residual unknown, NFSv4.0 early grace: the "all clients done reclaiming" printk only fires via RECLAIM_COMPLETE (the
  Linux client sends it only for v4.1, `fs/nfs/nfs40proc.c` `nfs40_reboot_recovery_ops`), and the laundromat cannot fire
  before the configured grace on its own – yet the observed grace end always followed the reclaim promptly; most
  plausible: reclaim events plus immediate laundromat kicks ending the grace once nobody is still reclaiming
  (`clients_still_reclaiming`). Only re-verify if this ever looks wrong.
- App wiring: cont-init mounts rpc_pipefs non-fatally (failure = degraded mode: no cross-restart client recovery, short
  grace) and creates `/data/nfsdcld`; the `nfsd` oneshot depends on the `cld` longrun. AppArmor grants: §"AppArmor
  profile – app-specific grants".
- Mode 3 (legacy dir), should it ever matter: default dir hardcoded `/var/lib/nfs/v4recovery` (`user_recovery_dirname`),
  relocatable via `/proc/fs/nfsd/nfsv4recoverydir` before server start; inert for this containerized server (source:
  `fs/nfsd/nfs4recover.c`).

## nfsd control files reject `writev(2)`

`/proc/fs/nfsd/*` are procfs transaction files (`fs/nfsd/nfsctl.c`: old-style single-buffer `.write`, no `.write_iter`)
– the base image's bash `echo`/`printf` (single `writev(2)`; mechanism and workaround: root `KNOWLEDGE.md` §"HA base
image: shell gotchas", skill `ha-app-base-image`) fail with a misleading `write error: Invalid argument`, about the
syscall shape, not the content. Single-`write(2)` callers succeed: busybox `echo`, `cat`, and `rpc.nfsd`'s own writes
(why rpc.nfsd can configure the version set fine).

## `rpc.nfsd` is not a daemon

`rpc.nfsd` only configures the NFS server inside the kernel (version set, sockets, lease/grace time, kernel threads) and
then exits – upstream runs it as a `Type=oneshot` service; hence the app's s6-rc oneshot (`up`/`down` scripts in
`/etc/s6-overlay/scripts/`): a longrun would restart-loop forever, and readiness polling (`s6-notifyoncheck`) cannot
work for a process that is gone. Consequences for the version set:

- `rpc.nfsd` writes its default version set (NFSv3 + NFSv4) to the kernel unless told otherwise – `--no-nfs-version 3`
  keeps this app NFSv4-only; the outcome is logged and verified in `rootfs/etc/s6-overlay/scripts/nfsd-start`.
- `-N`/`-V` only accept 3 and 4: `--no-nfs-version 2` exits with `2: Unsupported version` (NFSv2 server support is not
  compiled into current kernels, `CONFIG_NFSD_V2` defaults to off).

The generated command line (`nfsd-apply` writes `/etc/nfsd.args`, `nfsd-start` executes it) is
`rpc.nfsd --no-nfs-version 3 --no-udp --host <app-ip> --lease-time <s> --grace-time <s> <threads>`: `--host` binds the
kernel server's sockets to the app's current IP – the address the Docker HEALTHCHECK probes (the recorded one,
§"Automatic mirror refresh (nfsd-watch)"), so a passing probe means the server is reachable where clients reach it;
`--no-udp` drops the UDP listeners a v4-only server has no use for (NFSv4 is TCP-only by design); the lease/grace
options: §"Grace period".

## The NFS version set is fixed while the server runs

Once a server instance exists in the kernel (i.e. `rpc.nfsd` started it), writes to `/proc/fs/nfsd/versions` fail with
`EBUSY`, and further `rpc.nfsd` invocations only adjust the thread count (version/socket configuration is skipped) –
stop the threads with `rpc.nfsd 0` first to reconfigure. Within a running container the version set lives in the
kernel's network namespace: it survives s6 service restarts and is only reset to the kernel defaults (everything
compiled-in: `+3 +4 +4.1 +4.2`) when the container – and with it the netns – is recreated.

## Automatic mirror refresh (nfsd-watch)

The app applies its share configuration once at boot: every share path under `/share`/`/media` gets a bind-mount mirror
under `/data/pseudo_root` (§"mountd and the pseudo file system root") and an `/etc/exports` line with a distinct numeric
fsid. Mirrors are private bind clones – outside the host's mount propagation chain – while HAOS bind-mounts `/share` and
`/media` into app containers with rslave propagation (supervisor `docker/app.py`, ref 2026-10): new host mounts
propagate into the container, but the mirrors never learn about it. An unplug leaves the mirror serving a detached
superblock clone (stale data; a replug would create two live superblocks for one block device – a data-integrity
hazard), and a replug at the same path would keep NFS serving the pre-unplug state. `nfsd-watch` (the `hd-idle-watch`
pattern: shared apply helper + poll loop + narrow restart) closes this; the change-cycle order, the nfsd-apply modes and
the mirror rebind ordering are procedures – skill `nfs-server-runtime`.

- Options are immutable while the app runs (the supervisor validates at save time and hands new options to the app only
  at its next start; root `KNOWLEDGE.md` §"Supervisor: option schema quirks"), so `/etc/exports` content never changes
  mid-run – only the mounts under the configured share paths do.
- Detection is a stateless invariant check over a single `/proc/self/mountinfo` snapshot: a share is clean iff the
  mirror serves the source path's current directory object (equal `dev:ino`, preserved across bind mounts) and the
  source's covering mount is the one recorded in the baseline state file (`/var/lib/nfs/mirrors.state`). The mount ID is
  essential: after a replug at the same path device and inode numbers are identical (same filesystem re-mounted), but
  every new mount instance gets a new mount ID – `stat`/`/proc/mounts` alone cannot see that re-mount. The kernel
  recycles mount and peer-group IDs from a free pool after unmount (device-verified 2026-12-08), so an unplug/replug
  completing within a single poll interval can alias the ID the baseline recorded and read as clean over a stale mirror
  – unreachable in practice for spinning drives, whose minutes-long re-enumeration guarantees an observed absent tick,
  but real for instantly-remounting devices (tracked in `TODO.md`). The covering mount is the TOPMOST of the stack at
  the share path, read from mountinfo's parent chain (the stack leaf: the covering mount no other covering mount
  descends from) – picking by ID alone breaks once mounts propagate in from other namespaces, because they keep foreign
  IDs that need not exceed the container's own (device-verified 2026-12-07: an automounted drive's ext4 mount arrived
  with IDs below the container's boot-time mounts, and the ID pick regressed to the autofs trigger beneath it).
  Mountinfo's file order is deliberately not relied on. Poll 30 s (`NFSD_WATCH_INTERVAL`, integer seconds, floored at 5;
  the logic is interval-agnostic), no udev wiring.
- HAOS mounts external drives through **systemd autofs** (source-verified 2026-12 against supervisor main@3bf9627c): the
  supervisor arms a transient `.automount`/`.mount` pair for every local-disk or network mount at its usage's mountpoint
  – under `/mnt/data/supervisor/media/<name>` for media usage and, for the Storage feature's "Share" usage (Settings >
  System > Storage), equally under `/mnt/data/supervisor/share/<name>`; `DiskMount` reuses the base machinery regardless
  of usage, and both parent trees are container-facing and rslave-propagated, so the trigger sits inside the propagated
  namespace whichever of the two locations the share's drive is mounted at. One autofs mount per drive with the real
  filesystem stacked on top once triggered. With the drive absent the trigger directory remains: `stat` reports a plain
  directory, but bind-mounting from it fails with `ENODEV` – nfsd-apply treats an autofs-covered source as semantically
  absent (device-verified 2026-12-07). The mount units resolve their device through
  `/mnt/data/supervisor/.mounts_devices/<name>` symlinks into `/dev/disk/by-uuid/…`, so a drive re-enumerating under a
  different kernel name still remounts the same filesystem (device-verified 2026-12-08: `sde` came back as `sdc`). The
  armed trigger survives the unplug and even failed mount attempts (device-verified 2026-12-08: the `.automount` stayed
  active from boot across unplug/doomed-attempt/replug cycles; only the `.mount` unit went `failed`, which the next
  trigger's retry clears – and the supervisor pins `StartLimitIntervalUSec=0` on the mount unit, so repeated failed
  starts cannot make systemd detach the trigger outright). The only scheduled trigger is the supervisor's mounts
  reconcile (every 15 min, `RUN_RELOAD_MOUNTS`): `repair_trigger` re-arms a dead trigger (full teardown + fresh pair –
  also how the transient units return after a host restart), and its probe is a `statvfs` – the stat-family syscall that
  walks with `LOOKUP_AUTOMOUNT` and activates a dormant trigger (plain `stat` does not: the kernel forces
  `AT_NO_AUTOMOUNT`; device-verified 2026-12-07) – so a replug remounts within ≤15 min even with zero external access
  (source-verified 2026-12 against supervisor main@3bf9627c). HA Core's media source adds nothing scheduled: it reads
  `/media` strictly on demand (media browsing, media search, play-media resolution; device-verified 2026-12-08: exactly
  two HA-originated automount requests in 52 hours of host journal, both during user interaction). The watcher therefore
  provides the fast trigger itself: every fifth poll tick (≈2.5 min at the 30 s default), `nfsd-apply --wake` probes
  every share path whose covering mount is still the autofs trigger with a plain `ls` – the access systemd's automount
  reacts to, where `stat` does not. The probe is synchronous (it returns once the mount completed or failed; a failed
  probe means the drive is still absent and stays silent under `--quiet`), and a successful wake is detected by the same
  tick's check, so a replug recovers within the wake cadence plus one cycle. If a trigger ever dies, the path degrades
  to a plain directory, the wake's gate stops seeing autofs coverage and skips the path until the reconcile's re-arm
  propagates in – recovery is then bounded by the reconcile interval plus the cadence. PATH arguments switch `--wake` to
  an unconditional force-probe – a diagnostic/test seam the watcher never uses.
- Mount propagation into the app container is **live in both directions** (supervisor maps `/media` with `rslave`
  propagation – supervisor `docker/app.py`, re-verified 2026-12 against current source): unmounts propagate live, and so
  do mounts created by systemd's automount machinery. The container's copy of a drive's autofs trigger mount is the
  entry point: it survives the unmount as a slave of the host trigger's peer group, the remount lands under that copy
  within seconds of the host-side mount, and systemd's shared remount of the new filesystem re-marks the received copy
  to the new mount's own peer group.
- Rebind ordering rationale: umounts deepest-first (a parent mirror with a child still mounted inside fails with `EBUSY`
  – the same rule `nfsd-stop` applies), binds shallowest-first (a child bind made before its parent's fresh bind ends up
  shadowed beneath it); mirrors are deduplicated per path (a path may back several shares across networks).
- Failure semantics: a failed check keeps the current configuration (options can't change mid-run – the guard is
  insurance); a failed apply or restart logs a warning and retries next tick – the baseline state file only advances on
  a successful apply, so detection is idempotent; the restart-pending marker is set before the teardown, so a failed
  apply also retries the server start even if detection has gone clean in between – the kernel server never stays down
  across ticks.
- App IP record: `nfsd-apply` re-detects the app IP per apply (the `--host` bind address of `/etc/nfsd.args`) and
  records it to `/var/lib/nfs/app.ip`; the Docker HEALTHCHECK reads that record instead of re-running its own detection
  pipeline per probe – and probes the address the server actually bound, which only diverges from the live pipeline in
  exotic interface-ordering corner cases (where the recorded value is the correct one to probe).
- **Device-verified 2026-12-07 and 2026-12-08** (`salimlossless` USB drive, HAOS device): the nfsd-watch cycle works end
  to end on real hardware in both directions. Unplug: detection within one poll tick, rebind + kernel-server restart in
  ~2 s, the export goes empty, the server stays up, other shares unaffected. Replug: the automount remount propagates
  into the running container within seconds of the host-side mount and the next poll tick cycles (~2 s), so a replugged
  share serves again within about half a minute of the mount. The 2026-12-08 session covered six remount events across
  every controllable variable – container born with the drive present and absent, mount unit fresh and previously
  failed, two drives/peer groups – plus HA Core's independent rslave copy; all propagated. The one propagation failure
  on record is 2026-12-07: a container rebuilt and started with the drive absent never saw the later automount mount
  across 10+ minutes of ticks; both of its distinguishing conditions were reproduced in isolation on 2026-12-08 and
  propagated fine, so the failure's trigger is unidentified and treated as a one-off. Practical rule: if a replugged
  drive has not reappeared under NFS within about three minutes (the wake cadence's worst case), restart the app – the
  start-time subtree copy always includes the current mounts.

## AppArmor profile – app-specific grants

(Mediation mechanics – capability mediation, errno forensics, mount-rule grammar, network opt-in, supervisor profile
mechanics, the version-bump requirement – are repository-wide: root `KNOWLEDGE.md` §"AppArmor: mediation and profile
mechanics"; authoring procedure: skill `ha-app-apparmor`. Device-verified on HAOS 18.3 / OS Agent 1.14 / AppArmor
3.1.7.)

- The mounts are the profile's core – the four mount/umount rules in `apparmor.txt` for nfsd, rpc_pipefs, the per-share
  bind mirrors and their umounts. The `options=(bind)` conditioning is the grammar's new-mounts-only rule applied
  (fstype matching does not apply to binds); busybox `mount` passes the device string (`nfsd`, `sunrpc`) as the mount
  source, so pseudo-filesystem mounts are scoped by fstype, not source path.
- The top profile grants `sys_admin` (nfsd mount, bind mirrors); no `sys_module`, no modprobe exec rule, no
  `/lib/modules` access, no `kernel_modules: true` – mounting the nfsd fs triggers the kernel's module autoload in
  kernel context, outside the label.
- `deny network,` sub-profiles: rpc.nfsd (configures the kernel via procfs, creates no sockets) and nfsdcld (talks only
  to the kernel over the rpc_pipefs pipe). Top-profile network allowlist: `inet/inet6 stream/dgram` (bashio
  supervisor-API HTTP, DNS, the HEALTHCHECK `/dev/tcp` probe) and `netlink raw` (busybox `ip`'s rtnetlink address
  detection – easy to miss); the mountd sub-profile keeps inet/inet6 (it is an actual RPC server), exportfs too
  (RPC-based cache flushes).
- The nfsdcld sub-profile carries `capability setpcap,` – the daemon prunes its whole bounding set at startup
  (`prctl(PR_CAPBSET_DROP)` plus a final capset zeroing all sets; the generic self-capability subtlety is in root
  `KNOWLEDGE.md` §"AppArmor: mediation and profile mechanics"). Without the rule it exits in a restart loop ("Unable to
  prune capability 0 from bounding set: Operation not permitted"); the lab cannot catch this (skill
  `ha-app-lab-testing`). The grant only enables the self-pruning – the daemon ends up with zero capabilities anyway.
- The nfsd sub-profile's `capability net_bind_service,` is inert by construction – its `deny network,` means no socket
  can exist to bind (capability mediation is independent of the network class). It is kept deliberately: relaxing the
  network deny later must force a fresh decision on privileged-port binding rather than silently inheriting the grant
  (mountd's grant accompanies its network allowlist – its comment in `apparmor.txt`).
- Denial signatures seen with busybox `mount`: `mounting SRC on DST failed: Permission denied` (EACCES, mount-rule
  denial) vs `permission denied (are you root?)` (EPERM, capability denial).
