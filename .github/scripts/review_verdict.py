#!/usr/bin/env python3
"""Helpers for the AI supply-chain review workflow.

Used by `.github/workflows/action-bump-review.yaml`. `classify` diffs two
revisions' `.github/workflows/actions.lock` dependency entries into review
entries. `extract` recovers the reviewer's JSON verdict object from its raw
CLI output – failing closed: any output that does not match the verdict
contract becomes an `unparsable` verdict, which the workflow treats as
risky. `render` turns a verdict JSON into the Markdown section posted on
the pull request.
"""

from __future__ import annotations

import json
import re
import sys
from pathlib import Path

VALID_VERDICTS = ("clean", "risky")
SHA1 = re.compile(r"^[0-9a-f]{40}$")


def extract(raw_path: str, out_path: str) -> None:
    """Recover the verdict JSON object from raw reviewer output.

    Scans the output for JSON objects whose `verdict` field matches the
    contract and proceeds only when exactly one is found; anything else – no
    match, or an echoed verdict object alongside the real one – writes an
    `unparsable` verdict instead, which the workflow classifies as risky, so
    a malformed or steered reviewer reply can never count as a pass.
    """
    raw = Path(raw_path).read_text(encoding="utf-8", errors="replace")
    decoder = json.JSONDecoder()
    matches: list[dict[str, object]] = []
    start = 0
    while True:
        brace = raw.find("{", start)
        if brace < 0:
            break
        try:
            obj, end = decoder.raw_decode(raw, brace)
        except ValueError:
            start = brace + 1
            continue
        if isinstance(obj, dict) and obj.get("verdict") in VALID_VERDICTS:
            matches.append(obj)
        start = end if end > brace else brace + 1
    if len(matches) == 1:
        found: dict[str, object] = matches[0]
    else:
        summary = (
            f"Reviewer output contained {len(matches)} verdict JSON objects (exactly"
            " one expected) – treated as risky (fail closed)."
            if matches
            else "Reviewer output did not parse as the JSON verdict contract "
            "– treated as risky (fail closed)."
        )
        found = {
            "verdict": "unparsable",
            "confidence": 0,
            "summary": summary,
            "findings": [],
        }
    Path(out_path).write_text(json.dumps(found), encoding="utf-8")


