# shellcheck shell=bash
# Registry helpers shared by the actions in this repository. Both sides of the
# freshness contract (base-image at build time, image-freshness at check time)
# resolve digests through these functions, so their results compare 1:1.

# normalize_ref REF
# Print REF fully qualified: "debian:stable-slim" -> "docker.io/library/debian:stable-slim".
# A reference without tag or digest gets ":latest", as docker would pull it.
normalize_ref() {
  local ref="$1" first
  if [[ "$ref" != */* ]]; then
    ref="docker.io/library/$ref"
  else
    first="${ref%%/*}"
    if [[ "$first" != *.* && "$first" != *:* && "$first" != localhost ]]; then
      ref="docker.io/$ref"
    fi
  fi
  if [[ "$ref" != *@* && "${ref##*/}" != *:* ]]; then
    ref="$ref:latest"
  fi
  printf '%s\n' "$ref"
}

# platform_digest REF [OS/ARCH[/VARIANT]]
# Print the digest of REF's manifest for one platform (default linux/amd64).
# For a multi-platform index that is the matching entry's digest, so a
# rebuild upstream for another architecture does not count as a change here.
platform_digest() {
  local ref="$1" platform="${2:-linux/amd64}" os arch variant="" tmp digest
  os="${platform%%/*}"
  arch="${platform#*/}"
  if [[ "$arch" == */* ]]; then
    variant="${arch#*/}"
    arch="${arch%%/*}"
  fi

  tmp="$(mktemp)"
  if ! skopeo inspect --retry-times 3 --raw "docker://$ref" >"$tmp"; then
    rm -f "$tmp"
    return 1
  fi

  if jq -e '.manifests' "$tmp" >/dev/null 2>&1; then
    digest="$(jq -r --arg os "$os" --arg arch "$arch" --arg variant "$variant" '
      [.manifests[]
        | select(.platform.os == $os and .platform.architecture == $arch
                 and ($variant == "" or .platform.variant == $variant))
      ][0].digest // empty' "$tmp")"
  else
    # Single-platform image: the digest is that of the manifest itself.
    digest="$(skopeo manifest-digest "$tmp")"
  fi
  rm -f "$tmp"

  [[ "$digest" =~ ^sha256:[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$digest"
}

# ensure_skopeo: GitHub's Ubuntu runners ship skopeo; install it if one does not.
ensure_skopeo() {
  command -v skopeo >/dev/null 2>&1 && return 0
  sudo apt-get update -qq && sudo apt-get install -y -qq skopeo >/dev/null
}
