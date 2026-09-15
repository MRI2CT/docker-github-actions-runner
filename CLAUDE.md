# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

A Docker image that runs a [self-hosted GitHub Actions runner](https://docs.github.com/en/actions/hosting-your-own-runners). There is no application code — the project is entirely shell scripts, Dockerfiles, and CI. This is a fork of `myoung34/docker-github-actions-runner` with a self-contained "Komodo / local" deployment path added for MRI2CT proof runs (see `compose.yaml`, `.env.example`, and the Komodo sections of `README.md`).

## Build architecture

The image is split into two layers so that heavy OS/tool installation is cached separately from the fast-changing runner layer:

- **`Dockerfile.base`** → builds `github-runner-base`. Runs `build/install_base.sh`, which installs the OS packages and CLI tools. Rebuilt nightly and when `Dockerfile.base` / `goss*` change (`.github/workflows/base.yml`).
- **`Dockerfile`** → builds the final `github-runner` image `FROM` the base. Downloads and installs the GitHub Actions runner binary via `install_actions.sh`, then copies in the entrypoint and token scripts. Rebuilt nightly and on master merges (`.github/workflows/deploy.yml`).

**Multi-OS builds work by rewriting the `FROM` line with `sed`.** The Dockerfiles are committed with `FROM ubuntu:focal`, but CI produces jammy/focal/noble/bookworm/trixie variants by `sed`-replacing `FROM` before building. Do not assume the committed base is the only target — any change to `install_base.sh` or the tool installers must work across all of Ubuntu focal/jammy/noble and Debian bookworm/trixie, amd64 and arm64. OS-specific logic branches on `VERSION_CODENAME` / `$ID` (see `build/sources.sh`).

The `Dockerfile` is also **self-contained**: it can build directly from `ubuntu:focal` without a prebuilt base (used by the local/compose path), and CI's `test.yml` concatenates `Dockerfile.base` + `Dockerfile` into one file to build PRs from scratch.

### Package installation (data-driven)

`build/config.json` is the source of truth for what gets installed and for the `runner` user's uid/gid/docker-gid. Each entry has a `source` of either `apt` or `script`:

- `apt` packages are installed directly via `apt-get`.
- `script` packages dispatch to a bash function named `install_<package>` in `build/tools.sh` (e.g. `install_aws-cli`, `install_docker`). `build/config.sh` provides the jq helpers that read `config.json`; `install_tools()` in `tools.sh` loops over `script_packages` and calls the matching function, erroring if none exists.

To add a tool: add it to `config.json`, and if it's a `script` package, add a matching `install_<name>` function in `tools.sh`.

`build/sources.sh` configures third-party apt repos (git-core PPA, Docker, kubic/libcontainers) and contains `bootstrap_apt_https()`, which rewrites the default Ubuntu mirrors from `http://` to `https://` — this is a fork-specific requirement because Komodo blocks plain-HTTP apt.

## Runtime architecture (`entrypoint.sh`)

`entrypoint.sh` is the container ENTRYPOINT (run under `dumb-init`) and drives the full lifecycle. Config comes entirely from environment variables (documented in `README.md`); internally each is normalized into a `_`-prefixed local (e.g. `RUNNER_LABELS` → `_LABELS`).

Flow:
1. **Auth resolution.** Three mutually exclusive auth modes: `ACCESS_TOKEN` (PAT), `APP_ID`+`APP_PRIVATE_KEY`+`APP_LOGIN` (GitHub App), or a pre-supplied `RUNNER_TOKEN`.
   - `app_token.sh` mints a short-lived App installation token by building and RS256-signing a JWT with `openssl` (no external JWT library).
   - `token.sh` exchanges an `ACCESS_TOKEN` for a runner registration token via the GitHub API, dispatching on `RUNNER_SCOPE` (repo/org/enterprise) to pick the right API endpoint.
2. **Scope resolution.** `RUNNER_SCOPE` (repo/org/ent) selects the registration URL. Legacy `ORG_RUNNER=true` maps to `org`.
3. **Registration.** `configure_runner()` calls `./config.sh` (the runner's own script, from the runner tarball — not `build/config.sh`) with the resolved token, name, labels, and workdir.
4. **Runner reusage.** If `CONFIGURED_ACTIONS_RUNNER_FILES_DIR` is set, runner state is copied in/out of that dir to avoid re-registering. This *requires* `DISABLE_AUTOMATIC_DEREGISTRATION=true` (the script hard-exits otherwise).
5. **Deregistration.** Unless disabled, `trap_with_arg` catches SIGINT/SIGTERM/etc. and runs `deregister_runner`, refreshing the App token first if needed.
6. **Privilege drop.** `RUN_AS_ROOT=true` (default) runs the CMD as root; otherwise it `chown`s the workdir and drops to the `runner` user via `gosu`.

Key behavioral flags for anyone editing the entrypoint: `DEBUG_ONLY=true` skips all real registration/execution and just prints config (this is how the goss tests exercise the script), `DEBUG_OUTPUT=true` adds config logging, `UNSET_CONFIG_VARS=true` unsets all config env vars before exec to reduce leakage into the workflow environment.

### Token/env leakage

`ACCESS_TOKEN`, `RUNNER_TOKEN`, `APP_ID`, and `APP_PRIVATE_KEY` are `export -n`'d at the top of `entrypoint.sh` so they are not inherited by child processes. Preserve this when touching auth code. `APP_PRIVATE_KEY` is passed through `.env` as a single line with literal `\n` escapes, which the entrypoint converts back to real newlines (`${APP_PRIVATE_KEY//\\n/${nl}}`) before signing.

## Testing

Tests are [goss](https://github.com/goss-org/goss/) assertions run via `dgoss`, not unit tests. There are four suites, all run with `DEBUG_ONLY=true` against a built image:

- `goss_base.yaml` — base image contents (installed tools/users).
- `goss_full_defaults.yaml` — final image with default env.
- `goss_full.yaml` — final image with all env vars set to non-defaults; asserts the exact `DEBUG_ONLY` stdout.
- `goss_reusage_fail.yaml` — the reusage-without-deregistration error path.

Running tests locally requires `docker`, `goss`, and `dgoss` installed, plus a `goss_vars.yaml` supplying `os`/`oscodename`/`arch` for template interpolation. The image under test is passed via the `GH_RUNNER_IMAGE` env var. See the "Tests" section of `README.md` for the exact build-and-run commands.

Lint (CI `test.yml`, on PRs): `pre-commit` hooks (`.pre-commit-config.yaml`) plus **ShellCheck** — shell changes must pass ShellCheck (pinned to 0.11.0 in `.tool-versions`). Note `# shellcheck` directives already present in `entrypoint.sh`; keep them consistent.

## Local / Komodo development

```bash
cp .env.example .env          # then fill in repo-scoped values
docker compose up -d --build  # build + start the runner
docker compose down           # stop (triggers deregistration)
```

`compose.yaml` builds the single self-contained `Dockerfile` (tagged `komodo-github-actions-runner:local`), bind-mounts `/var/run/docker.sock`, and binds `RUNNER_WORKDIR` to the same absolute path inside the container (required for Docker jobs and container actions). `RUNNER_WORKDIR` is mandatory — compose fails fast if it's unset. Because the socket is mounted and `RUN_AS_ROOT=true` by default, only trusted workflows should reach this runner; the fork isolates it by registering with a unique `RUNNER_LABELS` value and pushing the target workflow *before* starting the runner.

To build just the image the compose path uses:
```bash
docker build -t komodo-github-actions-runner:local -f Dockerfile .
```

## Conventions

- `RUNNER_LABELS` is preferred over the legacy `LABELS` (read only as a fallback). This differs from upstream.
- Version bumps of the runner (`GH_RUNNER_VERSION` in `Dockerfile`) and action pins are automated via Renovate (`renovate.json`); commits like `[Automated 🤖] Bump to version ...` come from that.
- GitHub Actions are pinned to commit SHAs — keep new action references pinned.
