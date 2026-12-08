# TODOs

Open work items only (resolved items live in git history). Underlying technical facts and root causes live in
`KNOWLEDGE.md`.

## Tasks

- Upstream: `CONFIG_NFSD=m` in all HAOS board kernels *(awaiting upstream decision)*

  Filed 2026-10-29 as [`home-assistant discussion #5334`](https://github.com/orgs/home-assistant/discussions/5334) (HAOS
  routes feature requests to org discussions – blank issues are disabled in the `home-assistant/operating-system` issue
  tracker). The full fact set, per-board matrix, cost/containment arguments, and the proposed change live in the
  discussion; this item only tracks state and next steps:

  - Prepared: branch `agent-nfsd-all-boards` in the local `home-assistant/operating-system` clone – moves the seven
    `CONFIG_NFSD*` lines from `kernel-arm64-rockchip.config` into the shared `haos.config` fragment of
    `buildroot-external/kernel/v6.18.y/` – plus untracked drafts `agent-draft-proposal.md` / `agent-draft-pr.md` in that
    clone's root.
  - Submit it (fork → push branch → PR against `dev`, referencing the discussion) once maintainers signal approval
    there, or if there is no reaction within 30 days (by 2026-11-28). Per the upstream AI policy (`AI_POLICY.md`), a
    human must review and own everything posted – no autonomous submission.
  - Board support facts: nfs-server `KNOWLEDGE.md` §"Host kernel nfsd availability per HAOS board".

- Upstream: host-side nfsd mount + supervisor bind-mount *(exploratory)*

  Goal: eliminate `SYS_ADMIN` entirely (the app-side module loading is already gone – the kernel's mount-time autoload
  loads nfsd itself) – the only remaining security-rating lever (→ 6; why every other lever is out: `KNOWLEDGE.md`
  §"Security hardening – posture"). Requires supervisor support for binding the host's `/proc/fs/nfsd` into apps on
  demand plus a HAOS `.automount` unit, and the app switching to `host_network: true` (the nfsd filesystem is
  instantiated per network namespace – a plain host-side mount does not help bridge-network apps; netns analysis:
  `KNOWLEDGE.md` §"Security hardening – posture"). Only pursue if the `CONFIG_NFSD` item above is welcomed upstream:
  file the mount-unit PR on operating-system and a supervisor discussion/PR with the netns analysis; implement the
  app-side switch only if welcomed.

- Upstream: event-driven mounts reconcile in the supervisor *(exploratory)*

  Goal: seconds-level replug recovery platform-wide. Today the supervisor's mounts reconcile is timer-driven only
  (`RUN_RELOAD_MOUNTS = 900` in `supervisor/misc/tasks.py`), and its per-mount probe – a `statvfs`, the stat-family
  syscall that walks with `LOOKUP_AUTOMOUNT` – is the only scheduled thing that remounts a replugged drive with zero
  external access (≤15 min worst case; source-verified 2026-12 against supervisor main@3bf9627c; trigger landscape:
  `KNOWLEDGE.md` §"Automatic mirror refresh (nfsd-watch)"). The supervisor's D-Bus layer already receives device events
  live (the udisks2 manager registers for device add/remove signals), so the ask is small: fire the affected mounts'
  `repair_trigger`/probe on those signals and keep the 15-minute timer as backstop. That would make the app's `--wake`
  cadence a pure accelerator everywhere (it could then relax or stay as defense-in-depth). An app-side netlink listener
  was considered and rejected first: block-device uevents reach only the host network namespace, so it needs
  `host_network: true` (forcing a rework of the app-IP detection and port-publishing model) plus a custom netlink binary
  the Alpine image lacks – upstream is the right venue.

- Upstream: render app configuration labels as Markdown blocks instead of plain text (frontend)

  Submitted [`home-assistant/frontend#54839`](https://github.com/home-assistant/frontend/pull/54839), rejected. Seems we
  have to wait for [OpenHomeFoundation/roadmap#57](https://github.com/OpenHomeFoundation/roadmap/issues/57) to get
  implemented.

- Mountd's live network surface (device strace): the run script and `KNOWLEDGE.md` §"mountd and the pseudo file system
  root" say `rpc.mountd -F -N 2 -N 3` binds no ports and only services export-cache upcalls – whether it touches any
  TCP/UDP socket at all is unverified; the answer decides whether mountd's `net_bind_service` + network grants are live
  surface (scoping/dropping candidates). The `apparmor.txt` comment no longer contradicts this (it defers to the run
  script and points here).

- Detection robustness: the kernel recycles mount and peer-group IDs – a fast unplug/replug within one poll tick can
  alias the baseline

  Device-verified 2026-12-08: across unplug cycles the replugged ext4 got mount ID 823 twice and peer group 603 twice
  (the kernel hands out IDs from a free pool). If a drive unmounts and remounts between two watcher ticks, the new
  covering mount can carry the same ID the baseline recorded, with identical dev:ino (same filesystem), and the stale
  mirror still serves the old detached superblock with the same dev:ino – `--check` then reads clean and the watcher
  never cycles, leaving the stale-mirror hazard in place. Unreachable for spinning drives (re-enumeration takes minutes,
  so an observed absent tick always breaks the ID continuity – salimlossless took ~2.5 min), reachable for
  instantly-remounting devices (USB SSDs). Device-verified stale-orphan signature: a surviving mirror clone loses its
  `master:` marking and shows the `shutdown` mount option once its master died – either is a cheap extra dirty signal
  for `--check`. Session facts: `KNOWLEDGE.md` §"Automatic mirror refresh (nfsd-watch)".
