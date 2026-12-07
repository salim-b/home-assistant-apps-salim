#!/usr/bin/env bats
# shellcheck shell=bats
## The --check detection contract: exit codes (0 clean / 3 changed), per-tick silence, replace-not-
## stack rebinds and the topmost-of-stack mount semantics.

bats_load_library bats-support
bats_load_library bats-assert
load helpers

setup() {
  reset_runtime
}

# --check must reach "no baseline" WITHOUT reading the options: the cache stub is removed, and an
# option read would hit the missing Supervisor API and fail differently.
@test "--check without a baseline state file reports changed, silently" {
  run_apply NONE --check --quiet
  assert_failure 3
  assert_output ""
}

@test "--check on the recorded baseline is clean and silent" {
  mkdir -p /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_success
  run_apply NONE --check --quiet
  assert_success
  assert_output ""
}

# A replug at the share path is a fresh mount object (new mount id, new dev:ino) – detected as
# changed even though the mirror still serves the old superblock clone.
@test "replug at the share path is detected as changed; undoing it restores clean" {
  mkdir -p /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_success
  mkdir -p /media/otherdrive
  echo replugged >/media/otherdrive/replug.txt
  mount --bind /media/otherdrive /share/nfs
  run_apply NONE --check --quiet
  assert_failure 3
  umount /share/nfs
  run_apply NONE --check --quiet
  assert_success
}

# A rebind whose umount is skipped stacks the fresh bind over the stale one: the topmost content is
# correct, but the stale mount leaks and keeps pinning the old superblock – one leaked mount per
# replug cycle.
@test "rebind after a re-mount replaces the stale mirror instead of stacking" {
  mkdir -p /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_success
  mkdir -p /media/replug
  echo replugged >/media/replug/replug.txt
  mount --bind /media/replug /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_success
  assert_mounted 1 /data/pseudo_root/share/nfs
  [ -e /data/pseudo_root/share/nfs/replug.txt ]
  run_apply NONE --check --quiet
  assert_success
}

# A detached drive whose mountpoint directory is removed (e.g. udisks-style mountpoint cleanup)
# leaves the mirror serving the detached superblock clone: detection must treat that as changed and
# the apply must umount the clone and fall back to an empty directory.
@test "vanished source: stale clone dropped for an empty fallback" {
  mkdir -p /media/usb0
  echo data >/media/usb0/file.txt
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  assert_mounted 1 /data/pseudo_root/media/usb0
  rm -rf /media/usb0
  run_apply NONE --check --quiet
  assert_failure 3
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  assert_mounted 0 /data/pseudo_root/media/usb0
  [ -d /data/pseudo_root/media/usb0 ]
  run ls -A /data/pseudo_root/media/usb0
  assert_output ""
  run_apply NONE --check --quiet
  assert_success
}

# Stacked mounts at a share path: the check must track the TOPMOST mount of the stack (what stat
# resolves), not a stale ID pick – stacking order comes from the mountinfo parent chain, because
# mounts propagated in from other namespaces keep foreign IDs.
@test "stacked mounts: the check tracks the topmost of the stack" {
  mkdir -p /media/usb0
  echo bottom >/media/usb0/layer.txt
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  mkdir -p /media/stack-a /media/stack-b
  echo a >/media/stack-a/a.txt
  echo b >/media/stack-b/b.txt
  mount --bind /media/stack-a /media/usb0
  mount --bind /media/stack-b /media/usb0
  run_apply NONE --check --quiet
  assert_failure 3
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  [ -e /data/pseudo_root/media/usb0/b.txt ]
  umount /media/usb0
  run_apply NONE --check --quiet
  assert_failure 3
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  [ -e /data/pseudo_root/media/usb0/a.txt ]
  [ ! -e /data/pseudo_root/media/usb0/b.txt ]
}
