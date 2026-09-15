# MRI2CT CI ↔ self-hosted runner integration plan

Concrete plan to move `MRI2CT/mri2ct` CI onto an ephemeral, org-scoped, multi-server
self-hosted runner pool built from this fork. Goals: **ephemeral runners**,
**scale across servers**, **reusable caching**, with **security** as the reason we
run our own image instead of upstream.

Status: agreed decisions locked (see below); edits not yet applied.

## Locked decisions

- **Image handoff = (A) registry handoff.** `build` pushes CI images to the internal
  registry; the GPU test job pulls. Decouples build host from test host.
- **Server roles:**
  | Server | GPU | Role | Runner labels |
  |---|---|---|---|
  | orange | Pascal (compute < 7) | build + quality + utility | `self-hosted, linux, mri2ct-cpu` |
  | dv1 | modern (≥ 7) | GPU functional tests | `self-hosted, linux, gpu, mri2ct-gpu` |
  | dv2 | modern (≥ 7) | GPU functional tests | `self-hosted, linux, gpu, mri2ct-gpu` |
  | deep | modern (≥ 7) | GPU functional tests | `self-hosted, linux, gpu, mri2ct-gpu` |
- **Scope:** org-wide registration + runner group `mri2ct-ci` (locked to the `mri2ct` repo).
- **Docker access:** keep the `/var/run/docker.sock` sibling-container model (the entire
  CI depends on it); compensate with security controls below rather than switching to DinD.
- **Caching:** host bind-mounts + `actions/cache`. Self-hosted cache server / buildx
  registry cache deferred until quota/scale justifies them.
- **Internal registry** for handoff: `registry.mri2ct:5000` (already the `mri2ct-build` default).

## Why the current CI blocks the goals

From `mri2ct/.github/workflows/ci.yml` + `.github/scripts/github-actions-helpers.sh`:

1. `concurrency: group: mri2ct-server, cancel-in-progress: false` serializes **all** runs
   onto one host — the current "no scale."
2. `build` builds images locally (`mri2ct-build ... --registry ""`, tagged
   `mri2ct-ci-image-${run_id}:<stage>`) and later jobs `docker run` them via the host
   daemon. **Build + consumers must share a host.** This is the multi-server blocker.
3. Sibling-container model: helpers `docker run -v ${GITHUB_WORKSPACE}:/mri2ct-src --gpus all`.
   Workspace is mounted **by host path**, which is why this runner fork bind-mounts
   `RUNNER_WORKDIR` at a matching absolute path. GPU reaches jobs via `--gpus all` on the
   siblings — **the runner container itself needs no CUDA**, only docker.sock + host nvidia runtime.
4. `prepare_workspace` prunes/`chown`s a **reused** `_work` — only needed because the runner
   is persistent. Ephemeral runners make this job obsolete.
5. `ci_is_legacy_gpu` (helpers.sh) picks `dev` vs `dev-legacy-gpu` from the **build host's**
   GPU. Building on Pascal (orange) yields the wrong variant for modern test hosts — see fix.

Only `test_functional` (GPU) crosses hosts. `build`, `quality_checks`, and every utility job
stay on **orange** and share orange's local daemon, so only `test_functional` needs to pull.

---

## PoC bootstrap (no GitHub App required)

The App is not required to start — only an auth method that supports ephemeral
re-registration. A PAT works; a **manual `RUNNER_TOKEN` does not** (it expires in ~1h, so a
`restart: unless-stopped` ephemeral runner stops re-registering after the first hour).

Use **`ACCESS_TOKEN` (PAT)**: `entrypoint.sh` mints a fresh registration token on every start via
`token.sh`, so the self-healing loop keeps working as long as the PAT is valid.

- **Fastest — repo scope, no org config:** fine-grained PAT on the `mri2ct` repo with
  **Administration: Read & write** → `ACCESS_TOKEN=<pat>`, `RUNNER_SCOPE=repo`,
  `REPO_URL=https://github.com/MRI2CT/mri2ct`. No runner group needed. Validates the entire
  pipeline (ephemeral, registry handoff, GPU, caching) — scope only changes the registration
  endpoint.
