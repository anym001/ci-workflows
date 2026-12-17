#!/usr/bin/env bash
# Decide which published images need a rebuild and dispatch it.
#
# For each tracked release of the calling repository, the published image
# ($IMAGE:<version>) is rebuilt when
#   1. its base image changed upstream (label org.opencontainers.image.base.digest
#      differs from the base tag's current digest), or carries no base label yet;
#   2. Debian security updates are pending inside it and its Dockerfile runs
#      apt-get upgrade (label io.github.anym001.ci.apt-upgrade=true), so a
#      rebuild actually installs them. Images younger than MIN_AGE_HOURS are
#      left alone, which keeps a lagging mirror from causing rebuild loops.
#
# The rebuild is a workflow_dispatch of BUILD_WORKFLOW with the inputs
# VERSION (release tag), LATEST and REBUILD=true.
#
# Env: IMAGE, BUILD_WORKFLOW, TRACK (latest|per-major), REF, MIN_AGE_HOURS,
#      PLATFORM, DRY_RUN, GH_TOKEN, GITHUB_REPOSITORY, GITHUB_ACTOR.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=../../lib/registry.sh
source "$here/../../lib/registry.sh"

: "${IMAGE:?IMAGE not set}" "${BUILD_WORKFLOW:?BUILD_WORKFLOW not set}"
: "${GITHUB_REPOSITORY:?}" "${GH_TOKEN:?}" "${REF:?REF not set}"
TRACK="${TRACK:-latest}"
MIN_AGE_HOURS="${MIN_AGE_HOURS:-12}"
PLATFORM="${PLATFORM:-linux/amd64}"
DRY_RUN="${DRY_RUN:-false}"
SUMMARY="${GITHUB_STEP_SUMMARY:-/dev/null}"
LABEL_APT="io.github.anym001.ci.apt-upgrade"

case "$TRACK" in latest | per-major) ;; *)
  echo "::error::TRACK must be 'latest' or 'per-major' (got '$TRACK')" >&2
  exit 1
  ;;
esac

ensure_skopeo

