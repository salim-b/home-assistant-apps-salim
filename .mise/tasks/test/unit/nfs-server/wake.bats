#!/usr/bin/env bats
# shellcheck shell=bats
## The --wake contract: force-probe semantics through the PATH-argument seam (the harness cannot mount
## autofs, so the trigger gate itself stays device-verified), silence under --quiet, no writes, no option
## reads in force-probe mode, and the usage errors.

bats_load_library bats-support
bats_load_library bats-assert
load helpers

setup() {
  reset_runtime
}

# Force-probe an existing directory: it "wakes" – reported on stdout, exit 3. The removed options cache
# proves force-probe mode reads no options (an option read would hit the missing Supervisor API and fail
# differently).
@test "--wake force-probe of an existing path reports it woken" {
  mkdir -p /share/nfs
  run_apply NONE --wake --quiet /share/nfs
  assert_failure 3
  assert_output "/share/nfs"
}

@test "--wake force-probe of an absent path wakes nothing, silently" {
  run_apply NONE --wake --quiet /share/nfs
  assert_success
  assert_output ""
}

@test "--wake force-probe of a mixed list reports only the existing path" {
  mkdir -p /share/nfs
  run_apply NONE --wake --quiet /share/nfs /media/drive
  assert_failure 3
  assert_output "/share/nfs"
}

@test "--wake force-probe reports every woken path, in the given order" {
  mkdir -p /share/nfs /media/drive
  run_apply NONE --wake --quiet /share/nfs /media/drive
  assert_failure 3
  assert_output $'/share/nfs\n/media/drive'
}

# --wake never writes: no exports table, no nfsd args, no baseline state, no pseudo root, no mirror mounts.
@test "--wake force-probe touches no state" {
  mkdir -p /share/nfs
  run_apply NONE --wake --quiet /share/nfs
  assert_failure 3
  [ ! -e /etc/exports ]
  [ ! -e /etc/nfsd.args ]
  [ ! -d /var/lib/nfs ]
  [ ! -d /data/pseudo_root ]
  assert_mounted 0 /data/pseudo_root/share/nfs
}

@test "--wake stays silent about a failed probe under --quiet" {
  run_apply NONE --wake --quiet /share/nonexistent
  assert_success
  assert_output ""
}

@test "--wake narrates a failed probe without --quiet" {
  run_apply NONE --wake /share/nonexistent
  assert_success
  assert_output --partial "woke nothing"
}

@test "--wake adds no narrative for a woken path without --quiet" {
  mkdir -p /share/nfs
  run_apply NONE --wake /share/nfs
  assert_failure 3
  assert_output "/share/nfs"
}

# Selection mode (no PATH arguments): reads the options and probes only trigger-covered sources – the
# harness has no autofs, so every configured share skips the gate and nothing wakes.
@test "--wake selection mode probes nothing without a trigger-covered source" {
  mkdir -p /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS"),$(share /media/drive "$NET1" "$OPTS")]")" --wake --quiet
  assert_success
  assert_output ""
}

@test "--wake selection mode reports a missing shares option like the apply path" {
  run_apply '{"default_uid":1000,"default_gid":1000,"default_permissions":"755","n_threads":8,"lease_time":300}' \
    --wake --quiet
  assert_failure 1
  assert_output --regexp "No NFS shares configured"
}

@test "rejection: PATH arguments without --wake stay a usage error" {
  run_apply NONE --quiet /share/nfs
  assert_failure 1
  assert_output --regexp "Unknown nfsd-apply argument"
}

@test "rejection: --wake with --boot or --check" {
  run_apply NONE --wake --check
  assert_failure 1
  assert_output --regexp "cannot be combined"
  run_apply NONE --wake --boot
  assert_failure 1
  assert_output --regexp "cannot be combined"
}
