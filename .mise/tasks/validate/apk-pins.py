#!/usr/bin/env python3
# fmt: off
#MISE description="Check pinned apk package versions in app Dockerfiles against the Alpine binary indexes (drift alarm)"
#USAGE arg "[app]" help="App directory to check (default: all apps)"
# fmt: on

"""validate:apk-pins: compare pinned apk package versions in app Dockerfiles against the Alpine binary indexes.

Drift = guided release (policy + why: root KNOWLEDGE.md §"apk package version policy"); CI runs
this task only on main pushes and the daily cron, never in the PR gate. Parsing and index/arch
semantics are the shared apk_pins module (canary fixtures: mise run validate:apk-pin-parser). The
task also cross-checks the Alpine branch the Renovate config pins (`versionCompatibility` regex,
apk registryUrls) against the Dockerfiles' BUILD_FROM defaults – the Alpine-branch-bump checklist's
config-side edits, which fail silently when forgotten (root KNOWLEDGE.md §"Base image version
policy").
"""

from __future__ import annotations

import http.client
import json
import os
import pathlib
import re
import sys
import time
import urllib.request

ROOT = pathlib.Path(os.environ.get("MISE_PROJECT_ROOT", "."))

# The shared pin parser (.github/scripts/apk_pins.py) – single source of the pin regex, the
# apk-add state machine and the index helpers (canary fixtures: mise run validate:apk-pin-parser).
sys.path.insert(0, str(ROOT / ".github" / "scripts"))
import apk_pins  # noqa: E402

CACHE = (
    pathlib.Path(os.environ.get("XDG_CACHE_HOME", pathlib.Path.home() / ".cache"))
    / "ha-apps-apk-pins"
)

APKINDEX_TTL = (
    24 * 3600
)  # the daily CI cron should see Alpine-side repoints within a day

FETCH_ATTEMPTS = (
    3  # one transient TLS drop on the runner→dl-cdn path must not fail the alarm
)

problems: list[str] = []
drifts: list[str] = []
_INDEX_MAPS: dict[tuple[str, str], dict[str, str] | None] = {}


def fail(app: str, msg: str) -> None:
    """Record a problem for app (printed at exit with a nonzero status)."""
    problems.append(f"[{app}] {msg}")


def drift(app: str, msg: str) -> None:
    """Record a pin drift for app (the remediation note is printed once at exit)."""
    drifts.append(f"[{app}] {msg}")


def find_apps() -> list[str]:
    """The apps to validate: the optional [app] arg, or all app dirs.

    `usage_app` env var (mise) or first argv token (direct runs); empty/unset
    means all apps, like the optional arg's shell `:-` expansion (empty ≡ unset).
    """
    for src in (
        os.environ.get("usage_app", ""),
        sys.argv[1] if len(sys.argv) > 1 else "",
    ):
        if src and not src.startswith("-"):
            return [src]
    return sorted(
        p.name
        for p in ROOT.iterdir()
        if (p / "config.yaml").is_file() or (p / "config.yml").is_file()
    )


def _fetch_index_text(url: str) -> str:
    """The unpacked APKINDEX text at url – up to 3 attempts with exponential backoff (1s, 2s).

    Retries transient fetch errors (TLS/connection drops, timeouts, HTTP 5xx) and unpack errors (a
    truncated transfer surfaces as an unusable tarball); the caller classifies the final failure.
    """
    last: Exception = ValueError("no fetch attempt ran")
    for attempt in range(FETCH_ATTEMPTS):
        if attempt:
            time.sleep(2 ** (attempt - 1))
        try:
            raw = urllib.request.urlopen(  # noqa: S310 – url is the fixed https dl-cdn APKINDEX URL
                url, timeout=60
            ).read()
            return apk_pins.apkindex_text(raw)
        except (OSError, http.client.HTTPException, ValueError) as err:
            last = err
    raise last


