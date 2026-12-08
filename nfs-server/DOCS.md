# Home Assistant app: NFS Server

## Configuration

NFS shares are configured in the app's [settings](/config/app/f8b2d53d_nfs-server/config): Each **NFS shares** entry
exports one directory of the Home Assistant host to a set of allowed clients. An entry consists of the directory's
**Path**, the allowed client **Network** and the NFS export **Options** – see the field descriptions in the
configuration dialog for details and examples.

Saving configuration changes restarts the app, which then exports the configured shares.

Duplicate entries (the same path and network configured more than once) are rejected at startup with an explanatory
message: one option set applies per path and network pair. The same path with different networks is valid – it exports
the directory with different options per network.

## Mounting a share

The server only provides NFSv4.x, so mount with `-t nfs4`, using the share's **Path** as the export path. For the
default share:

```sh
mount -t nfs4 homeassistant.local:/share/nfs /mnt/nfs
```

For read-only access to all configured shares at once (under a single parent), mount the NFS pseudo-filesystem root:

```sh
mount -t nfs4 homeassistant.local:/ /mnt/nfs
```

## Filesystem permissions for NFS shares

The NFS server requires appropriate filesystem permissions on shared directories.

- Shares must be **directories** located underneath `/share/` or `/media/` (the mapped roots themselves may be shared
  too); files cannot be NFS export points, and other paths cannot be exported.

- For new directories: The app will create new directories with the default ownership and permissions configured in the
  app's settings.

- For existing directories: The app will not modify existing permissions. Note that export options like `rw` do not
  override file permissions: NFS requests are evaluated with the client's effective user/group (after `root_squash` /
  `all_squash` squashing to `anonuid`/`anongid`), so the shared directory must be readable/writable for those identities
  (e.g. a directory owned by `root:root` will not be writable by clients squashed to uid/gid `1000`).

## NFSv4 client state recovery

The app runs the kernel's client-recovery tracker (`nfsdcld`, with a persistent SQLite store in the app's data
directory), so clients that are connected across an app (re)start keep their state – open files, byte-range locks and
delegations: they reclaim it from the tracker's records during the grace period that follows the restart, instead of
losing it. Held locks surviving an app update/restart are the visible effect.

Idle clients renew their state at ~`lease/3` intervals, which is why `grace_time` relates to `lease_time` – the option's
field description in the configuration dialog has the details.

## Automatic drive remount handling

Drives behind NFS shares (typically USB disks mounted under `/media/`) can be unplugged and replugged while the app is
running. The app watches its configured share paths for such mount changes and recovers on its own – no manual app
restart needed:

- **Drive replugged** (same or different device name, mounted at the same path): the app brings the drive back on its
  own – it regularly checks for shares whose drive has not remounted yet and triggers the system to mount it, without
  waiting for anything else to access the drive first. This takes about three minutes at worst, usually less; within
  about half a minute of the drive being mounted again, the affected shares serve its current content again. Connected
  clients keep working across this via the NFSv4 state recovery described above.
- **Drive unplugged**: the affected shares temporarily export an empty directory. The app never serves stale data from
  the detached drive's filesystem, so once the drive is gone the old files are no longer reachable over NFS. A tick
  message in the log notes the event; when the drive comes back the shares recover as above.

If a share path no longer resolves to a mount at all (the directory is missing rather than just unmounted), the app
exports an empty directory for it until the path reappears.

One clarification: what this section describes depends on the drive behind a share, not on the share's location. A
removable drive can be mounted under `/media/` or attached under `/share/` yourself (Settings > System > Storage, usage
"Share") – the app handles it the same way at either location. Shares pointing at the system's own internal storage
instead (the usual case under `/share/`) are always available: there is nothing to unplug or replug, and this section
does not apply to them.

## Security notes

- **Authentication**: NFSv4 with `sec=sys` has no cryptographic authentication – a client's claimed user ID is taken at
  face value. Anyone on an allowed network can connect as any user ID, therefore it's essential to allow only trusted
  networks.
- **Access control**: The `network` option of each share is the only access control (plus the port being published on
  **all** host interfaces by the container runtime – restricting reachability to the intended LAN is a router/firewall
  concern). Prefer listing specific networks over `*` (all clients).
- **Read-only by default**: Exports without `rw` in their options are read-only. For shares that only need to be read
  (e.g. media), omit `rw`.
- **User identity mapping**: By default, requests from user ID `0` (root) are squashed to the anonymous user defined via
  `anonuid` and `anongid` – see the option descriptions in the configuration dialog.

## Requirements

The NFS server runs in the host's kernel: it requires the host kernel to provide the `nfsd` kernel module
(`CONFIG_NFSD`). [Home Assistant OS](https://github.com/home-assistant/operating-system) ships this module on the
ODROID-M1/M1S, Home Assistant Green, Raspberry Pi 3/4/5 and Home Assistant Yellow boards; it is missing on the
generic-aarch64/generic-x86-64 and OVA (virtual machine) images and on the ODROID-C2/C4/N2 and Khadas VIM3 boards. On
boards without the module, the app fails to start with an explanatory error message. Enabling the module on all boards
is proposed upstream ([discussion #5334](https://github.com/orgs/home-assistant/discussions/5334)).
