# ci-workflows

Gemeinsame GitHub Actions für die Docker-Image-Repos. Ziel: Sicherheitsfixes
in Basis-Images und Debian-Paketen landen in den eigenen Images, ohne auf ein
neues Release der eigentlichen Software zu warten.

## Wie es funktioniert

Ein Image wird nicht nur gebaut, wenn sich die eigene Software ändert, sondern
auch, wenn

1. **das Basis-Image upstream neu gebaut wurde** (z. B. `nextcloud:33.0.3-apache`
   mit neuem PHP, `python:3.14-slim` mit neuem Python oder OpenSSL), oder
2. **Debian-Sicherheitsupdates im veröffentlichten Image anstehen** – sofern das
   Dockerfile `apt-get upgrade` ausführt, ein Neubau sie also wirklich einspielt.

| Action | Wo | Aufgabe |
|---|---|---|
| [`actions/base-image`](actions/base-image/action.yml) | Build-Workflow | Ermittelt das Basis-Image der finalen Stage samt Digest und liefert Labels dafür |
| [`actions/image-freshness`](actions/image-freshness/action.yml) | Check-Workflow | Vergleicht die Labels mit Upstream, prüft per `apt-get -s upgrade` auf Sicherheitsupdates und startet bei Bedarf den Build-Workflow neu |

### Labels

| Label | Inhalt |
|---|---|
| `org.opencontainers.image.base.name` | Basis-Image, voll qualifiziert (`docker.io/library/debian:stable-slim`) |
| `org.opencontainers.image.base.digest` | Digest des Basis-Manifests für `linux/amd64` |
| `io.github.anym001.ci.apt-upgrade` | `true`, wenn die finale Stage `apt-get upgrade` ausführt |

Ein Image ohne diese Labels (vor der Einführung gebaut) wird einmalig neu gebaut.

### Sicherheitsupdates prüfen

Der Check startet das veröffentlichte Image kurz als root und simuliert ein Upgrade:

```sh
apt-get update && apt-get -s upgrade   # -s: nur simulieren, nichts installieren
```

Zeilen mit `-security` in der Quelle (z. B. `Debian-Security:13/stable-security`)
sind Sicherheitsupdates. Gibt es welche, wird neu gebaut – außer das Image ist
jünger als `min-age-hours` (Schutz gegen Neubau-Schleifen, wenn ein Mirror
hinterherhinkt). Führt das Dockerfile kein `apt-get upgrade` aus, gibt es nur eine
Warnung, weil ein Neubau nichts ändern würde.

## Einbinden

### 1. Build-Workflow

Der Build-Workflow muss per `workflow_dispatch` diese Eingaben annehmen:

| Input | Inhalt |
|---|---|
| `VERSION` | Release-Tag, z. B. `v33.0.3` |
| `LATEST` | `true`, wenn es das neueste Release ist |
| `REBUILD` | `true` bei einem Neubau: kein Cache, kein neues GitHub-Release |

Vor dem Build das Basis-Image auflösen und die Labels übergeben:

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
          no-cache: true            # sonst überspringt der Cache apt-get upgrade
          labels: |
            org.opencontainers.image.version=...
            ${{ steps.base.outputs.labels }}
```

Im Dockerfile (finale Stage):

```dockerfile
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y --no-install-recommends \
        -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    && rm -rf /var/lib/apt/lists/*
```

### 2. Check-Workflow `image-freshness.yml`

```yaml
name: Image freshness
on:
  workflow_dispatch:
permissions:
  contents: read
  actions: write    # Build-Workflow starten
  packages: read    # Labels aus GHCR lesen
jobs:
  freshness:
    runs-on: ubuntu-latest
    steps:
      - uses: anym001/ci-workflows/actions/image-freshness@<sha> # vX.Y.Z
        with:
          image: ghcr.io/${{ github.repository }}
          build-workflow: build-docker.yml
          track: per-major   # oder latest
```

Geprüft werden die veröffentlichten Releases des Repos (ohne Pre-Releases): bei
`latest` das neueste, bei `per-major` das neueste je Hauptversion. Der
Image-Tag ist der Release-Tag ohne führendes `v`.

Gestartet wird der Check vom Homeserver (`github_release_check` in mos-scripts),
nicht per GitHub-Cron, weil GitHub den nach 60 Tagen ohne Aktivität abschaltet.

## Voraussetzungen

- **Dieses Repo muss öffentlich sein**, sonst können öffentliche Repos die
  Actions nicht verwenden.
- Basis-Images auf Debian/Ubuntu-Basis für den apt-Check; andere werden nur auf
  Basis-Änderungen geprüft.
- Nur `linux/amd64` (die Images werden nur dafür gebaut).

## Tests

```sh
bash tests/run.sh   # offline, skopeo/gh/docker sind gestubbt
```
