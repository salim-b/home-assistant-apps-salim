#!/usr/bin/env python3
"""Point-release lookup for ghcr.io/home-assistant/base – manifest digest to dated release tag.

The dep-bump changelog job uses it to name a base-image digest repoint after the point release it
carries: a Renovate digest-only PR shows digest short forms only, but the registry persists the
dated tags (`3.24-2026.11.1`) beside the repointed bare branch tag, so a digest resolves to the
release that carried it by comparing manifest digests (tag landscape: root KNOWLEDGE.md §"Base
image version policy"). Anonymous pull-token flow, stdlib only; one token and one tags listing per
resolution call.
"""

from __future__ import annotations

import http.client
import json
import re
import urllib.request

# ghcr.io/<REPO> – the Renovate base rule's matchPackageNames minus the registry host.
REPO = "home-assistant/base"
REGISTRY = "https://ghcr.io"

# Manifest type negotiation: without an Accept header some registries serve no Docker-Content-Digest.
_ACCEPT = (
    "application/vnd.oci.image.index.v1+json, "
    "application/vnd.docker.distribution.manifest.list.v2+json, "
    "application/vnd.oci.image.manifest.v1+json, "
    "application/vnd.docker.distribution.manifest.v2+json"
)


def short(digest: str) -> str:
    """The digest's short form (`sha256:<first 7 hex chars>`) – the changelog fallback display."""
    algo, _, hexdigest = digest.partition(":")
    return f"{algo}:{hexdigest[:7]}"


def _token() -> str:
    """An anonymous pull token for the base image repository."""
    url = f"{REGISTRY}/token?scope=repository:{REPO}:pull"
    with urllib.request.urlopen(url, timeout=60) as resp:  # noqa: S310 – fixed https ghcr URL
        return str(json.load(resp)["token"])


def _tags(token: str) -> list[str]:
    """All tags of the repository, following ghcr's Link-header pagination."""
    tags: list[str] = []
    path: str | None = f"/v2/{REPO}/tags/list?n=1000"
    while path:
        req = urllib.request.Request(  # noqa: S310 – fixed https ghcr URL
            f"{REGISTRY}{path}", headers={"Authorization": f"Bearer {token}"}
        )
        with urllib.request.urlopen(req, timeout=60) as resp:  # noqa: S310 – fixed https ghcr URL
            tags.extend(json.load(resp).get("tags") or [])
            link = resp.headers.get("Link")
        path = None
        if link and 'rel="next"' in link:
            path = link[link.index("<") + 1 : link.index(">")]
            if path.startswith("http"):
                path = path[len(REGISTRY) :]
    return tags


def _digest(token: str, tag: str) -> str | None:
    """The manifest digest tag currently points at, None when the lookup fails."""
    req = urllib.request.Request(  # noqa: S310 – fixed https ghcr URL
        f"{REGISTRY}/v2/{REPO}/manifests/{tag}",
        method="HEAD",
        headers={"Authorization": f"Bearer {token}", "Accept": _ACCEPT},
    )
    try:
        with urllib.request.urlopen(req, timeout=60) as resp:  # noqa: S310 – fixed https ghcr URL
            return resp.headers.get("Docker-Content-Digest")
    except (OSError, http.client.HTTPException):
        return None


def _dated_key(tag: str) -> tuple[int, ...]:
    """The parsed (year, month, hotfix) of a dated tag – numeric, so hotfix 10 sorts after 9."""
    return tuple(int(part) for part in tag.split("-", 1)[1].split("."))


def resolve_point_release(branch: str, digests: list[str]) -> dict[str, str]:
    """Map each resolvable digest to the newest dated point-release tag that carries it.

    branch is the bare Alpine branch tag the Dockerfiles pin (`3.24`); only that branch's dated
    tags (``<branch>-<date>``) are candidates, newest first. Unresolvable digests are absent from
    the result – callers fall back to short().
    """
    wanted = set(digests)
    token = _token()
    dated = sorted(
        (
            tag
            for tag in _tags(token)
            if re.fullmatch(rf"{re.escape(branch)}-\d+\.\d+\.\d+", tag)
        ),
        key=_dated_key,
        reverse=True,
    )
    result: dict[str, str] = {}
    for tag in dated:
        digest = _digest(token, tag)
        if digest in wanted and digest not in result:
            result[digest] = tag
        if len(result) == len(wanted):
            break
    return result