def _apkindex_maps(branch: str, arch: str) -> dict[str, str] | None:
    """Merged {pkg: version} for one Alpine branch/arch: both repos, main winning.

    The BINARY index (dl-cdn APKINDEX) is what `apk add` resolves, not the aports APKBUILD source
    branch (a pkgrel commit can outrun the published packages; policy: root KNOWLEDGE.md §apk
    package version policy). Both repos are consulted, so a package that lives only in main is
    checked too; on the rare both-repos overlap main wins (the base images' repositories order).
    A repo fetch that still fails after its bounded retries records a problem and yields None – the
    caller skips that branch/arch's comparisons instead of comparing against a partial merge. Disk-cached per
    (branch, repo, arch) for APKINDEX_TTL so local runs stay snappy while the daily cron sees
    fresh data.
    """
    key = (branch, arch)
    if key in _INDEX_MAPS:
        return _INDEX_MAPS[key]
    maps: list[dict[str, str]] = []
    failed = False
    for repo in apk_pins.APK_REPOS:
        dest = CACHE / f"apkindex-v{branch}-{repo}-{arch}"
        if not dest.is_file() or time.time() - dest.stat().st_mtime > APKINDEX_TTL:
            try:
                index_text = _fetch_index_text(
                    apk_pins.apkindex_url(branch, repo, arch)
                )
            except (OSError, http.client.HTTPException) as err:
                fail(
                    "apk-pins",
                    f"cannot fetch APKINDEX for v{branch}/{repo}/{arch}: {err}",
                )
                failed = True
                continue
            except ValueError as err:
                fail(
                    "apk-pins",
                    f"unusable APKINDEX tarball (v{branch}/{repo}/{arch}): {err}",
                )
                failed = True
                continue
            dest.parent.mkdir(parents=True, exist_ok=True)
            dest.write_text(index_text)
        maps.append(apk_pins.parse_apkindex(dest.read_text()))
    result = None if failed else apk_pins.merge_apkindexes(*maps)
    _INDEX_MAPS[key] = result
    return result


def _strip_jsonc_comments(text: str) -> str:
    """The JSONC text with // and /* */ comments removed, string contents preserved.

    A scanner state machine: inside a string it tracks escapes and the closing quote, so the `//`
    in `https://` URLs and comment-lookalikes in descriptions survive; a `/*` block comment is
    dropped through its closing `*/` (unterminated input drops the remainder). text is the raw
    `.github/renovate.jsonc` content; the result is plain JSON for json.loads.
    """
    out: list[str] = []
    i, n = 0, len(text)
    in_string = False
    escaped = False
    while i < n:
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == "\\":
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
        elif ch == '"':
            in_string = True
            out.append(ch)
            i += 1
        elif ch == "/" and i + 1 < n and text[i + 1] == "/":
            i = text.find("\n", i)
            if i == -1:
                break
        elif ch == "/" and i + 1 < n and text[i + 1] == "*":
            end = text.find("*/", i + 2)
            i = n if end == -1 else end + 2
        else:
            out.append(ch)
            i += 1
    return "".join(out)


def _config_branches(config_text: str) -> tuple[set[str], set[str]]:
    """The Alpine branches pinned in the Renovate config: (versionCompatibility, registryUrls).

    config_text is the raw `.github/renovate.jsonc` content. Both sets are the Alpine-branch-bump
    checklist's config-side edits; empty when absent (only presence-and-mismatch is checked –
    removing a key is a redesign, not drift).
    """
    config = json.loads(_strip_jsonc_comments(config_text))
    compat: set[str] = set()
    urls: set[str] = set()
    for rule in config.get("packageRules", []):
        # The value is a regex whose head carries the branch (`^3\\.24-…` in the file, `^3\.24-…`
        # unescaped): strip the backslashes so the digit.dot.digit head matches.
        value = rule.get("versionCompatibility", "")
        match = re.match(r"\^?(\d+\.\d+)", value.replace("\\", ""))
        if match:
            compat.add(match.group(1))
        for url in rule.get("registryUrls", []):
            match = re.search(r"[?&]branch=v(\d+\.\d+)", url)
            if match:
                urls.add(match.group(1))
    return compat, urls


