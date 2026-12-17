#!/usr/bin/env bash
# Resolve the base image of a Dockerfile's final stage and emit the labels
# image-freshness reads back. Inputs via env: DOCKERFILE, BUILD_ARGS
# (newline-separated NAME=VALUE), PLATFORM. Writes name, digest, labels to
# $GITHUB_OUTPUT.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/registry.sh
source "$here/../../lib/registry.sh"

: "${DOCKERFILE:?DOCKERFILE not set}"
PLATFORM="${PLATFORM:-linux/amd64}"
LABEL_PREFIX="io.github.anym001.ci"

args=()
while IFS= read -r line; do
  line="${line#"${line%%[![:space:]]*}"}"
  [[ -n "$line" ]] && args+=("$line")
done <<<"${BUILD_ARGS:-}"

parsed="$(python3 "$here/parse_dockerfile.py" "$DOCKERFILE" "${args[@]}")"
raw_name="$(jq -r '.name' <<<"$parsed")"
apt_upgrade="$(jq -r '.apt_upgrade' <<<"$parsed")"

name=""
digest=""
if [[ -n "$raw_name" ]]; then
  ensure_skopeo
  name="$(normalize_ref "$raw_name")"
  if ! digest="$(platform_digest "$name" "$PLATFORM")"; then
    echo "::error::Could not resolve the $PLATFORM digest of $name" >&2
    exit 1
  fi
  echo "Base image: $name@$digest (apt upgrade in Dockerfile: $apt_upgrade)"
else
  echo "Final stage is FROM scratch: no base image to track."
fi

{
  echo "name=$name"
  echo "digest=$digest"
  echo "apt-upgrade=$apt_upgrade"
  echo "labels<<__LABELS__"
  if [[ -n "$name" ]]; then
    echo "org.opencontainers.image.base.name=$name"
    echo "org.opencontainers.image.base.digest=$digest"
  fi
  echo "$LABEL_PREFIX.apt-upgrade=$apt_upgrade"
  echo "__LABELS__"
} >>"$GITHUB_OUTPUT"
