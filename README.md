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
