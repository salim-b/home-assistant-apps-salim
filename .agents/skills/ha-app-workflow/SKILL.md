---
name: ha-app-workflow
description: Change and release discipline for this Home Assistant apps repository – branching, Conventional Commits,
  lint gates, the single-version-per-branch release rule with changelogs, CI-as-source-of-truth, device-access policy,
  and the version-sensitive-facts rule. Use before making any change, commit, or release in this repo.
---

# Change and release workflow

## Before starting

- Check the current branch first (`git status`): **Always work on a branch named `agent-<topic>`**, create one if needed
  (based off of `main`, i.e. `git switch -c agent-<topic> main`).
- If work belongs on a branch but a stray commit already landed on `main`: move it
  (`git switch -c agent-…; git branch -f main <upstream-tip>`) and disclose it to the user.
- Never stage unrelated WIP: check `git status` before staging and add files explicitly.

## Commits

- Conventional Commits (`build`, `chore`, `ci`, `docs`, `feat`, `fix`, `perf`, `refactor`, `revert`, `style`, `test`);
  scope app changes (`fix(nfs-server): …`); one commit per logical unit.
- Final trailer line: `Assisted-by: Goose:<model-slug>` – the model name without provider prefix, e.g.
  `Assisted-by: Goose:glm-5.3-flash`.
- The commit-msg hook enforces the format; escape hatch `HK=0 git commit`.

## Before finishing a change

Run `mise run check` – lint plus validate; it is the same gate CI runs. Lint-stack details and scoped checking: skill
`ha-app-tooling`. Task usage: `mise run check --help`.

## App releases

- A working branch starting from `main` bumps `version` in `config.yaml` to a **single** next version (major, minor or
  patch by semantic versioning): the branch ships one version, not one per commit, and continuously expands that
  version's `CHANGELOG.md` entry until it lands on `main`.
- Transitory extra versions within the branch are fine where testing demands one (AppArmor profile changes are only
  re-applied on app *update*, never on rebuild; root `KNOWLEDGE.md` §"AppArmor: mediation and profile mechanics") –
  squash them back into the single version (config plus one merged changelog entry) before merging.
- CI enforces the rule: `.github/workflows/version-guard.yaml` fails when device-visible app files (`rootfs/`,
  `Dockerfile`, `config.yaml`, `apparmor.txt`, `translations/`) changed without a version bump – the Supervisor's update
  model makes a no-bump change a silent no-op that only repoints an already-published version tag. Exception: if the
  base version's GHCR tag was never published (its release's build/publish failed), the guard probes GHCR and passes –
  reusing the version then repoints nothing; unprovable fails closed. Changes to docs-only files (README, DOCS,
  CHANGELOG, KNOWLEDGE, TODO, `.agents/`), the per-app `.dockerignore` (it shapes the build context but never changes
  the image the device receives), and repo tooling do not require a version bump.

## CI/CD is the source of truth for what gets published

- Pushes to `main` build and publish images (`.github/workflows/builder.yaml`). If CI fails, fix the repo, not CI config
  – unless the CI config itself is wrong.
- Builder caveats: the init job reads its changed paths from the checkout's git history
  (`.github/scripts/changed_files.py`), so it needs `fetch-depth: 0` – without it the pull request merge base is missing
  and the job fails. A push whose previous tip is unavailable (first push, force push) falls back to every tracked path
  and rebuilds every app.
- The app `Dockerfile` must not pull from Docker Hub at build time (rule and rationale: skill `ha-app-scaffolding`).
- The lint workflow runs frenck's app linter natively (pinned source plus pypi requirements), not via its Docker action
  (its Docker Hub-hosted builds proved unreliable).
- In `.github/workflows/`, match GitHub users and bots by immutable user id, never by `login` (root `KNOWLEDGE.md`
  §"GitHub Actions: user identity matching").

## Device access

Testing against the real HA device over SSH only on explicit user request; otherwise hand the user exact commands to
run. On-device procedures: skill `ha-app-device-testing`.

## Version-sensitive facts

Supervisor schemas, s6-overlay layout, HAOS kernel configs and HA docs change frequently. Wherever such facts are
written down (`KNOWLEDGE.md`, comments, skills), cite the source (URL plus version/ref). Before relying on them for new
work, re-verify against the latest docs/source. Source reads are stamped `verified at <ref> (<date>)`, on-device checks
`device-verified <date>`.

## Design change proposals

When a fix reveals a design issue, diagnose hands-on first (strace, packet captures, a reproduction lab), then explain
root cause, options and trade-offs to the user before rewriting.

## Text files

Every text file ends with a final newline (the lint gate enforces it).
