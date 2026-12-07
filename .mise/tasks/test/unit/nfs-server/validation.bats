#!/usr/bin/env bats
# shellcheck shell=bats
## nfsd-apply's option-validation matrix and argument/configuration errors.

bats_load_library bats-support
bats_load_library bats-assert
load helpers

setup() {
  reset_runtime
}

@test "rejection: out-of-root path /etc/passwd" {
  run_apply "$(opts "[$(share /etc/passwd "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "outside of /share/ or /media/"
}

@test "rejection: out-of-root path /sharefoo (prefix look-alike)" {
  run_apply "$(opts "[$(share /sharefoo "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "outside of /share/ or /media/"
}

@test "rejection: relative path (the outside-root guard fires first)" {
  run_apply "$(opts "[$(share share/nfs "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "outside of /share/ or /media/"
}

@test "rejection: empty path component (double slash)" {
  run_apply "$(opts "[$(share /share//nfs "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "must be an absolute path"
}

@test "rejection: trailing slash" {
  run_apply "$(opts "[$(share /share/nfs/ "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "must be an absolute path"
}

@test "rejection: whitespace in path" {
  run_apply "$(opts "[$(share '/share/my nfs' "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "free of whitespace and backslashes"
}

@test "rejection: whitespace in network" {
  run_apply "$(opts "[$(share /share/nfs '192.168.1.0/24 10.0.0.0/8' "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "free of whitespace and backslashes"
}

@test "rejection: whitespace in options" {
  run_apply "$(opts "[$(share /share/nfs "$NET1" 'rw, no_subtree_check')]")"
  assert_failure 1
  assert_output --regexp "free of whitespace and backslashes"
}

# The backslash cases rely on JSON escaping: two shell backslashes are the JSON escape for ONE
# literal backslash, which the script rejects. A single shell backslash would be an invalid JSON
# escape – a parse error, not the rejection under test.
@test "rejection: backslash in path" {
  run_apply "$(opts "[$(share '/share/we\\ird' "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "free of whitespace and backslashes"
}

@test "rejection: backslash in network" {
  run_apply "$(opts "[$(share /share/nfs '192.168.1.0\\24' "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "free of whitespace and backslashes"
}

@test "rejection: backslash in options" {
  run_apply "$(opts "[$(share /share/nfs "$NET1" 'rw,no\\subtree_check')]")"
  assert_failure 1
  assert_output --regexp "free of whitespace and backslashes"
}

@test "rejection: empty network" {
  run_apply "$(opts "[$(share /share/nfs '' "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "free of whitespace and backslashes"
}

@test "rejection: empty options" {
  run_apply "$(opts "[$(share /share/nfs "$NET1" '')]")"
  assert_failure 1
  assert_output --regexp "free of whitespace and backslashes"
}

@test "rejection: duplicate (path, network) with identical settings" {
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS"),$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "more than once with identical settings"
}

@test "rejection: duplicate (path, network) with conflicting options" {
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS"),$(share /share/nfs "$NET1" ro)]")"
  assert_failure 1
  assert_output --regexp "more than once with conflicting options"
}

# A ".." component resolves the mirror path OUTSIDE the pseudo root (/share/.. is /share, /media/..
# is /): the bind phase would mount over the pseudo file system root itself. Dot components must be
# rejected; the dot-prefixed name below stays accepted.
@test "rejection: parent-directory component /share/.." {
  run_apply "$(opts "[$(share /share/.. "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "must be an absolute path"
}

@test "rejection: current-directory component /media/./x" {
  run_apply "$(opts "[$(share /media/./x "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "must be an absolute path"
}

@test "dot-prefixed directory name (not a dot component) is accepted" {
  mkdir -p /share/.hidden
  run_apply "$(opts "[$(share /share/.hidden "$NET1" "$OPTS")]")"
  assert_success
}

@test "rejection: share path exists but is not a directory" {
  touch /share/nfs
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")"
  assert_failure 1
  assert_output --regexp "not a directory"
}

@test "rejection: unknown argument" {
  run_apply "$(opts "[$(share /share/nfs "$NET1" "$OPTS")]")" --bogus
  assert_failure 1
  assert_output --regexp "Unknown nfsd-apply argument"
}

@test "rejection: empty shares list" {
  run_apply "$(opts '[]')"
  assert_failure 1
  assert_output --regexp "No NFS shares configured"
}

@test "rejection: shares key missing entirely" {
  run_apply '{"default_uid":1000,"default_gid":1000,"default_permissions":"755","n_threads":8,"lease_time":300}'
  assert_failure 1
  assert_output --regexp "No NFS shares configured"
}

@test "rejection: no options at all" {
  run_apply NONE
  assert_failure 1
}
