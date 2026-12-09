<!-- https://contributors.home-assistant.io/apps/guides/presentation/#changelog -->

# Changelog

## 0.2.5

- Internals: no behavior change – the `Dockerfile` pins the base image to the `3.24` branch tag plus its digest: the
  mutable branch tag tracks the branch's newest point release, the digest fixes the image content, so rebuilds are
  reproducible and future base-image updates arrive as deliberate app releases. No configuration change.

## 0.2.4

- Internals: no behavior change – dash punctuation in log messages is normalized to the repository's spaced en dash (the
  power-condition range in the missing-field error now reads `0–15`). No configuration change.

## 0.2.3

- Internals: no behavior change – the `Dockerfile` is reformatted to the repository's uniform `dockerfmt` style
  (continuation-line indentation; the built image is unchanged). No configuration change.

## 0.2.2

- Internals: no behavior change – `config.yaml` is reformatted to the repository's uniform `ryl format` style (quote
  normalization; the parsed configuration is unchanged). No configuration change.

## 0.2.1

- Internals: the hd-idle daemon's AppArmor sub-profile no longer carries the unscoped `signal (send)` grant. The daemon
  sends no signals to other processes (s6-supervise signals it directly on stop, and the drive-PM watcher restarts it
  via s6's control fifo, not kill(2)); same-process signal delivery (the Go runtime's own preemption) stays covered by
  the profile's `<abstractions/base>` include. The grant was docs-template headroom only. No configuration change; no
  behavior change for the daemon's supervised lifecycle.

## 0.2.0

- Breaking: per-drive spin-down settings are now required and the global defaults are gone. Every drive entry must set
  its own idle time, command type and power condition (the options UI marks all three as required); the Default idle
  time, Default command type and Default power condition options are removed. Existing installations must re-save the
  drive list with these values set: until then the app refuses to start (the supervisor names the missing options), and
  with automatic updates enabled the update itself is held back until the configuration matches the new schema – open
  the app's settings on the still-running old version, set the values per drive, save, and the next update proceeds.
- Change: the boot log no longer prints a `Drive <configured path> -> <kernel name>` line for every configured drive –
  the startup inventory already pairs each disk with its by-id path, and the logged command line names the managed
  drives. A mapping line is still logged when the configured path is a different by-id link or /dev node than the one
  the inventory shows for the resolved disk, so its resolution stays visible. No configuration change.
- Change: the global Disable drive power management option is removed, and the per-drive setting is now the **Keep drive
  power management** toggle: switched on, the app leaves that drive's own power management alone; by default (switch off
  or untouched) the app disables it, as before. If you had the global setting switched off, or had set the old per-drive
  **Disable drive power management** field to `no` on individual drives, switch **Keep drive power management** on for
  every drive that must keep its own power management. The old per-drive setting's stored values do not carry over (the
  old option key is dropped as unknown) – every drive starts with the default until the drive list is re-saved, which
  the required per-drive settings force anyway.
- Internals: the generated command line no longer sets global command-type/-power-condition defaults (every drive entry
  carries its own), so the hd-idle -t single-shot path now uses hd-idle's built-in defaults (scsi, power condition 0 –
  the same values the app used to set). System-disk exclusion rows in the internal drives file use `-` as their
  command-type placeholder (no spin-down command is ever issued for them).
- Internals: comment hygiene, no behavior change – the `config.yaml` image comment matches the repository's one-line
  pointer style (CI image-name contract: README §"CI"), and the helper-script comments (`hd-idle-pmfix` header and
  `smart()`, `hd-idle-healthcheck`, `hd-idle-genargs`) point at their canonical `KNOWLEDGE.md` sections instead of
  restating them; the fatal-path rationale now lives once, in the `Dockerfile` HEALTHCHECK comment. A §-citation split
  across lines in `hd-idle-genargs` is re-wrapped so the section name stays greppable.

## 0.1.15

- The startup drive inventory now also shows the label of each drive's first labeled partition (filesystem label
  preferred, GPT partition label as fallback; an unpartitioned disk shows its whole-disk filesystem label) – usually the
  name the drive carries in file managers, so drives are easier to identify. No configuration change.

## 0.1.14

- Internals: the `/usr/bin` helper scripts (`hd-idle-genargs`, `hd-idle-pmfix`) now sit under the repository's full
  shell gate (shfmt, shellharden, shellcheck) and were reformatted and quoting-hardened accordingly – no functional
  changes.

## 0.1.13

- Internals: the drive-PM treatment no longer truncates the captured smartctl failure detail mid-message. The 60-char
  cap had cut the SCSI NOT READY (04/01) sense message to "scsi error device will be ready", dropping the trailing
  "soon" that marks it as the transient drive-spin-up window; the cap is now 80 chars, which still keeps the log line
  short but fits the longest smartctl error messages. No configuration change.