def classify(old_path: str, new_path: str, out_path: str) -> None:
    """Classify lockfile entry changes between two revisions into entries.

    Reads `key<TAB>ref<TAB>commit<TAB>class` rows collected from each
    revision's `.github/workflows/actions.lock` (the commit already stripped
    of its `sha1-` prefix; class is `direct` when the lockfile's workflows
    section lists the key, else `transitive`) and emits one JSON line per
    change (keys `etype`, `slug`, `old`, `new`), grouped per slug (the
    key's `owner/repo` part – one slug may hold several entries, e.g. a
    direct tag key plus a digest-keyed transitive entry): entries whose
    commit and class match on both sides are unchanged, and count as
    `repointed` when their ref set moved; leftover entries pair up by ref
    within their class (`repointed` – a same-ref commit move is a tag
    repointed without a release, never a Renovate version bump, which moves
    ref and commit together), and single leftovers per class become `review`
    rows whose commits feed the upstream compare while any other leftover
    count becomes `added`/`removed`; a commit that is not a full 40-hex
    SHA-1 is `malformed` and never pairs. Identical rows deduplicate.
    """

    def load(path: str) -> dict[str, list[tuple[str, str, str]]]:
        entries: dict[str, list[tuple[str, str, str]]] = {}
        for line in Path(path).read_text(encoding="utf-8").splitlines():
            if not line:
                continue
            key, ref, commit, cls = line.split("\t", 3)
            slug = key.partition("@")[0]
            entries.setdefault(slug, []).append((ref, commit, cls))
        return entries

    old, new = load(old_path), load(new_path)
    rows: list[tuple[str, str, str, str]] = []
    for slug in sorted(set(old) | set(new)):
        o_list, n_list = old.get(slug, []), new.get(slug, [])
        # Malformed commits fail closed and never pair.
        for _ref, commit, _cls in o_list:
            if not SHA1.fullmatch(commit):
                rows.append(("malformed", slug, commit, "-"))
        for _ref, commit, _cls in n_list:
            if not SHA1.fullmatch(commit):
                rows.append(("malformed", slug, "-", commit))
        o_good = [e for e in o_list if SHA1.fullmatch(e[1])]
        n_good = [e for e in n_list if SHA1.fullmatch(e[1])]
        o_by_id: dict[tuple[str, str], set[str]] = {}
        n_by_id: dict[tuple[str, str], set[str]] = {}
        for ref, commit, cls in o_good:
            o_by_id.setdefault((commit, cls), set()).add(ref)
        for ref, commit, cls in n_good:
            n_by_id.setdefault((commit, cls), set()).add(ref)
        # Same commit and class on both sides: only a moved ref can differ.
        for ident in sorted(set(o_by_id) & set(n_by_id)):
            if o_by_id[ident] != n_by_id[ident]:
                rows.append(("repointed", slug, ident[0], ident[0]))
        o_left = [e for e in o_good if (e[1], e[2]) not in n_by_id]
        n_left = [e for e in n_good if (e[1], e[2]) not in o_by_id]
        # Leftovers pair by ref within their class.
        open_n = set(range(len(n_left)))
        paired_o: list[int] = []
        for i, oe in enumerate(o_left):
            j = next(
                (k for k in open_n if n_left[k][0] == oe[0] and n_left[k][2] == oe[2]),
                None,
            )
            if j is not None:
                rows.append(("repointed", slug, oe[1], n_left[j][1]))
                paired_o.append(i)
                open_n.discard(j)
        o_rest = [e for i, e in enumerate(o_left) if i not in paired_o]
        n_rest = [n_left[k] for k in sorted(open_n)]
        o_by_cls: dict[str, list[tuple[str, str, str]]] = {}
        n_by_cls: dict[str, list[tuple[str, str, str]]] = {}
        for entry in o_rest:
            o_by_cls.setdefault(entry[2], []).append(entry)
        for entry in n_rest:
            n_by_cls.setdefault(entry[2], []).append(entry)
        for cls in sorted(set(o_by_cls) | set(n_by_cls)):
            oo, nn = o_by_cls.get(cls, []), n_by_cls.get(cls, [])
            if len(oo) == 1 and len(nn) == 1:
                rows.append(("review", slug, oo[0][1], nn[0][1]))
            else:
                for _ref, commit, _cls in oo:
                    rows.append(("removed", slug, commit, "-"))
                for _ref, commit, _cls in nn:
                    rows.append(("added", slug, "-", commit))
    deduped = list(dict.fromkeys(rows))
    Path(out_path).write_text(
        "".join(
            json.dumps({"etype": etype, "slug": slug, "old": old, "new": new}) + "\n"
            for etype, slug, old, new in deduped
        ),
        encoding="utf-8",
    )


def render(
    verdict_path: str,
    idx: str,
    slug: str,
    old: str,
    new: str,
    mark: str,
    out_path: str,
) -> None:
    """Render one verdict as the Markdown section for the PR comment."""
    verdict: dict[str, object] = json.loads(
        Path(verdict_path).read_text(encoding="utf-8")
    )
    findings = verdict.get("findings", [])
    lines = [
        f"### {idx}. `{slug}`",
        "",
        f"- Refs: `{old}` → `{new}`",
        f"- Verdict: **{mark}** (confidence {verdict.get('confidence', '?')})",
        "",
        str(verdict.get("summary", "")),
        "",
    ]
    if isinstance(findings, list):
        for finding in findings:
            if not isinstance(finding, dict):
                continue
            item: dict[str, object] = finding
            # Backticks inside evidence would break the enclosing code span.
            evidence = str(item.get("evidence", "")).replace("`", "'")
            lines.append(
                f"- **{item.get('severity', '?')}** – {item.get('title', '?')}"
            )
            lines.append(f"  - Why: {item.get('why', '')}")
            lines.append(f"  - Evidence: `{evidence}`")
    Path(out_path).write_text("\n".join(lines) + "\n", encoding="utf-8")


def main() -> None:
    """Dispatch on argv[1]: `classify`, `extract` or `render`."""
    args = sys.argv[1:]
    if len(args) == 4 and args[0] == "classify":
        classify(args[1], args[2], args[3])
    elif len(args) == 3 and args[0] == "extract":
        extract(args[1], args[2])
    elif len(args) == 8 and args[0] == "render":
        render(*args[1:])
    else:
        print(
            "usage: review_verdict.py classify OLD OUT | extract RAW OUT | "
            "render VERDICT IDX SLUG OLD NEW MARK OUT",
            file=sys.stderr,
        )
        sys.exit(2)


if __name__ == "__main__":
    main()
