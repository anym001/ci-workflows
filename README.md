# ci-workflows

Shared GitHub Actions for the Docker image repositories. Goal: security fixes
in base images and Debian packages reach the published images without waiting
for a new release of the software itself.

## How it works

An image is rebuilt not only when its own software changes, but also when

1. **the base image was rebuilt upstream** (e.g. `nextcloud:33.0.3-apache`
   with a new PHP, `python:3.14-slim` with a new Python or OpenSSL), or
2. **Debian security updates are pending in the published image** — provided
   the Dockerfile runs `apt-get upgrade`, so a rebuild actually installs them.

| Action | Used in | Does |
|---|---|---|
| [`actions/base-image`](actions/base-image/action.yml) | build workflow | Resolves the final stage's base image and its digest and returns labels for them |
| [`actions/image-freshness`](actions/image-freshness/action.yml) | check workflow | Compares the labels with upstream, checks for security updates via `apt-get -s upgrade` and dispatches the build workflow when needed |

### Flow

The consumer repository owns the Dockerfile and the workflows and builds the
image. This repository only holds the logic: it checks, decides and
dispatches the consumer's build. It never builds an image itself.

```mermaid
flowchart TB
  subgraph S["External scheduler"]
    cron["cron"]
    pull["pull the updated image"]
  end
  subgraph F["Consumer repository"]
    fw["image-freshness.yml<br/>parameters only"]
    bw["build workflow<br/>VERSION, LATEST, REBUILD"]
    img["docker build + push<br/>Dockerfile runs apt-get upgrade"]
  end
  subgraph C["ci-workflows"]
    fa["image-freshness action"]
    d1{"labels present?"}
    d2{"base digest unchanged?"}
    d3{"security updates pending?"}
    d4{"apt-upgrade=true and<br/>older than min-age-hours?"}
    ok["up to date"]
    warn["warn / wait"]
    ba["base-image action<br/>Dockerfile to labels"]
  end
  subgraph R["Registry"]
    pub["published image"]
    base["base image"]
    out[":X.Y.Z with new labels"]
  end
  cron -- "workflow_dispatch" --> fw
  fw -- "uses" --> fa
  pub -. "labels, apt-get -s upgrade" .-> fa
  fa --> d1
  d1 -- "yes" --> d2
  d1 -- "no" --> bw
  d2 -- "yes" --> d3
  d2 -- "no" --> bw
  d3 -- "no" --> ok
  d3 -- "yes" --> d4
  d4 -- "yes" --> bw
  d4 -- "no" --> warn
  bw -- "uses" --> ba
  base -. "digest" .-> ba
  ba -- "labels" --> img
  img -- "push" --> out
  out -.-> pull
```

| Lives in | Files | Covers |
|---|---|---|
| Consumer repository | `Dockerfile`, build workflow, `image-freshness.yml` | everything specific to that image |
| ci-workflows | `actions/base-image`, `actions/image-freshness`, `lib/`, `tests/` | everything shared by all images |

### What a rebuild does

A rebuild replaces the published image of an existing release:

- **Same version, new digest:** the tag stays (`:X.Y.Z`, and `:latest` for the newest
  release). Pulling it again brings the security fixes.
- **Fresh packages:** it uses the current base image and runs `apt-get upgrade` without the
  build cache.
- **No new GitHub release.**
- **No test run** in the application repositories (healthlog, pocketlog, pocketlog-importer).
  They build the code of the release tag, which passed the tests when it was released. Their
  reusable test workflow would test the dispatching branch instead of the tag.

To start one by hand, open **Actions → build workflow → Run workflow** and set `VERSION` to
the release tag and `REBUILD` to `true`. Set `LATEST` to `true` only for the newest release.

### Labels

| Label | Content |
|---|---|
| `org.opencontainers.image.base.name` | Base image, fully qualified (`docker.io/library/debian:stable-slim`) |
| `org.opencontainers.image.base.digest` | Digest of the base manifest for `linux/amd64` |
| `io.github.anym001.ci.apt-upgrade` | `true` if the final stage runs `apt-get upgrade` |

An image without these labels (built before adoption) is rebuilt once.

### Checking for security updates

The check briefly starts the published image as root and simulates an upgrade:

```sh
apt-get update && apt-get -s upgrade   # -s: simulate only, install nothing
```

Lines with `-security` in their source (e.g. `Debian-Security:13/stable-security`)
are security updates. If there are any, the image is rebuilt — unless it is
younger than `min-age-hours` (guards against rebuild loops while a mirror lags
behind). If the Dockerfile does not run `apt-get upgrade`, the check only warns,
because a rebuild would change nothing.

## Usage

### 1. Build workflow

The build workflow must accept these `workflow_dispatch` inputs:

| Input | Content |
|---|---|
| `VERSION` | Release tag, e.g. `v33.0.3` |
| `LATEST` | `true` if it is the newest release |
| `REBUILD` | `true` for a rebuild: no cache, no new GitHub release |

Resolve the base image before the build and pass the labels on:

```yaml
      - name: Resolve base image
        id: base
        uses: anym001/ci-workflows/actions/base-image@<sha> # vX.Y.Z
        with:
          dockerfile: Dockerfile
          build-args: |
            APP_VERSION=1.2.3

      - uses: docker/build-push-action@...
        with:
          pull: true
          no-cache: true            # otherwise the cache skips apt-get upgrade
          labels: |
            org.opencontainers.image.version=...
            ${{ steps.base.outputs.labels }}
```

In the Dockerfile (final stage):

```dockerfile
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    && rm -rf /var/lib/apt/lists/*
```

### 2. Check workflow `image-freshness.yml`

```yaml
name: Image freshness
on:
  workflow_dispatch:
permissions:
  contents: read
  actions: write    # dispatch the build workflow
  packages: read    # read labels from GHCR
jobs:
  freshness:
    runs-on: ubuntu-latest
    steps:
      - uses: anym001/ci-workflows/actions/image-freshness@<sha> # vX.Y.Z
        with:
          image: ghcr.io/${{ github.repository }}
          build-workflow: build-docker.yml
          track: per-major   # or latest
```

The check covers the repository's published releases (no pre-releases): the
newest one with `latest`, the newest per major version with `per-major`. The
image tag is the release tag without a leading `v`.

The check workflow has no `schedule` trigger on purpose: GitHub disables
scheduled workflows after 60 days without repository activity. Dispatch it
from an external scheduler instead, via
`POST /repos/{owner}/{repo}/actions/workflows/image-freshness.yml/dispatches`
with a token that has *Actions: read and write* on the repository.

## Requirements

- **This repository must be public**, otherwise public repositories cannot use
  its actions.
- Debian/Ubuntu-based base images for the apt check; other images are only
  checked for base image changes.
- `linux/amd64` only (the images are only built for it).

## Tests

```sh
bash tests/run.sh   # offline; skopeo/gh/docker are stubbed
```