- Internals: the drive-PM treatment now retries the transient spin-up race. A drive that is asleep when the treatment
  runs is woken by its first command, and the bridge may answer it with SCSI NOT READY ("device will be ready soon")
  instead of holding the command through the spin-up – a spurious `rc=2` failure that self-heals once the spin-up
  finishes (also observed on the sequential code path, so it is unrelated to the parallel treatment). Failed calls whose
  output matches the NOT READY message family are re-issued up to 4 times with 10 s backoff and a late success is logged
  as "ok (attempt N)"; timed-out and persistent failures (e.g. the APM-filtered bridges) are never retried. No
  configuration change.

## 0.1.12

- Internals: hd-idle-pmfix no longer treats a drives-file line without a pm-flag column as a treatment target. The
  fallback was unreachable dead code: the drives file is regenerated at every app start by the same image's
  hd-idle-genargs (four-column format since 0.1.6), and the watcher's baseline replay replaces any drifted file before
  the next treatment run. No behavior change.

## 0.1.11

- Internals: the drive-PM treatment now runs concurrently across drives instead of sequentially, so app starts (and
  watcher reconfigurations) no longer scale with the drive count: standby drives are woken in parallel and the
  treatment's wall time is bounded by the two per-call smartctl timeouts (~2 minutes worst case) instead of the
  per-drive spin-up times summing up. No configuration change.

## 0.1.10

- Maintainability: no behavior change (the comment-stripped scripts are unchanged; AppArmor confinement unchanged – the
  only rule edit is two blanket-covered `/proc` documentation rules) – code comments slimmed to purpose + references,
  `KNOWLEDGE.md` tightened to durable facts and `TODO.md` pruned to open items. The narratives and procedures now live
  in the repository's `KNOWLEDGE.md` and agent skills, their single canonical homes.

## 0.1.9

- Internals: the drive re-resolution watcher's per-tick detection now replays a recorded resolution baseline
  (`hd-idle-genargs --check` – the pattern the nfs-server app's watcher uses) instead of regenerating the full
  configuration every 30 s: unchanged ticks no longer read the options, run jq, or write candidate files, and a stale
  baseline resyncs without restarting the daemon.
- Internals: the watcher's poll interval is overridable via `HD_IDLE_WATCH_INTERVAL` (default 30 s, floored at 5 s),
  mirroring the nfs-server app.
- Internals: the AppArmor profile's documented file surface now includes the watcher's previous-drives copy
  (`/etc/hd-idle.drives.prev`, written for the `--since` diff) and the resolution baseline (`/etc/hd-idle.resolution`).
  File rules document the surface – the profile's `file,` blanket already allowed all file access (repository-root
  KNOWLEDGE.md §AppArmor), so nothing changes on devices. (Corrects the 8cc76ff claim that the missing rule broke the
  copy on enforcing devices – a bare `file,` grants every file permission, apparmor.d(5).)
- Fixed: drives configured with an idle time of `0` (never spin down) now also get their own power management disabled
  by the **Disable drive power management** treatment. Previously the treatment silently skipped idle-`0` drives, so
  their firmware timer could still put them to sleep despite the explicit "never spin down" configuration (a drive
  configured to never spin down should never be spun down by anything the app can control).

## 0.1.8

- Internals: the app's scripts were reformatted and quoting-hardened by the repository's new shell tooling (shfmt,
  shellharden, shellcheck) – no functional changes.

## 0.1.7

- Internals: bumped the pinned hd-idle package to Alpine's current build (1.22-r8 – a Go 1.26.5 toolchain rebuild of the
  same upstream 1.22 release; no functional or CLI changes, so the app's generated arguments are unaffected).

## 0.1.6

- New: the **Disable drive power management** setting can now be overridden per drive. Each entry in the drive list
  gained its own **Disable drive power management** field (`yes` = disable this drive's own power management, `no` =
  keep it, empty = follow the global setting, which stays the default). Useful for mixed setups: only some bridges need
  the treatment (drives whose bridge filters the APM feature page log a failure for every treated drive), or one drive
  must keep its own power management. As with switching the global setting off, a per-drive `no` does not actively
  re-enable the drive's power management – the previously applied volatile settings persist until the drive is
  power-cycled.
