#!/usr/bin/env python3
# fmt: off
#MISE description="Insert the templated changelog section for a dependency pin bump (apk pin or base image)"
#USAGE flag "--kind <kind>" required=#true help="Dependency kind: apk (pinned apk package) or base (HA base image)"
#USAGE flag "--app <app>" required=#true help="App directory whose CHANGELOG.md is updated"
#USAGE flag "--pkg <pkg>" help="Pinned apk package name, e.g. hd-idle (required for --kind apk)"
#USAGE flag "--old <old>" required=#true help="Old pin: apk pkgver-pkgrel or base image tag"
#USAGE flag "--new <new>" required=#true help="New pin (same shapes as --old)"
#USAGE flag "--version <version>" required=#true help="App version the section is titled with (bumped in the same PR)"
#USAGE flag "--dry-run" help="Print the change that would be made instead of writing CHANGELOG.md"
# fmt: on

"""changelog:dep-bump: insert the templated changelog section for a dependency pin bump.

The Renovate dependency-pin PR (apk pin: `apk_pin` label; base image: `base_image` label) is merged
without a changelog entry – the dep-bump workflow's changelog job runs this task post-merge to fill
it (policies: root KNOWLEDGE.md §"apk package version policy", §"Base image version policy"); local
runs share the same code path. Idempotent: the `## <version>` section is inserted only when that
heading is absent, and a bullet already recorded under an existing section is not duplicated –
several pins of one app can share one version (split packages drift together; a record that arrives
after its section exists is appended as an additional bullet). Bullets are end-user phrased (versions
in code spans) and greedy-wrapped at the repository's Markdown width (panache, 120 chars) so
`mise run fmt` right after the insertion is a no-op and the dry-run output matches the committed form.
"""

from __future__ import annotations

import os
import pathlib
import re
import sys

ROOT = pathlib.Path(os.environ.get("MISE_PROJECT_ROOT", "."))

WIDTH = 120  # panache's reflow width (panache.toml)
CONTINUATION_INDENT = "  "  # Markdown list-item continuation indent

KINDS = ("apk", "base")


def _argv_value(name: str) -> str:
    """CLI fallback for direct (non-mise) runs: `--<name> <value>` in argv.

    mise passes options as env vars; this keeps direct invocations honest.
    """
    flag = f"--{name}"
    if flag in sys.argv:
        idx = sys.argv.index(flag)
        if idx + 1 < len(sys.argv):
            return sys.argv[idx + 1]
    return ""


def _val(name: str) -> str:
    """Read a mise #USAGE option value (env var; argv fallback for direct runs).

    The spec declares the flag required=true, so mise fails a missing flag
    before the script runs – but empty values pass mise's check and are
    rejected here (the Python equivalent of the shell's `${usage_name:?}`).
    """
    value = os.environ.get(f"usage_{name.replace('-', '_')}", "") or _argv_value(name)
    if not value:
        sys.exit(f"changelog:dep-bump: --{name} must not be empty")
    return value


def _flag(name: str) -> bool:
    """Read a mise #USAGE boolean flag (env vars, or argv for direct runs)."""
    env = f"usage_{name.replace('-', '_')}"
    return os.environ.get(env, "").lower() in ("true", "1") or f"--{name}" in sys.argv


def wrap_bullet(text: str) -> list[str]:
    """Greedy word wrap at WIDTH with a CONTINUATION_INDENT continuation.

    The emitted bullet is already in panache's reflowed form (`mise run fmt`
    after the insertion does not rewrite it).
    """
    words = text.split()
    lines: list[str] = []
    current = ""
    for word in words:
        candidate = f"{current} {word}" if current else word
        indent = CONTINUATION_INDENT if lines else ""
        if len(indent + candidate) > WIDTH and current:
            lines.append(indent + current)
            current = word
        else:
            current = candidate
    if current:
        lines.append((CONTINUATION_INDENT if lines else "") + current)
    return lines


def bullet(kind: str, pkg: str, old: str, new: str) -> str:
    """The changelog bullet for one dependency pin bump."""
    if kind == "apk":
        prefix = f"- Updated the bundled `{pkg}` from `{old}` to `{new}`"
        if old.rsplit("-", 1)[0] == new.rsplit("-", 1)[0]:
            # pkgrel-only: same upstream release, Alpine repackaged it.
            return f"{prefix} (Alpine packaging update)."
        return f"{prefix}."
    return (
        f"- Updated the underlying Home Assistant base image from `{old}` to `{new}`."
    )