- **Or org scope now:** reuse `ORG_PAT_TOKEN_BY_ELAZAR` if it has `admin:org` / org
  "Self-hosted runners" R/W, plus the `mri2ct-ci` group.

Migration to production = two env swaps, no code change: repo→org scope, and
`ACCESS_TOKEN`→App (`APP_ID`/`APP_PRIVATE_KEY`/`APP_LOGIN`, section 1a).

**Security caveat:** a PAT is broader and user-tied — acceptable for a locked-down PoC, swap to
the dedicated App before real/untrusted load.

## Phase 0 — Build our own runner image (this repo)

- Publish `ghcr.io/mri2ct/ci-runner` from this fork. Keep it **slim — no CUDA.**
- CI for the runner image: digest-pin the base, add a Trivy/Grype scan (supply-chain control).
- `RUN_AS_ROOT=false`; add the `runner` user to the host `docker` group (helpers already
  `docker run --user $(id -u):$(id -g)`).

## Phase 1 — Ephemeral org-scoped pool + registry handoff + label re-map

### 1a. GitHub App (dedicated — do not reuse the Slack app)

Create a dedicated App (least privilege; independent key rotation):

1. MRI2CT org → Settings → Developer settings → GitHub Apps → New GitHub App.
2. Name `mri2ct-ci-runners`; **uncheck Webhook → Active**.
3. Organization permissions → **"Self-hosted runners": Read and write** (nothing else).
4. Install on account only → Create → note **App ID** → generate + download **private key** `.pem`.
5. **Install App** on the MRI2CT org.
6. Convert key to a one-line `.env` value (entrypoint converts `\n` back):
   ```bash
   awk 'NF {sub(/\r/,""); printf "%s\\n",$0}' mri2ct-ci-runners.*.pem
   ```
7. `.env`: `APP_ID=<id>`, `APP_PRIVATE_KEY=<one-line output>`, `APP_LOGIN=MRI2CT`.
8. Org → Settings → Actions → Runner groups → **New group `mri2ct-ci`**, scoped to the `mri2ct` repo.

### 1b. Runner deployment (this repo: `compose.yaml` / `.env`)

Per-server `.env` (differs only by labels):

```dotenv
RUNNER_SCOPE=org
ORG_NAME=MRI2CT
RUNNER_GROUP=mri2ct-ci
# App auth (preferred over a personal PAT): APP_ID / APP_PRIVATE_KEY / APP_LOGIN
EPHEMERAL=true
RANDOM_RUNNER_SUFFIX=true          # no fixed RUNNER_NAME
RUN_AS_ROOT=false
DISABLE_AUTO_UPDATE=true
# orange:
RUNNER_LABELS=mri2ct-cpu
# dv1 / dv2 / deep:
# RUNNER_LABELS=gpu,mri2ct-gpu
RUNNER_WORKDIR=/srv/gh-runner/_work
```

