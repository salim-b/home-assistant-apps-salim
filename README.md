# Salim B's Home Assistant apps

This repository holds [@salim-b](https://github.com/salim-b)'s [Home Assistant
apps](https://www.home-assistant.io/getting-started/concepts-terminology/#apps).

[![Open your Home Assistant instance and show the <kbd>Add app repository?</kbd> dialog with Salim B's repository URL
pre-filled.](https://my.home-assistant.io/badges/supervisor_add_addon_repository.svg)](https://my.home-assistant.io/redirect/supervisor_add_addon_repository/?repository_url=https%3A%2F%2Fgithub.com%2Fsalim-b%2Fhome-assistant-apps-salim)

## Apps

### [NFS Server](./nfs-server)

![Supports aarch64 Architecture][aarch64-shield] ![Supports amd64 Architecture][amd64-shield]

Turn your Home Assistant instance into a [Network File System (NFS)](https://en.wikipedia.org/wiki/Network_File_System)
server.

### [hd-idle](./hd-idle)

![Supports aarch64 Architecture][aarch64-shield] ![Supports amd64 Architecture][amd64-shield]

Spins down idle USB and SATA hard disk drives automatically.

### [Hickory DNS](./hickory-dns)

![Supports aarch64 Architecture][aarch64-shield] ![Supports amd64 Architecture][amd64-shield]

Turn your Home Assistant instance into a secure DNS server with encrypted upstream resolution and DNSSEC validation.

## Development

The structure of all apps in this repository follows Home Assistant's [best
practices](https://contributors.home-assistant.io/apps/) as far as possible.

Non-obvious development knowledge lives in [`KNOWLEDGE.md`](./KNOWLEDGE.md) (repository-wide: supervisor behaviors,
AppArmor, base-image gotchas, testing) and in each app's own `KNOWLEDGE.md`; step-by-step procedures live in the skills
under [`.agents/skills/`](./.agents/skills). Cross-session agent memory lives in
[`entire brain`](https://github.com/entireio/entire-brain/blob/main/docs/reference.md) – its policy and how it relates
to these docs are in [`AGENTS.md` §"Entire brain memory policy"](./AGENTS.md#entire-brain-memory-policy).

### Setup

We use [mise](https://mise.jdx.dev/) as tool and environment manager and task runner, and [hk](https://hk.jdx.dev/) as
the lint gate: the pre-commit hook and the `lint` and `check` tasks run through it (config in `hk.pkl`).

To bootstrap the pinned toolchain:

```sh
mise trust               # first use: mise config files are untrusted until then
mise install --locked    # pinned tools from mise.toml/mise.lock
```

`docker` is additionally required for the `build`, `test:lab`, `deploy:local`/`deploy:registry` and `test:live` tasks.

Edited files are auto-formatted between prompts: a [`watch_files`
hook](https://mise.jdx.dev/hooks.html#watch-files-hook) runs `hk fix` on the files you touch whenever a mise-activated
shell redisplays its prompt, so `mise run fmt` is rarely needed by hand.

### Secrets

Secrets for maintainer tasks live in the OS keychain, managed by [fnox](https://fnox.jdx.dev/):
[`.fnox.toml`](./.fnox.toml) commits only names – the keychain provider, the secret references and the `fnox push`
target that syncs the values into this repo's GitHub Actions secrets (one-way: GitHub never returns them, so a rotated
key means one `fnox push`). One-time local setup:

```sh
fnox set OPENROUTER_API_KEY   # stores the value in the OS keychain (needs a desktop keyring / Secret Service)
fnox set KEENABLE_API_KEY
fnox set HAOS_APPS_COMMITTER_CLIENT_ID
fnox set HAOS_APPS_COMMITTER_PRIVATE_KEY --from-file path/to/haos-apps-committer.private-key.pem
fnox push                     # syncs the repo secrets (needs a token with Secrets write permission)
```

The `HAOS_APPS_COMMITTER_*` values come from the private `haos-apps-committer` GitHub App settings (Client ID and a
generated private key); the app needs the `Contents: Read and write` repository permission and must be installed on this
repository (facts and ruleset bypass: [`KNOWLEDGE.md` §"CI: Branch protection and platform-native
automerge"](./KNOWLEDGE.md#ci-branch-protection-and-platform-native-automerge)). Piped stdin trims surrounding
whitespace and the interactive prompt is single-line, so store multi-line values such as the app private key verbatim
with `--from-file` – a PEM key requires its line breaks.

Values never reach the interactive shell: mise grants each secret only to the tasks that declare it
(`#MISE secrets = [...]` in the task header), and fnox's own shell integration stays off (`env = "exec"` in
`.fnox.toml`). CI keeps reading the GitHub secrets directly. To use a different provider instead, rebind the secret in a
git-ignored `.fnox.local.toml`.

### Common tasks

`mise run <task> --help` provides the full, current usage instructions for any task; `mise tasks ls --local` lists them.
The most common ones:

```sh
# check and validate files (the same lint/validate gate CI runs)
mise run check

# test app in a containerized lab
mise run test:lab nfs-server

# deploy app to HAOS device (installed as a local app)
mise run deploy:local nfs-server root@homeassistant.local

# switch a device from the locally installed app to the published registry version,
# migrating app options
mise run deploy:registry hd-idle root@homeassistant.local --config migrate

# apply a JSON options file to the installed app on the device
# (schema-filtered, previous options backed up; see `mise run apply-options --help`)
mise run apply-options hd-idle root@homeassistant.local options.json

# get app logs from HAOS device (`--follow` continuously prints new log entries until
# you abort; app slug is `local_<config.yaml slug>`)
ssh root@homeassistant.local 'ha apps logs --follow local_nfs-server'

# review new HA contributors blog posts ('apps' category; no-op without news,
# `--dry-run` for a diff-only pass)
mise run watch-blog
```

### Testing on a device

`mise run test:live` deploys the app to a real HAOS device as a [local
app](https://contributors.home-assistant.io/apps/first-app/#1-get-access-to-the-local-apps-folder) (like `deploy:local`,
forwarding `--replace`) and then runs an end-to-end test against it – for the `nfs-server` app, this includes an NFS
client roundtrip against the running app. With `--test-options`, the repo's test options are applied for the run only,
with the device app's own options backed up and restored automatically. When the run ends, the device's pre-test state
is restored automatically: a replaced repository-installed copy is reinstalled from the app registry with its original
options and install attributes (the store's *latest* version – the supervisor cannot install specific versions), a local
copy is kept at the deployed dev version with its original configuration, and an app that was not installed before is
removed completely. Pass `--keep` to skip that restore and keep the dev version deployed (revert later with
`mise run deploy:restore <app> <host>`):

```sh
# plain: tests the device app's currently configured shares
mise run test:live nfs-server root@homeassistant.local

# with the repo's test options applied for the run (a minimal set exercising
# the whole export surface: default share, read-only share, /media share,
# nested path, second client network)
mise run test:live nfs-server root@homeassistant.local --test-options
```

Deploy-task mechanics that are not visible in `--help` – why the device-side app config's `image:` key gets commented
out, and what happens when the app is also installed from the app repository – are documented in [`KNOWLEDGE.md`
§"Deploy tasks: local builds and store-copy
conflicts"](KNOWLEDGE.md#deploy-tasks-local-builds-and-store-copy-conflicts).

## CI

A push to `main` that changes an app's monitored files (or either Builder workflow) runs the
[Builder](./.github/workflows/builder.yaml) workflow, which builds each app whose relevant files changed and publishes
its container images to GHCR via the [Build app](./.github/workflows/build-app.yaml) workflow: per-arch images (e.g.
`ghcr.io/salim-b/amd64-app-nfs-server`) plus a multi-arch manifest (e.g. `ghcr.io/salim-b/app-nfs-server`), tagged with
the app's `version` and `latest`. Each app's `image:` key in `config.yaml` is the generic manifest name – the Builder
derives the per-arch image names (`{arch}-app-<slug>`) from it and the app's `arch:` list, so the key needs no per-arch
maintenance. Pull requests only build without publishing.

[aarch64-shield]: https://img.shields.io/badge/aarch64-yes-green.svg
[amd64-shield]: https://img.shields.io/badge/amd64-yes-green.svg
