#!/usr/bin/env bats
# shellcheck shell=bats
## The boot-gated reconciliation: removed shares' mirrors are reconciled away, pre-existing garbage
## is healed, and mirror CONTENTS are never touched. Removal applies use --boot, as the watcher's
## boot applies do. Facts: nfs-server/KNOWLEDGE.md §"mountd and the pseudo file system root".

bats_load_library bats-support
bats_load_library bats-assert
load helpers

setup() {
  reset_runtime
}

@test "removed share: orphaned mirror reconciled away, remaining mirror kept" {
  mkdir -p /share/nfs /share/other
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_success
  run_apply "$(opts "[$(share /share/other "$NET1" "$OPTS")]")" --boot
  assert_success
  [ ! -e /data/pseudo_root/share/nfs ]
  [ -d /data/pseudo_root/share ]
  run cat /etc/exports
  refute_output --partial "/data/pseudo_root/share/nfs"
  run_apply NONE --check --quiet
  assert_success
}

# The same path backing several networks is ONE mirror – its removal covers all of them.
@test "removed multi-network share: the deduplicated mirror is removed once" {
  mkdir -p /share/nfs /share/other
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS"),$(share /share/nfs "$NET2" ro)]")"
  assert_success
  run_apply "$(opts "[$(share /share/other "$NET1" "$OPTS")]")" --boot
  assert_success
  [ ! -e /data/pseudo_root/share/nfs ]
}

# Removed parent share, remaining nested child: the parent's directory stays (the child's
# mountpoint lives inside it) with its own bind dropped; the child mirror is re-bound outside it.
@test "removed parent share, remaining child: parent bind dropped, child re-bound outside it" {
  mkdir -p /media/usb0
  echo usb >/media/usb0/usb.txt
  run_apply "$(opts "[$(share /media "$NET1" "$OPTS"),$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")" --boot
  assert_success
  assert_mounted 0 /data/pseudo_root/media
  assert_mounted 1 /data/pseudo_root/media/usb0
  [ -d /data/pseudo_root/media ]
  [ -e /data/pseudo_root/media/usb0/usb.txt ]
  run_apply NONE --check --quiet
  assert_success
}

@test "removed parent and child: the whole mirror subtree is removed" {
  mkdir -p /media/usb0 /share/other
  run_apply "$(opts "[$(share /media "$NET1" "$OPTS"),$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  run_apply "$(opts "[$(share /share/other "$NET1" "$OPTS")]")" --boot
  assert_success
  [ ! -e /data/pseudo_root/media ]
}

# A live mirror nested inside a rebind candidate comes down with it (mounted: the candidate's umount
# would fail with EBUSY; unmounted: its fallback directory lives inside the candidate's bind clone
# and would be discarded). Synthetic staleness: the parent mirror is re-bound to a foreign source
# behind the script's back, the child mirror stays clean inside it.
@test "nested live mirror under a rebind candidate: boot apply re-binds both without EBUSY" {
  mkdir -p /media/usb0
  echo usb >/media/usb0/usb.txt
  run_apply "$(opts "[$(share /media "$NET1" "$OPTS"),$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  umount /data/pseudo_root/media/usb0
  umount /data/pseudo_root/media
  mkdir -p /media/foreign
  echo foreign >/media/foreign/foreign.txt
  mount --bind /media/foreign /data/pseudo_root/media
  # The child's mountpoint lived inside the parent's (now discarded) bind clone – recreate it
  # inside the foreign clone; the child mirror then serves the unchanged source object again.
  mkdir -p /data/pseudo_root/media/usb0
  mount --bind /media/usb0 /data/pseudo_root/media/usb0
  run_apply "$(opts "[$(share /media "$NET1" "$OPTS"),$(share /media/usb0 "$NET1" "$OPTS")]")" --boot
  assert_success
  assert_mounted 1 /data/pseudo_root/media/usb0
  [ -e /data/pseudo_root/media/usb0/usb.txt ]
  [ ! -e /data/pseudo_root/media/foreign.txt ]
  run_apply NONE --check --quiet
  assert_success
}

# Pre-existing garbage under the pseudo root (e.g. from before an app update, where /var/lib/nfs is
# wiped but /data persists) is healed by the same reconciliation.
@test "pre-existing garbage under the pseudo root is healed by a boot apply" {
  mkdir -p /data/pseudo_root/share/leftover /data/pseudo_root/media/oldstick
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")" --boot
  assert_success
  [ ! -e /data/pseudo_root/share ]
  [ ! -e /data/pseudo_root/media/oldstick ]
  [ -d /data/pseudo_root/media/usb0 ]
}

# Pins the 0.7.10 device incident: the reconciliation must never descend into a mounted mirror
# (find sees the source's own tree through the bind – classifying it as orphans would rmdir the
# drive's real empty directories through the mount). Facts: nfs-server/KNOWLEDGE.md §"Automatic
# mirror refresh (nfsd-watch)".
@test "reconciliation never touches anything inside a mirror" {
  mkdir -p /media/usb0/albums/'with spaces' /media/usb0/albums/empty-album /media/usb0/keep/nested
  echo data >/media/usb0/albums/'with spaces'/file.flac
  echo data >/media/usb0/keep/file.txt
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  local d
  for d in '/media/usb0/albums/with spaces' /media/usb0/albums/empty-album /media/usb0/keep/nested; do
    [ -d "/data/pseudo_root$d" ]
  done
  [ -f /data/pseudo_root/media/usb0/albums/'with spaces'/file.flac ]
  [ -f /media/usb0/albums/'with spaces'/file.flac ]
  refute_output --partial "orphaned mirror directory"
}

# Mid-run applies (the watcher's cycles) must not reconcile at all – the share set cannot change
# while the app runs, so any orphan work per tick would be pure risk. Planted garbage survives a
# mid-run apply and is cleaned by the next boot apply.
@test "boot-gating: mid-run applies never reconcile; boot applies clean up" {
  mkdir -p /media/usb0 /data/pseudo_root/stale_leftover/deeper
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  [ -d /data/pseudo_root/stale_leftover/deeper ]
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")" --boot
  assert_success
  [ ! -e /data/pseudo_root/stale_leftover ]
}