# Private GHCR packages need credentials; public ones accept them too.
creds=()
if [[ "$IMAGE" == ghcr.io/* ]]; then
  creds=(--creds "${GITHUB_ACTOR:-x}:$GH_TOKEN")
  docker login ghcr.io -u "${GITHUB_ACTOR:-x}" --password-stdin <<<"$GH_TOKEN" >/dev/null
fi

# --- Which versions to check ------------------------------------------------
# Published, non-prerelease releases whose tag is a plain version (v1.2.3,
# 30.0, ...). Lines are "<version> <tag>", sorted ascending by version.
releases="$(gh api "repos/$GITHUB_REPOSITORY/releases?per_page=100" \
  --jq '.[] | select((.draft or .prerelease) | not) | .tag_name')"
sorted="$(while read -r tag; do
  if [[ "$tag" =~ ^v?[0-9]+(\.[0-9]+)*$ ]]; then
    printf '%s %s\n' "${tag#v}" "$tag"
  fi
done <<<"$releases" | sort -V -k1,1)"

if [[ -z "$sorted" ]]; then
  echo "No releases found; nothing to check."
  exit 0
fi

newest="$(tail -n1 <<<"$sorted" | cut -d' ' -f1)"
if [[ "$TRACK" == latest ]]; then
  selected="$(tail -n1 <<<"$sorted")"
else
  # Newest release per major: the input is ascending, so the last one wins.
  selected="$(awk '{ split($1, v, "."); last[v[1]] = $0; order[v[1]] = NR }
    END { for (m in last) print order[m], last[m] }' <<<"$sorted" | sort -n | cut -d' ' -f2-)"
fi

# --- Checks -----------------------------------------------------------------
# pending_security REF: print the packages with a pending Debian security
# update inside the image, one per line. Non-zero if the check could not run.
pending_security() {
  local ref="$1" out rc=0
  out="$(mktemp)"
  docker run --rm --pull always --platform "$PLATFORM" --user 0 --entrypoint sh "$ref" -c '
    command -v apt-get >/dev/null 2>&1 || exit 0
    apt-get update -qq >/dev/null 2>&1 || exit 3
    apt-get -s upgrade 2>/dev/null' </dev/null >"$out" 2>/dev/null || rc=$?
  if ((rc != 0)); then
    rm -f "$out"
    return 1
  fi
  awk '/^Inst / && /-security/ { print $2 }' "$out"
  rm -f "$out"
}

now="$(date -u +%s)"
rebuild=()
errors=0
{
  echo "### Image freshness: \`$IMAGE\`"
  echo
  echo "| Version | Result | Reason |"
  echo "|---|---|---|"
} >>"$SUMMARY"

while read -r version tag; do
  ref="$IMAGE:$version"
  os="${PLATFORM%%/*}"
  arch="${PLATFORM#*/}"
  arch="${arch%%/*}"

  if ! info="$(skopeo inspect --retry-times 3 "${creds[@]}" \
    --override-os "$os" --override-arch "$arch" "docker://$ref")"; then
    echo "::warning::$version: could not inspect $ref, skipping"
    echo "| $version | ⚠️ skipped | could not inspect image |" >>"$SUMMARY"
    errors=$((errors + 1))
    continue
  fi

  base_name="$(jq -r '.Labels["org.opencontainers.image.base.name"] // empty' <<<"$info")"
  base_digest="$(jq -r '.Labels["org.opencontainers.image.base.digest"] // empty' <<<"$info")"
  apt_upgrade="$(jq -r --arg l "$LABEL_APT" '.Labels[$l] // empty' <<<"$info")"
  created="$(jq -r '.Created // empty' <<<"$info")"
  created_s="$(date -u -d "$created" +%s 2>/dev/null || echo 0)"
  age_h=$(((now - created_s) / 3600))

  reason=""
  if [[ -z "$base_name" ]]; then
    reason="no base image label (built before freshness tracking)"
  else
    if ! current="$(platform_digest "$base_name" "$PLATFORM")"; then
      echo "::warning::$version: could not resolve $base_name, skipping"
      echo "| $version | ⚠️ skipped | could not resolve base $base_name |" >>"$SUMMARY"
      errors=$((errors + 1))
      continue
    fi
    if [[ "$current" != "$base_digest" ]]; then
      reason="base image $base_name updated (${base_digest:0:19} → ${current:0:19})"
    fi
  fi

  if [[ -z "$reason" ]]; then
    if ! pending="$(pending_security "$ref")"; then
      echo "::warning::$version: could not check Debian security updates"
      echo "| $version | ⚠️ skipped | apt check failed |" >>"$SUMMARY"
      errors=$((errors + 1))
      continue
    fi
    if [[ -n "$pending" ]]; then
      pkgs="$(tr '\n' ' ' <<<"$pending" | sed 's/ $//')"
      count="$(wc -l <<<"$pending")"
      if [[ "$apt_upgrade" != true ]]; then
        echo "::warning::$version: $count Debian security update(s) pending ($pkgs), but the Dockerfile does not run apt-get upgrade, so a rebuild would not install them"
      elif ((age_h < MIN_AGE_HOURS)); then
        echo "$version: $count security update(s) pending, but image is only ${age_h}h old (min ${MIN_AGE_HOURS}h)"
      else
        reason="$count Debian security update(s): $pkgs"
      fi
    fi
  fi

  if [[ -n "$reason" ]]; then
    echo "$version: rebuild — $reason"
    echo "| $version | 🔁 rebuild | $reason |" >>"$SUMMARY"
    rebuild+=("$version $tag")
  else
    echo "$version: up to date (${age_h}h old)"
    echo "| $version | ✅ up to date | ${age_h}h old |" >>"$SUMMARY"
  fi
done <<<"$selected"

# --- Dispatch ---------------------------------------------------------------
for entry in "${rebuild[@]}"; do
  read -r version tag <<<"$entry"
  latest=false
  [[ "$version" == "$newest" ]] && latest=true
  echo "Dispatching $BUILD_WORKFLOW on $REF: VERSION=$tag LATEST=$latest REBUILD=true"
  if [[ "$DRY_RUN" == true ]]; then
    echo "  (dry run, not dispatched)"
    continue
  fi
  gh api -X POST "repos/$GITHUB_REPOSITORY/actions/workflows/$BUILD_WORKFLOW/dispatches" \
    -f "ref=$REF" -f "inputs[VERSION]=$tag" -f "inputs[LATEST]=$latest" -f "inputs[REBUILD]=true"
done

if ((errors > 0)); then
  echo "::error::$errors version(s) could not be checked"
  exit 1
fi