def _unwrapped_bullets(body: list[str]) -> set[str]:
    """Unwrapped bullet texts of a changelog section body (continuation lines re-joined).

    A wrapped bullet's continuation lines carry CONTINUATION_INDENT; the unwrap re-joins each bullet
    with single spaces so presence checks compare against the unwrapped bullet() output.
    """
    bullets: list[str] = []
    for line in body:
        stripped = line.strip()
        if not stripped or line.startswith("## "):
            continue
        if line.startswith("- "):
            bullets.append(line.rstrip())
        elif bullets:
            bullets[-1] += f" {stripped}"
    return set(bullets)


def _section_span(
    lines: list[str], heading_re: re.Pattern[str]
) -> tuple[int, int] | None:
    """(heading index, end index) of the first `## …` heading matching heading_re.

    The end index is the next `## ` heading's index or len(lines); None when the heading is absent.
    """
    start = next(
        (idx for idx, line in enumerate(lines) if heading_re.match(line)), None
    )
    if start is None:
        return None
    end = next(
        (idx for idx in range(start + 1, len(lines)) if lines[idx].startswith("## ")),
        len(lines),
    )
    return start, end


def main() -> int:
    """Insert or extend the templated changelog section (or print the change with --dry-run)."""
    app = _val("app")
    kind = _val("kind")
    if kind not in KINDS:
        sys.exit(f"changelog:dep-bump: --kind must be one of {KINDS}, got '{kind}'")
    pkg = _val("pkg") if kind == "apk" else ""
    old = _val("old")
    new = _val("new")
    version = _val("version")
    dry_run = _flag("dry-run")

    if old == new:
        sys.exit(
            f"changelog:dep-bump: --old and --new are identical ({old}) – nothing to record"
        )
    changelog = ROOT / app / "CHANGELOG.md"
    if not changelog.is_file():
        sys.exit(f"changelog:dep-bump: {changelog} does not exist (app '{app}')")

    heading = f"## {version}"
    heading_re = re.compile(rf"^## {re.escape(version)}(?:\s|$)")
    bullet_text = bullet(kind, pkg, old, new)
    bullet_lines = wrap_bullet(bullet_text)
    detail = (
        f"{kind} pin {old} -> {new}" if kind == "apk" else f"base image {old} -> {new}"
    )

    lines = changelog.read_text().splitlines()
    span = _section_span(lines, heading_re)
    if span is None:
        anchor = next(
            (idx for idx, line in enumerate(lines) if line.strip() == "# Changelog"),
            None,
        )
        if anchor is None:
            sys.exit(
                f"changelog:dep-bump: {changelog} has no '# Changelog' heading – unexpected "
                f"structure, refusing to modify"
            )

        rest = lines[anchor + 1 :]
        while rest and not rest[0].strip():
            rest.pop(0)
        section = ["", heading, "", *bullet_lines, ""]
        new_lines = lines[: anchor + 1] + section + rest
        done, plan = (
            f"inserted '{heading}' section",
            f"would insert '{heading}' section",
        )
        preview = "\n".join(section).strip("\n")
    else:
        start, end = span
        body = lines[start + 1 : end]
        if bullet_text in _unwrapped_bullets(body):
            print(
                f"changelog:dep-bump: [{app}] '{detail}' is already recorded under "
                f"'{heading}' – nothing to do"
            )
            return 0
        last = max((idx for idx, line in enumerate(body) if line.strip()), default=-1)
        insert_at = start + 1 + last + 1
        new_lines = lines[:insert_at] + bullet_lines + lines[insert_at:]
        done = f"appended bullet to '{heading}' section"
        plan = f"would append a bullet to '{heading}' section"
        preview = "\n".join(bullet_lines)

    if dry_run:
        print(f"changelog:dep-bump: [{app}] {plan} ({detail}):")
        print()
        print(preview)
        print()
        return 0

    changelog.write_text("\n".join(new_lines) + "\n")
    print(f"changelog:dep-bump: [{app}] {done} ({detail})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