def _check_renovate_config(app_branches: dict[str, str]) -> None:
    """Cross-check the Renovate config's pinned Alpine branches against the Dockerfiles'.

    app_branches maps app dir to BUILD_FROM branch. A stale config-side branch pin fails silently:
    a versionCompatibility regex left on the old branch matches no tag, so base updates stop with
    no error at all (stale apk registryUrls at least break the next apk PR's build) – the daily cron
    is the net for exactly such silent failures.
    """
    if not app_branches:
        return
    config_path = ROOT / ".github" / "renovate.jsonc"
    if not config_path.is_file():
        fail(
            "apk-pins",
            f"{config_path} is missing – cannot cross-check the pinned Alpine branches",
        )
        return
    compat, urls = _config_branches(config_path.read_text())
    branches = set(app_branches.values())
    if len(branches) > 1:
        listing = ", ".join(
            f"{app}: v{branch}" for app, branch in sorted(app_branches.items())
        )
        fail(
            "apk-pins",
            f"apps sit on different Alpine branches ({listing}) – the Renovate config pins one "
            "branch for all of them; reconcile the Dockerfiles or split the config",
        )
        return
    branch = branches.pop()
    if compat and branch not in compat:
        pinned = ", v".join(sorted(compat))
        fail(
            "apk-pins",
            f"renovate.jsonc versionCompatibility pins branch(es) v{pinned} but the Dockerfiles' "
            f"BUILD_FROM defaults pin v{branch} – the regex matches no tag and base updates stop "
            'silently; update the regex with the branch bump (root KNOWLEDGE.md §"Base image '
            'version policy")',
        )
    if urls and branch not in urls:
        pinned = ", v".join(sorted(urls))
        fail(
            "apk-pins",
            f"renovate.jsonc apk registryUrls pin branch(es) v{pinned} but the Dockerfiles' "
            f"BUILD_FROM defaults pin v{branch} – apk update PRs would propose stale versions; "
            'update the registryUrls with the branch bump (root KNOWLEDGE.md §"Base image '
            'version policy")',
        )


def main() -> int:
    """Check every app's pinned apk versions against the Alpine indexes; exits nonzero on drift."""
    app_branches: dict[str, str] = {}
    for app in find_apps():
        dockerfile = ROOT / app / "Dockerfile"
        if not dockerfile.is_file():
            continue
        text = dockerfile.read_text()
        branch = apk_pins.build_branch(text)
        if not branch:
            continue
        app_branches[app] = branch
        config = ROOT / app / "config.yaml"
        if not config.is_file():
            config = ROOT / app / "config.yml"
        ha_arches = apk_pins.app_arches(config.read_text()) if config.is_file() else []
        if not ha_arches:
            # `arch:` is required by the supervisor app schema (validate:apps gates it) – a
            # missing list means a malformed config, so fail loudly instead of silently
            # skipping the app's pins.
            fail(
                app,
                "cannot derive the arch list from config.yaml/yml – unknown which "
                "Alpine indexes to compare",
            )
            continue
        pins = apk_pins.parse_pins(text)
        if not pins:
            continue

        for ha_arch in ha_arches:
            arch = apk_pins.alpine_arch(ha_arch)
            index = _apkindex_maps(branch, arch)
            if index is None:
                continue
            for pkg, pin in pins.items():
                ver = index.get(pkg)
                if ver is not None and ver != pin:
                    drift(
                        app,
                        f"pinned apk {pkg}={pin} differs from the Alpine "
                        f"v{branch} {arch} index ({ver})",
                    )

    _check_renovate_config(app_branches)

    if drifts or problems:
        if drifts:
            print("\nAPK PIN DRIFT:")
            for d in drifts:
                print(f"  {d}")
            print(
                "\nFix each drift: bump the pin and the app's config.yaml version "
                "+ changelog (one release per package version – the index serves "
                "only the current version, a stale pin breaks the build)."
            )
        if problems:
            print("\nAPK PIN CHECK PROBLEMS:")
            for p in problems:
                print(f"  {p}")
        return 1
    print("validate:apk-pins OK")
    return 0


if __name__ == "__main__":
    sys.exit(main())