- Internals: the generated drives file (`/etc/hd-idle.drives`) gained a fourth column – the effective per-drive
  treatment flag (1 = treat, 0 = leave the drive's own power management alone). hd-idle-pmfix now decides per drive from
  this column and runs unconditionally at boot and on drive changes (the former global on/off gate could not express
  per-drive overrides); its log explains every skipped drive.

## 0.1.5

- Change: the **Configuration mode** option is removed. The app now manages exactly the listed drives, and every listed
  drive follows the global defaults (default idle time, default command type, default power condition) wherever its own
  fields are left empty – the convenience of the former opt-out mode is now simply how the app works. Unlisted drives
  are never spun down: Home Assistant OS grants device access per listed drive only, so spinning down unlisted drives
  was never realizable – previously the daemon attempted it once per idle cycle and logged 'operation not permitted'
  each time. The former opt-in rejection of entries without an idle time is gone (the default idle time fills them). A
  stored `mode` key from an older version is simply ignored (the supervisor logs a harmless one-line warning about the
  stale key; re-saving the options clears it). Migration device-verified 2026-10-16.

## 0.1.4

- Fix: the hd-idle and hd-idle-watch services now start only after the boot-time configuration phase completed (s6-rc
  dependency on the built-in base bundle, like the nfs-server app's services). Previously the daemon could start before
  the generated configuration existed, crash on startup (`./run: line 9: /etc/hd-idle.args: No such file or directory`)
  and only start once s6 restarted it – a raw error line in the app log on every boot, and a slightly late daemon.
- Log quality: the boot log now states the configuration mode prominently; the "no drives configured" message is phrased
  per mode – in `opt-out` mode it explains that unlisted drives follow the global defaults but cannot actually be
  reached (Home Assistant OS grants device access per listed drive only), instead of the misleading "will not spin down
  anything"; the daemon start line includes the mode.

## 0.1.3

- Fix: the AppArmor profile now grants `CAP_SYS_RAWIO` (`capability sys_rawio,` in the top and the daemon sub-profile).
  AppArmor mediates the kernel's capable() check itself (the security_capable LSM hook), so without the rule every
  non-read-safe SCSI command failed with EPERM even though the container carried the capability – hd-idle's `ata`
  spindown path (ATA PASS-THROUGH) and smartctl's ATA commands were affected, while the `scsi` path (START STOP UNIT, in
  the kernel's read-safe list) worked.
- New option **Disable drive power management** (default on): the app issues `apm,off` and `standby,off` (via
  smartmontools) for every managed drive at app start and whenever a drive (re)appears, so hd-idle's idle time is the
  only thing that puts a drive to sleep – this stops some WD USB bridge firmwares from waking drives shortly after an
  external spindown (an effect invisible to I/O monitoring). Bridges that do not forward APM produce a logged one-time
  failure; the standby-timer disable is honored by all tested bridges.
- Robustness: the hd-idle-watch service compares and re-syncs both generated files (command line + drives list) every
  cycle, so an interrupted configuration install self-heals on the next tick instead of silently skipping the drive-PM
  treatment for affected drives; hd-idle-genargs now rejects option values containing whitespace (defense in depth
  against hand-edited options files); a hd-idle-pmfix failure at app start is logged as a warning instead of failing the
  boot (consistent with the watcher's re-application path).
- Documentation: shorter, clearer option descriptions in the settings dialog; the **Ignore spin-down detection**
  description now warns about possible extra wear on some bridges.
- Performance: the watcher's per-tick configuration regeneration skips the boot-only disk inventory walk (two process
  spawns per disk plus one per by-id link per disk), and the healthcheck probe scans `/proc` with the read builtin
  instead of one `cat` per process – cutting the app's periodic process churn by roughly 90% (no behavior change).

## 0.1.2

Development version, never published.

## 0.1.1

Development version, never published.

## 0.1.0

- Initial release.
- hd-idle daemon watching disk activity (`/proc/diskstats`) and spinning down idle `sd*` disks (USB, SATA) via SCSI or
  ATA commands.
- Per-drive configuration (idle time, command type, power condition) via stable `/dev/disk/by-id` device selection;
  opt-in mode (only listed drives are touched) and opt-out mode (global defaults with per-drive overrides/exclusions).
- System disk always excluded (supervisor device policy, boot-device/`hassos-*` detection, hd-idle's `sd*`-only
  monitoring scope).
- Hotplug-aware: dynamic device-access grants and runtime by-id re-resolution; drives moved between ports/machines are
  picked up automatically (watcher restarts hd-idle with the updated kernel names).
- Detailed activity log (optional, `/data/hd-idle.log`), debug mode, ignore-spin-down-detection (global hd-idle
  setting).
- hd-idle apk package pinned (1.22-r7): Alpine-side package updates become explicit app releases, guided by the CI drift
  check (see the repository-root `KNOWLEDGE.md` apk package version policy).
- Custom AppArmor profile; the daemon runs network-free under its own sub-profile.
- Debug mode emits hd-idle's `-d` flag once (it was previously passed twice).
