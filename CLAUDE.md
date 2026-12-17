# CLAUDE.md

Guidance for working in this repository — for Claude Code and human
contributors alike. The user-facing contract (inputs, labels, how to adopt the
actions) is in [`README.md`](README.md).

## What this is

Shared composite GitHub Actions that keep the published Docker images fresh:
an image is rebuilt when its base image was refreshed upstream or Debian
security updates are pending inside it. The repository is **public** (public
repositories can only use actions from public repositories) and uses **SHA-1**
object IDs (consumers pin 40-character commit SHAs; Dependabot and `uses:`
expect them).

## Layout

- `actions/base-image/` — used in a build workflow. `parse_dockerfile.py`
  (stdlib only) finds the final stage's base image (global `ARG`s and
  `--build-arg` overrides expanded, stage aliases followed) and whether that
  stage or a stage it builds on runs `apt-get upgrade`; `base-image.sh`
  resolves the platform digest and emits the labels.
- `actions/image-freshness/` — used in a check workflow. `image-freshness.sh`
  picks the tracked releases (`latest` | `per-major`), reads the published
  image's labels, compares the base digest, simulates `apt-get -s upgrade` for
  pending `-security` packages and dispatches the build workflow with
  `VERSION` / `LATEST` / `REBUILD=true`. Writes a step-summary table.
- `lib/registry.sh` — shared helpers: `normalize_ref`, `platform_digest`
  (skopeo with retries), `ensure_skopeo`.
- `tests/run.sh` — offline tests; `tests/stubs/` replace `skopeo`, `gh` and
  `docker`. `KEEP=1 bash tests/run.sh` keeps the work dir for debugging.

## Consumers

| Repository | Build workflow | `track` |
|---|---|---|
| docker-nextcloud | `build-docker.yml` | `per-major` |
| docker-bitcoind | `build-docker.yml` | `per-major` |
| docker-electrs | `build-docker.yml` | `latest` |
| pocketlog, healthlog, pocketlog-importer | `build.yml` | `latest` |

The check workflows have no GitHub cron: `github_release_check` in
unraid-scripts and mos-scripts dispatches them every 6 h (GitHub disables
scheduled workflows after 60 days without repository activity). A new
consumer also needs an entry in both scripts and access for the dispatch
token.

## The contract (changing it is a breaking change)

- Action inputs and outputs (`action.yml`).
- Label names: `org.opencontainers.image.base.name`,
  `org.opencontainers.image.base.digest`, `io.github.anym001.ci.apt-upgrade`.
  Published images carry them; a rename makes every image look unlabelled and
  triggers a rebuild of all of them.
- The dispatch inputs `VERSION` (release tag), `LATEST`, `REBUILD` that every
  build workflow accepts.
- Image tag = release tag without a leading `v`.

Additive, backwards-compatible changes are a minor release; anything above is
a major release and needs the consumers updated in the same go.

## Commands (= CI)

```sh
shellcheck lib/registry.sh actions/*/*.sh tests/run.sh tests/stubs/*
actionlint
bash tests/run.sh
```

CI (`.github/workflows/ci.yml`) runs exactly these on every PR and push to
`main`.

## Conventions

- **English everywhere** — code, comments, YAML, docs, commits, PRs.
- Bash: `set -euo pipefail`, quote every expansion, `[[ … ]]`; no `cond && cmd`
  as the last statement of a loop or function (returns 1 under `set -e`), use
  `if`. Shared helpers go into `lib/registry.sh`, never copied.
- Python: stdlib only (runs on the bare runner, no `pip install`).
- shellcheck clean; directives in `.shellcheckrc`, inline disables only with a
  reason.
- Every behaviour change gets a test in `tests/run.sh`; extend the stubs
  rather than call the network. Docker Hub rate-limits anonymous manifest
  requests, so tests must stay offline.
- Pin third-party actions by commit SHA with a `# vX.Y.Z` comment (Dependabot
  keeps them current).
- Keep [`README.md`](README.md) in step with inputs, outputs, labels and the
  adoption snippets.

## Branching & release

- Short-lived branch → PR against `main` → CI green → merge.
- Release = GitHub release with tag `vX.Y.Z` on `main` (semver, see the
  contract above). Consumers pin the release's commit SHA with a
  `# vX.Y.Z` comment; Dependabot (`github-actions`) opens the update PRs in
  the consumer repositories.
- Never move or delete a published tag: consumers pin its SHA.

## What must not happen

- Secrets, tokens or internal hostnames in code, tests or docs — the
  repository is public.
- A dispatch path that can loop: a rebuild must always produce the labels the
  next check compares against, and the `min-age-hours` guard stays.
- Making the repository private or recreating it with SHA-256 object IDs.
