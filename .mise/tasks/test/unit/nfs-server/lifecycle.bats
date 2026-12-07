#!/usr/bin/env bats
# shellcheck shell=bats
## The full-apply lifecycle: exports, pseudo-root mirror, baseline state, --quiet silence and the
## --boot fallback.

bats_load_library bats-support
bats_load_library bats-assert
load helpers

setup() {
  reset_runtime
}

@test "valid single share: exports, mirror, baseline, nfsd args, app IP" {
  mkdir -p /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_success
  run cat /etc/exports
  assert_output --partial "/data/pseudo_root/share/nfs $NET1(fsid=1,$OPTS)"
  assert_output --partial "/data/pseudo_root $NET1(fsid=0,ro,no_subtree_check)"
  assert_mounted 1 /data/pseudo_root/share/nfs
  # Line-anchored file checks stay in awk: bash =~ anchors ^ and $ at string ends, not per line.
  run awk '$0 ~ /^\/share\/nfs [0-9]+ ([0-9]+:[0-9]+|none)$/ { c++ } END { print c + 0 }' /var/lib/nfs/mirrors.state
  assert_output 1
  run awk '$0 ~ /^rpc\.nfsd --no-nfs-version 3/ { c++ } END { print c + 0 }' /etc/nfsd.args
  assert_output 1
  [ -s /var/lib/nfs/app.ip ]
}

# A fully clean re-run must stay completely silent (the watcher's per-tick silence invariant –
# clean work writes and logs nothing).
@test "clean re-apply with --quiet succeeds silently" {
  mkdir -p /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_success
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")" --quiet
  assert_success
  assert_output ""
}

@test "one path on two networks: per-network export lines, one deduplicated mirror" {
  mkdir -p /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS"),$(share /share/nfs "$NET2" ro,no_subtree_check)]")"
  assert_success
  run cat /etc/exports
  assert_output --partial "/data/pseudo_root/share/nfs $NET1(fsid=1,$OPTS)"
  assert_output --partial "/data/pseudo_root/share/nfs $NET2(fsid=2,ro,no_subtree_check)"
  assert_output --partial "/data/pseudo_root $NET1(fsid=0,ro,no_subtree_check)"
  assert_output --partial "/data/pseudo_root $NET2(fsid=0,ro,no_subtree_check)"
  assert_mounted 1 /data/pseudo_root/share/nfs
}

# Without --boot: export the empty fallback directory, warn, succeed (a detached drive must not
# fail the apply – the watcher re-binds once the path reappears).
@test "missing share directory without --boot: fallback export, clean and quiet" {
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")"
  assert_success
  assert_output --regexp "does not exist"
  run cat /etc/exports
  assert_output --partial "/data/pseudo_root/media/usb0 $NET1(fsid=1,$OPTS)"
  assert_mounted 0 /data/pseudo_root/media/usb0
  [ -d /data/pseudo_root/media/usb0 ]
  run_apply NONE --check --quiet
  assert_success
  run_apply "$(opts "[$(share /media/usb0 "$NET1" "$OPTS")]")" --quiet
  assert_success
  assert_output ""
}

@test "--boot creates a missing share directory with the configured defaults and mirrors it" {
  run_apply "$(opts "[$(share /share/booted "$NET1" "$OPTS")]")" --boot
  assert_success
  run stat -c '%u:%g:%a' /share/booted
  assert_output "1000:1000:755"
  assert_mounted 1 /data/pseudo_root/share/booted
}