Compose changes: drop `container_name`; keep `restart: unless-stopped` (re-registers after
each ephemeral job → self-healing pool). **Start at one runner per server** — a GPU box runs
one job at a time, and multiple replicas per host would each need a distinct `RUNNER_WORKDIR`
(host-path matching from #3). Scale first by adding servers.

### 1c. Registry handoff (`mri2ct/.github/workflows/ci.yml` + helpers)

`build` job (orange) — force modern variants and push to the internal registry:

```bash
export MRI2CT_FORCE_LEGACY_GPU=false          # orange is Pascal; build the modern variant
export CI_REGISTRY=registry.mri2ct:5000
MRI2CT_BUILDER_IMAGE_NAME="$DOCKER_IMAGE" \
  uv run mri2ct-build -vv build --registry "$CI_REGISTRY" --push -t "$stage" "$stage"
```

Set the workflow env so refs are fully qualified and pullable:

```yaml
env:
  DOCKER_IMAGE: "registry.mri2ct:5000/mri2ct-ci-image-${{ github.run_id }}"
```

`ci_image_ref` then yields `registry.mri2ct:5000/mri2ct-ci-image-<run_id>:<stage>`.
On orange the image is present locally after build (no pull). In `test_functional`
(dv/deep), pull before running — add to each helper that runs on the GPU host:

```bash
docker pull "$(ci_image_ref dev)" || true    # in run_dev_container_with_reports_gpu
```

### 1d. Label re-map + concurrency

| Job | Current | New |
|---|---|---|
| `check_draft`, `detect_changes` | `self-hosted, linux` | `self-hosted, linux, mri2ct-cpu` |
| `build`, `quality_checks`, `report_summary`, `cleanup` | `…, mri2ct-server` | `…, mri2ct-cpu` |
| `test_functional` | `…, gpu, mri2ct-server` | `self-hosted, linux, gpu, mri2ct-gpu` |
| `prepare_workspace` | `…, mri2ct-server` | **delete** (ephemeral) |

Relax concurrency to per-PR so the pool runs PRs in parallel:

```yaml
concurrency:
  group: mri2ct-ci-${{ github.head_ref || github.ref_name }}
  cancel-in-progress: true
```

### 1e. Caching (host bind-mounts, per server, survive ephemeral)

Bind-mount into each runner (add to compose `volumes`):

- `uv`: host `~/.cache/uv` → container `~/.cache/uv`
- `yarn`/`.yarn`, `pip`
- git-LFS object cache
- existing **DVC NFS** mount (already shared across servers — server-agnostic)

Plus `actions/cache` keyed on `uv.lock` / `yarn.lock` for cold-runner fill.
Docker layer cache is covered by the registry handoff + `dev-latest` `--cache-from`.

### 1f. Security controls (compensating for keeping docker.sock)

- Runner group `mri2ct-ci` scoped to the `mri2ct` repo only.
- Org: require approval for outside-collaborator workflows; keep fork PRs off self-hosted.
- Ephemeral = no state bleed between jobs.

### 1g. Operational: image GC vs. layer cache (do not skip)

docker.sock means images live in the **host** daemon, so ephemeral runner death does **not**
free them — but that same persistent daemon is also free warm layer cache. The rule that
satisfies both "auto-GC per run" and "preserve cache":

- **Two image classes.** Per-run `mri2ct-ci-image-<run_id>:*` is disposable. The reusable cache
  is `dev-latest` / `base-latest`, already published by `build-dev-image.yml` on pushes to
  `development` — the expensive base/torch layers live there; the per-run tag adds only a thin
  source layer.
- **After each run:** targeted `docker rmi` of the `<run_id>` tags only. Shared base/dev layers
  stay (still referenced by `dev-latest`). **Never `docker image prune -a`** — it goes cold.
- **Preserve cache via the publish workflow:** wire CI build to
  `--cache-from registry.mri2ct:5000/...dev-latest`; keep `dev-latest`/`base-latest` immortal in
  the registry; retention only on per-run tags.
- **dv1/dv2/deep** only pull. Nightly `docker pull .../dev-latest` on each keeps their layer store
  warm so per-run pulls fetch only the diff over LAN.
- **Bound growth on a schedule:** nightly `docker image prune -f` (dangling) +
  `docker builder prune --keep-storage=<N>GB`. Not `-a`.
- Registry `registry.mri2ct:5000` must be reachable from all four hosts (insecure-registry
  configured if not TLS).

## Phase 2 — GPU-aware dynamic placement (backlog)

"Prefer a free modern GPU, else …" needs ranking, which GitHub can't do — it's the dynamic
autoscaler. With orange now the build box (not a GPU-test fallback), Phase 1 already routes GPU
work to the modern pool by label. A later `workflow_job: queued` webhook can launch an ephemeral
runner on the freest of dv1/dv2/deep via the Komodo/Docker API; the image-variant logic already
adapts per host.

## Open items

1. ✅ `registry.mri2ct:5000` is the handoff registry (reachable from all four hosts — confirm
   insecure-registry config if not TLS).
2. ✅ Dedicated GitHub App `mri2ct-ci-runners` (see 1a) — not the Slack app.
3. ✅ No CI GPU testing on Pascal — force `MRI2CT_FORCE_LEGACY_GPU=false` on orange, drop the
   `-legacy-gpu` CI variant.
4. ✅ GC per-run images after CI; preserve layer cache via `dev-latest` + persistent host daemon
   (see 1g).
