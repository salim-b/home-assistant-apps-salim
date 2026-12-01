# AGENTS.md

Instructions for coding agents working on this repository. Human-relevant information lives elsewhere – see the
placement rule below.

## What this repository is

A [Home Assistant app repository](https://contributors.home-assistant.io/apps/) (formerly "add-ons"): each app is a
subdirectory with a `config.yaml`, `Dockerfile`, `.dockerignore`, `rootfs/`, docs, translations, and its own `TODO.md` /
`KNOWLEDGE.md`. Currently contains:

- `nfs-server` – an NFSv4 server app running the NFS server in the host kernel via the HAOS kernel module.
- `hd-idle` – spins down idle USB/SATA hard disk drives via the Alpine `hd-idle` package (CLI-only configuration).
- `hickory-dns` – a DNS server that forwards to user-configured encrypted upstream resolvers (DoT/DoH/DoQ) with DNSSEC
  validation, wrapping the Alpine `hickory-dns` package (generated `named.toml` configuration).

All apps' architecture and gotchas are non-obvious: consult their runtime skills (§"Skills") before touching their
runtime code.

## Information placement rule

Never duplicate information across files. Place it where it belongs and reference it from everywhere else:

- `README.md` – human users: what the repo is and how to install the apps; human developers: development getting-started
  (§"Development").
- `KNOWLEDGE.md` (repo root) – cross-app technical **facts** (supervisor behaviors, AppArmor mechanics, base-image shell
  gotchas, apk policy). Skills and code comments cite its sections by exact name – keep section names stable.
- `.agents/skills/<name>/` – **procedures** for coding agents (how to do things), in the
  [agentskills.io](https://agentskills.io/specification) format (`SKILL.md` with YAML frontmatter; optional `scripts/`,
  `references/`, `assets/`). Skills cite facts from the knowledge files by section (`§"..."`), never restate them.
  Eleven of these skills are vendored from entireio/skills, upstream-verbatim except the mechanical post-sync `entire-`
  renaming (which also re-renders the rewritten frontmatter), and must be treated read-only; refresh mechanics in root
  `KNOWLEDGE.md` §"Vendored agent skills".
- `<app>/KNOWLEDGE.md` – app-specific cross-session facts (same discipline as the root file). Write a new entry whenever
  you learn something non-obvious about *this app* that outlives the current change; repository-wide facts go to the
  root `KNOWLEDGE.md` instead.
- `<app>/DOCS.md` – end-user documentation (shown in the HA UI). Must not duplicate the option field descriptions from
  `translations/en.yaml` – point at the UI instead.
- `<app>/CHANGELOG.md` – user-visible changes per version.
- `TODO.md` (repo root) and `<app>/TODO.md` – open work items only (cross-app vs. app-specific). Resolved items are
  deleted, not archived: Git history is the record.
- Code and config comments – reduce to a minimum; purpose plus pointer (`# See <app>/KNOWLEDGE.md §…`,
  `# see .agents/skills/<skill>…`); parsimony rules below.
- `AGENTS.md` (this file) – agent process and placement rule. No facts, no procedures, no task usage.
- `entire brain` durable memories – session-derived knowledge that must not live in the files above (provenance,
  why-decisions, rejected approaches, session-linked gotchas); policy in §"Entire brain memory policy".

### Prose parsimony

Applies to comments and documentation alike:

- No "episodic" content – references to past states of the code, working history ("this used to…", "we switched from X
  to Y"), or anything of little future relevance. Git history is the record of what was; prose describes what is.
- A comment is an exception, not the default: write one only if the code cannot say it itself (naming, structure).
- If the information matters beyond a single file, put it in its canonical home (placement rule above) and leave only a
  pointer in the comment. Inline comments (invariants whose loss would cause misbehavior) must not restate anything
  recorded elsewhere: every significant piece of information has exactly one home.

### Prose typography

In prose – Markdown text, comments, user-facing strings, commit messages – dash punctuation (Gedankenstrich) is the
spaced en dash (` – `), never a bare hyphen; numeric ranges take an unspaced en dash (`3–5`). Compound modifiers
(`drive-PM`, `opt-out`), code, keys, and flags keep the plain hyphen; the em dash is not part of this style. Full
Unicode expressiveness is welcome in all prose – use the characters that fit the content (except in a file that must
remain ASCII-only; none so far – Markdown, YAML, and task/service scripts all tolerate UTF-8). Emojis are the exception,
not the rule: only use them deliberately, where they genuinely add value. Apply this to prose you write or rewrite; do
not sweep untouched files unprompted.

## Entire brain memory policy

`entire brain` is the agent-facing memory layer over the repo docs (usage: `.entire/agent-guide.md`). Docs stay
canonical for anything humans must audit; the brain additionally indexes the docs themselves (`doc:` items), so a fact
that only restates a doc section is noise, not knowledge.

- Facts carry only what the prose-parsimony rule excludes from docs: provenance, why-decisions, rejected approaches,
  session-linked gotchas – plus a pointer (`see <app>/KNOWLEDGE.md §…`) when a fact elaborates a doc section. Content vs
  provenance: retract a fact whose only value is restating a doc; keep it and add the pointer when its value is the
  session link.
- Standing rules and preferences are recorded as authored facts (`entire brain remember`); session-derived lessons come
  from `distill`. Before `remember`, check for an existing fact or doc section – prefer retracting a restatement over
  accumulating one.
- Facts must be device-generic: never personal setup details (hostnames, IPs, drive labels, topology).
- Human review surfaces: `entire brain memories files|outline|tree` (Markdown export, hierarchy), `dash`, `verify`,
  `vitality`.
- In environments without the brain watcher, run `entire brain memories sync` after any memory-changing work:
  `entire brain remember` (top-level), `entire brain memories retract <id>` and `entire brain memories gc` (both nested
  under `memories` – there are no top-level `retract`/`gc` subcommands).

## Skills

Load a skill's full text from `.agents/skills/<name>/SKILL.md` before doing the kind of work it covers. Each skill's
frontmatter `description:` is the single source of truth for what it is and when to consult it – coding agents index
that directory automatically.

## Environment setup

Same as for human developers – repository [`README.md`](./README.md) §"Development"; `docker` is additionally needed for
the build/lab/device tasks. For interactive supervisor-integrated testing use the devcontainer (`.devcontainer.json`),
not the lab.

## Commands

Task usage is not documented here: `mise run <task> --help` is the authoritative usage for every task;
`mise tasks ls --local` lists the tasks (the `--local` flag excludes your global mise tasks); worked examples of the
common ones are in repository [`README.md`](./README.md) §"Development". The discipline – always `mise run check` before
finishing a change, lab-boot every runtime-affecting change – lives in skill `ha-app-workflow`.

## GitHub access

Use the [`gh` CLI](https://cli.github.com/) for all GitHub interactions – issues, pull requests, checks and workflow
runs, releases, and raw REST/GraphQL calls via `gh api` – instead of hand-rolled `curl` against api.github.com: `gh`
sends configured credentials, which carry a far higher rate limit than unauthenticated requests ([rate
limits](https://docs.github.com/en/rest/using-the-rest-api/rate-limits-for-the-rest-api)).

`gh` itself is provisioned via mise ([`mise.toml`](./mise.toml) `[tools]`), so it is available after the environment
setup above. It needs a token: verify with `gh auth status`; if it is missing or unauthenticated, ask the user to run
`gh auth login` or to export `GH_TOKEN` – do not attempt an interactive login yourself. Never guess subcommands or
flags: `gh help` and `gh <command> --help` are authoritative, as is the [command
manual](https://cli.github.com/manual/).

## Workflow rules

Skill `ha-app-workflow` – load it before making any change. It owns the non-negotiables: `agent-<topic>` branches,
Conventional Commits with the `Assisted-by` trailer, final newlines, version bump + changelog for device-visible app
changes, CI-as-source-of-truth, device-SSH access policy, and citations for version-sensitive facts.

<!-- entire-agent:begin -->
Read .entire/agent-guide.md for this repository's workflow, source inspection, and verification guidance.
@.entire/agent-guide.md
<!-- entire-agent:end -->
