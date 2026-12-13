#!/usr/bin/env python3
"""Changed-path detection for the Builder workflow's init job.

The base to diff against comes from the triggering event: a pull request's merge base with
its base branch, or a push's previous tip. When that previous tip is unavailable (first push,
force push), every tracked path is printed instead, so the caller rebuilds every app rather
than skipping on an unknown diff. The paths are printed as a JSON array on one line, so a
path may contain spaces. The event inputs arrive through the environment (`EVENT_NAME`,
`BASE_REF`, `BEFORE`), set by `.github/workflows/builder.yaml`.
"""

from __future__ import annotations

import json
import os
import shutil
import subprocess
import sys

NULL_SHA = "0" * 40
GIT = shutil.which("git")


def _run(*args: str, check: bool = True) -> subprocess.CompletedProcess[bytes]:
    """Run git with a fixed argv and return the completed process."""
    if GIT is None:
        sys.exit("git not found on PATH")
    try:
        return subprocess.run(  # noqa: S603 – fixed argv, no shell; operands are repository refs
            [GIT, *args],
            check=check,
            capture_output=True,
        )
    except subprocess.CalledProcessError as exc:
        stderr = exc.stderr.decode(errors="replace").strip()
        sys.exit(f"git {args[0]} failed: {stderr or str(exc)}")


def _commit_exists(rev: str) -> bool:
    """Return whether rev resolves to a commit in this repository."""
    proc = _run("cat-file", "-e", f"{rev}^{{commit}}", check=False)
    return proc.returncode == 0


def _changed_paths(base: str) -> list[str]:
    """Return the paths that differ between base and HEAD."""
    out = _run("diff", "--name-only", "-z", "--no-renames", base, "HEAD").stdout
    return [os.fsdecode(part) for part in out.split(b"\0") if part]


def _base(event_name: str, base_ref: str, before: str) -> str | None:
    """Return the commit to diff against, or None when the previous state is unknown.

    Args:
        event_name: The triggering event, `pull_request` or `push`.
        base_ref: The pull request's base branch.
        before: The push's previous tip.
    """
    if event_name == "pull_request":
        merge_base = _run("merge-base", f"origin/{base_ref}", "HEAD")
        return merge_base.stdout.decode().strip()
    if event_name == "push":
        if before == NULL_SHA or not _commit_exists(before):
            return None
        return before
    sys.exit(f"unsupported event: {event_name}")


def main() -> None:
    """Print the changed paths as a JSON array on one line."""
    event_name = os.environ.get("EVENT_NAME")
    if event_name is None:
        sys.exit("EVENT_NAME not set")
    base = _base(
        event_name,
        os.environ.get("BASE_REF", ""),
        os.environ.get("BEFORE", ""),
    )
    if base is None:
        print("previous tip unavailable; listing every tracked path", file=sys.stderr)
        out = _run("ls-files", "-z").stdout
        paths = [os.fsdecode(part) for part in out.split(b"\0") if part]
    else:
        paths = _changed_paths(base)
    print(json.dumps(sorted(paths)))


if __name__ == "__main__":
    main()
