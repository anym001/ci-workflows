#!/usr/bin/env bash
# Offline tests: the Dockerfile parser, ref normalization and the freshness
# decision logic, with skopeo/gh/docker replaced by stubs (tests/stubs).
set -euo pipefail
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
# KEEP=1 keeps the work dir (stub logs, script output) for debugging.
trap '[[ -n "${KEEP:-}" ]] && echo "work dir: $work" || rm -rf "$work"' EXIT
fails=0

check() { # check NAME EXPECTED ACTUAL
  if [[ "$2" == "$3" ]]; then
    echo "ok   $1"
  else
    echo "FAIL $1"
    echo "     expected: $2"
    echo "     actual:   $3"
    fails=$((fails + 1))
  fi
}

# --- parse_dockerfile.py ----------------------------------------------------
parse() { python3 "$root/actions/base-image/parse_dockerfile.py" "$@"; }

cat >"$work/Dockerfile.args" <<'EOF'
# comment
ARG VERSION=latest
ARG DIGEST=""
FROM --platform=linux/amd64 nextcloud:${VERSION}-apache${DIGEST}
RUN apt-get update \
    && DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
    && rm -rf /var/lib/apt/lists/*
EOF
check "args default" '{"name": "nextcloud:latest-apache", "apt_upgrade": true}' "$(parse "$work/Dockerfile.args")"
check "args override" '{"name": "nextcloud:33.0.3-apache", "apt_upgrade": true}' "$(parse "$work/Dockerfile.args" VERSION=33.0.3)"

cat >"$work/Dockerfile.multi" <<'EOF'
FROM rust:slim AS builder
RUN apt-get update && apt-get upgrade -y
FROM debian:stable-slim AS runtime
RUN apt-get install -y unattended-upgrades
FROM runtime
COPY --from=builder /x /x
EOF
check "multi-stage follows alias, builder upgrade ignored" '{"name": "debian:stable-slim", "apt_upgrade": false}' "$(parse "$work/Dockerfile.multi")"

cat >"$work/Dockerfile.inherit" <<'EOF'
FROM python:3.14-slim AS base
RUN apt update && apt full-upgrade -y
FROM base
EOF
check "upgrade inherited from parent stage" '{"name": "python:3.14-slim", "apt_upgrade": true}' "$(parse "$work/Dockerfile.inherit")"

printf 'FROM scratch\nCOPY x /x\n' >"$work/Dockerfile.scratch"
check "scratch" '{"name": "", "apt_upgrade": false}' "$(parse "$work/Dockerfile.scratch")"

# shellcheck disable=SC2016 # literal Dockerfile text
printf 'FROM ${UNSET:-alpine}:3\n' >"$work/Dockerfile.default"
check "variable default" '{"name": "alpine:3", "apt_upgrade": false}' "$(parse "$work/Dockerfile.default")"

# --- normalize_ref ----------------------------------------------------------
# shellcheck source=../lib/registry.sh
source "$root/lib/registry.sh"
check "normalize official" docker.io/library/debian:stable-slim "$(normalize_ref debian:stable-slim)"
check "normalize user" docker.io/foo/bar:latest "$(normalize_ref foo/bar)"
check "normalize registry" ghcr.io/foo/bar:1 "$(normalize_ref ghcr.io/foo/bar:1)"
check "normalize port" localhost:5000/x:latest "$(normalize_ref localhost:5000/x)"
check "normalize digest" docker.io/library/x@sha256:ab "$(normalize_ref x@sha256:ab)"

# --- base-image.sh ----------------------------------------------------------
mkdir -p "$work/stub"
printf '{"manifests":[{"digest":"sha256:%064d","platform":{"os":"linux","architecture":"amd64"}}]}' 7 >"$work/stub/base.raw"
# shellcheck disable=SC2016 # literal Dockerfile text
printf 'ARG V=3.14\nFROM python:${V}-slim\nRUN apt-get update && apt-get upgrade -y\n' >"$work/Dockerfile.py"
: >"$work/gh_output"
PATH="$root/tests/stubs:$PATH" STUB_DIR="$work/stub" GITHUB_OUTPUT="$work/gh_output" \
  DOCKERFILE="$work/Dockerfile.py" BUILD_ARGS=$'  V=3.14\n' bash "$root/actions/base-image/base-image.sh" >/dev/null
check "base-image outputs" "name=docker.io/library/python:3.14-slim
digest=sha256:$(printf '%064d' 7)
apt-upgrade=true
labels<<__LABELS__
org.opencontainers.image.base.name=docker.io/library/python:3.14-slim
org.opencontainers.image.base.digest=sha256:$(printf '%064d' 7)
io.github.anym001.ci.apt-upgrade=true
__LABELS__" "$(cat "$work/gh_output")"

# --- image-freshness.sh -----------------------------------------------------
A="sha256:$(printf 'a%.0s' {1..64})"
B="sha256:$(printf 'b%.0s' {1..64})"
recent="$(date -u -d '-1 hour' +%Y-%m-%dT%H:%M:%SZ)"
old="$(date -u -d '-3 days' +%Y-%m-%dT%H:%M:%SZ)"

run_freshness() { # run_freshness TRACK -> stdout+stderr of the script
  local out=0
  PATH="$root/tests/stubs:$PATH" STUB_DIR="$work/stub" \
    IMAGE=ghcr.io/o/app BUILD_WORKFLOW=build.yml TRACK="$1" REF=main \
    GH_TOKEN=x GITHUB_REPOSITORY=o/app GITHUB_ACTOR=me GITHUB_STEP_SUMMARY="$work/summary" \
    bash "$root/actions/image-freshness/image-freshness.sh" >"$work/out" 2>&1 || out=$?
  echo "exit=$out" >>"$work/out"
}
dispatched() { grep -o 'inputs\[VERSION\]=[^ ]* -f inputs\[LATEST\]=[a-z]*' "$work/stub/gh.log" 2>/dev/null | sed 's/inputs\[VERSION\]=//; s/ -f inputs\[LATEST\]=/:/' | tr '\n' ' ' | sed 's/ $//'; }

setup_stubs() {
  rm -rf "$work/stub" && mkdir -p "$work/stub"
  printf 'v1.0.0\nv1.2.0\nv2.0.0\nv2.1.0\nv2.1.1-rc1\nnightly\n' >"$work/stub/releases"
  # Upstream base index: amd64 -> $A, plus an attestation entry.
  printf '{"manifests":[{"digest":"sha256:%064d","platform":{"os":"unknown","architecture":"unknown"}},{"digest":"%s","platform":{"os":"linux","architecture":"amd64"}}]}' 0 "$A" >"$work/stub/base.raw"
}
image() { # image VERSION BASE_DIGEST CREATED APT_LABEL
  local labels='{}'
  [[ -n "$2" ]] && labels="$(jq -nc --arg d "$2" --arg u "$4" '{"org.opencontainers.image.base.name":"docker.io/library/python:3.14-slim","org.opencontainers.image.base.digest":$d,"io.github.anym001.ci.apt-upgrade":$u}')"
  jq -nc --argjson l "$labels" --arg c "$3" '{Labels:$l, Created:$c}' >"$work/stub/image-$1.json"
}

setup_stubs
image 2.1.0 "$A" "$old" true
run_freshness latest
check "latest: up to date" "" "$(dispatched)"
check "latest: exit 0" "exit=0" "$(tail -n1 "$work/out")"

setup_stubs
image 2.1.0 "$B" "$recent" true
run_freshness latest
check "latest: base changed -> rebuild, LATEST=true" "v2.1.0:true" "$(dispatched)"

setup_stubs
image 1.2.0 "" "$old" ""
image 2.1.0 "$A" "$old" true
echo "security" >"$work/stub/apt-2.1.0"
run_freshness per-major
check "per-major: missing label + security update" "v1.2.0:false v2.1.0:true" "$(dispatched)"

setup_stubs
image 2.1.0 "$A" "$recent" true
echo "security" >"$work/stub/apt-2.1.0"
run_freshness latest
check "security update but image too young -> wait" "" "$(dispatched)"

setup_stubs
image 2.1.0 "$A" "$old" false
echo "security" >"$work/stub/apt-2.1.0"
run_freshness latest
check "security update, no apt upgrade in Dockerfile -> warn only" "" "$(dispatched)"
check "  ...and says so" 1 "$(grep -c 'does not run apt-get upgrade' "$work/out")"

setup_stubs
image 2.1.0 "$A" "$old" true
echo "regular" >"$work/stub/apt-2.1.0"
run_freshness latest
check "non-security update only -> no rebuild" "" "$(dispatched)"

setup_stubs
image 1.2.0 "$B" "$old" true
run_freshness per-major
check "per-major: one image missing -> other still rebuilt" "v1.2.0:false" "$(dispatched)"
check "  ...and the run fails" "exit=1" "$(tail -n1 "$work/out")"

echo
if ((fails > 0)); then
  echo "$fails test(s) failed"
  exit 1
fi
echo "all tests passed"
