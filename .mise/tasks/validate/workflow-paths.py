#!/usr/bin/env -S uv run --with pyyaml python3
# fmt: off
#MISE description="Check the builder and version-guard push path filters against their in-workflow path sources"
# fmt: on

"""validate:workflow-paths: compare push path filters with the lists they mirror.

GitHub evaluates `on.push.paths` from the workflow YAML before checkout, so the builder and
version-guard workflows cannot use their in-workflow enumerations as filters and mirror them
instead: builder.yaml's `env.MONITORED_FILES` plus the workflow files its init job full-rebuilds
on, and version-guard.yaml's `is_device_visible()` case tokens. This canary fails `mise run check`
when either side drifts (why: root KNOWLEDGE.md §"CI: Branch protection and platform-native
automerge").
"""

from __future__ import annotations

import os
import pathlib
import re
import sys

import yaml  # ty: ignore[import-not-found] - uv-run --with dep, no repo venv for ty

ROOT = pathlib.Path(os.environ.get("MISE_PROJECT_ROOT", "."))
WORKFLOWS = ROOT / ".github" / "workflows"
WORKFLOW_FILE_RE = re.compile(r"\.github/workflows/[\w.-]+\.ya?ml")
# One positive `is_device_visible()` case branch: `rootfs | rootfs/* | ...)` followed by `return 0`.
CASE_TOKENS_RE = re.compile(r"(?m)^[ \t]*([^\n#]+?)\)[ \t]*\n[ \t]*return 0\b")

problems: list[str] = []


def fail(message: str) -> None:
    """Record a validation problem (printed at exit with a nonzero status)."""
    problems.append(message)


def load_workflow(name: str) -> dict[object, object]:
    """Load a workflow YAML file as a mapping."""
    path = WORKFLOWS / name
    try:
        data = yaml.safe_load(path.read_text())
    except yaml.YAMLError as err:
        sys.exit(f"{name}: YAML parse error: {err}")
    if not isinstance(data, dict):
        sys.exit(f"{name}: top level is not a mapping")
    return dict(data.items())


def mapping(value: object, what: str) -> dict[object, object]:
    """Return value as a mapping or exit with a shape error."""
    if not isinstance(value, dict):
        sys.exit(f"{what}: expected a mapping")
    return dict(value.items())


def push_paths(workflow: dict[object, object], name: str) -> list[str]:
    """Return the `on.push.paths` patterns of a workflow."""
    triggers = mapping(workflow.get("on") or workflow.get(True), f"{name}: on")
    push = mapping(triggers.get("push"), f"{name}: on.push")
    paths = push.get("paths")
    if not isinstance(paths, list):
        sys.exit(f"{name}: on.push.paths is missing or not a list")
    out: list[str] = []
    for pattern in paths:
        if not isinstance(pattern, str):
            sys.exit(f"{name}: on.push.paths contains a non-string entry")
        out.append(pattern)
    return out


def app_dirs() -> list[str]:
    """Return the top-level app directory names."""
    return sorted(
        p.name
        for p in ROOT.iterdir()
        if p.is_dir()
        and any(
            (p / config).is_file()
            for config in ("config.yaml", "config.yml", "config.json")
        )
    )


def builder_expected(workflow: dict[object, object], apps: list[str]) -> set[str]:
    """Derive builder's expected push paths from MONITORED_FILES and the full-rebuild files."""
    env = mapping(workflow.get("env"), "builder.yaml: env")
    monitored = env.get("MONITORED_FILES")
    if not isinstance(monitored, str) or not monitored.split():
        sys.exit("builder.yaml: env.MONITORED_FILES is missing or empty")
    tokens = monitored.split()
    jobs = mapping(workflow.get("jobs"), "builder.yaml: jobs")
    init = mapping(jobs.get("init"), "builder.yaml: jobs.init")
    steps = init.get("steps")
    if not isinstance(steps, list):
        sys.exit("builder.yaml: jobs.init.steps is not a list")
    filter_run = ""
    for step in steps:
        if isinstance(step, dict) and step.get("id") == "filter":
            run = step.get("run")
            if isinstance(run, str):
                filter_run = run
    full_rebuild = set(WORKFLOW_FILE_RE.findall(filter_run))
    if not full_rebuild:
        sys.exit("builder.yaml: no workflow files found in the init filter step")
    expected = set(full_rebuild)
    for token in tokens:
        expected.add(f"*/{token}")
        if any((ROOT / app / token).is_dir() for app in apps):
            expected.add(f"*/{token}/**")
    return expected


def version_guard_expected(workflow: dict[object, object]) -> set[str]:
    """Derive version-guard's expected push paths from the is_device_visible() case tokens."""
    jobs = mapping(workflow.get("jobs"), "version-guard.yaml: jobs")
    job = mapping(jobs.get("version-guard"), "version-guard.yaml: jobs.version-guard")
    steps = job.get("steps")
    if not isinstance(steps, list):
        sys.exit("version-guard.yaml: jobs.version-guard.steps is not a list")
    guard_run = ""
    for step in steps:
        if isinstance(step, dict):
            run = step.get("run")
            if isinstance(run, str) and "is_device_visible() {" in run:
                guard_run = run
    if not guard_run:
        sys.exit("version-guard.yaml: no step defines is_device_visible()")
    case_start = guard_run.find('case "$sub" in')
    case_end = guard_run.find("esac", max(case_start, 0))
    if case_start < 0 or case_end < 0:
        sys.exit("version-guard.yaml: is_device_visible() has no case block")
    expected: set[str] = set()
    for match in CASE_TOKENS_RE.finditer(guard_run[case_start:case_end]):
        for raw in match.group(1).split("|"):
            token = raw.strip()
            if not token:
                continue
            if token.endswith("/*"):
                expected.add(f"*/{token[:-2]}/**")
            else:
                expected.add(f"*/{token}")
    if not expected:
        sys.exit("version-guard.yaml: no is_device_visible() case tokens found")
    return expected


def check(name: str, actual: list[str], expected: set[str]) -> None:
    """Compare a workflow's push paths with its expected set."""
    if len(actual) != len(set(actual)):
        fail(f"{name}: duplicate entries in on.push.paths")
    actual_set = set(actual)
    missing = sorted(expected - actual_set)
    extra = sorted(actual_set - expected)
    if missing:
        fail(
            f"{name}: on.push.paths is missing patterns for its in-workflow sources: {', '.join(missing)}"
        )
    if extra:
        fail(
            f"{name}: on.push.paths has patterns with no in-workflow source: {', '.join(extra)}"
        )


def main() -> int:
    """Run the workflow-path drift checks."""
    apps = app_dirs()
    if not apps:
        sys.exit("no app directories found")
    builder = load_workflow("builder.yaml")
    version_guard = load_workflow("version-guard.yaml")
    check(
        "builder.yaml",
        push_paths(builder, "builder.yaml"),
        builder_expected(builder, apps),
    )
    check(
        "version-guard.yaml",
        push_paths(version_guard, "version-guard.yaml"),
        version_guard_expected(version_guard),
    )
    if problems:
        for problem in problems:
            print(f"ERROR: {problem}", file=sys.stderr)
        return 1
    print("validate:workflow-paths OK")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
