#!/usr/bin/env bash
# Creates the multi-platform index of one image from the per-platform digests
# and tags it.
#
# Usage: scripts/publish-index.sh [options] REPO VERSION DIGEST_DIR
#
#   REPO        e.g. ghcr.io/xataio/postgres-images/postgres
#   VERSION     the Postgres version, e.g. 18.7
#   DIGEST_DIR  one *.json file per platform:
#               {"platform": "linux/amd64", "digest": "sha256:..."}
#
# Options:
#   --sha-tag TAG        also tag the index TAG (repeatable)
#   --release            move VERSION and mint the pinned tag VERSION-<UTC time>
#   --latest             with --release, also move latest
#   --annotation K=V     index annotation (repeatable)
#   --now TIME           the UTC time of the pinned tag, as 20261122T164807Z
#   --platforms LIST     the platforms that DIGEST_DIR must hold, no more and no
#                        less (default linux/amd64,linux/arm64)
#   --revision SHA       the commit of the build. With --release, skip all
#                        tags if VERSION or the requested latest is newer.
#                        Needs the full git history.
#
# Reuse the pin on a retry. Never replace a pinned tag.
# Print pinned= for GITHUB_OUTPUT. Leave it empty for a superseded run.
set -euo pipefail

SHA_TAGS=()
ANNOTATIONS=()
RELEASE=0
LATEST=0
PLATFORMS="linux/amd64,linux/arm64"
REVISION=""
NOW="$(date -u +%Y%m%dT%H%M%SZ)"
while [ $# -gt 0 ]; do
  case "$1" in
    --sha-tag) SHA_TAGS+=("$2"); shift 2 ;;
    --release) RELEASE=1; shift ;;
    --latest) LATEST=1; shift ;;
    --annotation) ANNOTATIONS+=("$2"); shift 2 ;;
    --now) NOW="$2"; shift 2 ;;
    --revision) REVISION="$2"; shift 2 ;;
    --platforms) PLATFORMS="$2"; shift 2 ;;
    -*) echo "unknown option: $1" >&2; exit 2 ;;
    *) break ;;
  esac
done
REPO="${1:?usage: publish-index.sh [options] REPO VERSION DIGEST_DIR}"
VERSION="${2:?usage: publish-index.sh [options] REPO VERSION DIGEST_DIR}"
DIR="${3:?usage: publish-index.sh [options] REPO VERSION DIGEST_DIR}"

log() { echo "$*" >&2; }
imagetools() { docker buildx imagetools "$@"; }
ERR="$(mktemp)"
trap 'rm -f "$ERR"' EXIT
# inspect_raw REF prints the manifest of REF, or nothing when REF does not
# exist. It fails on any other error, such as a rate limit or a denied login.
inspect_raw() {
  if imagetools inspect --raw "$1" 2>"$ERR"; then return 0; fi
  if [ "$(cat "$ERR")" = "ERROR: $1: not found" ]; then return 0; fi
  log "cannot read $1: $(cat "$ERR")"
  return 1
}
# Check both moving tags before writing any tag. GitHub keeps the run
# number on retries, but increments it for a weekly build of the same SHA.
check_order() {
  local tag="$1" index="${2:-null}" rev run
  rev="$(jq -r '.annotations["org.opencontainers.image.revision"] // empty' <<<"$index")"
  [ -n "$REVISION" ] && [ -n "$rev" ] || return 0
  if ! git cat-file -e "${rev}^{commit}" 2>/dev/null; then
    log "Cannot verify revision ${rev} of ${REPO}:${tag}. Refusing to move release tags."
    exit 1
  fi
  if [ "$rev" = "$REVISION" ]; then
    [ -n "${GITHUB_RUN_NUMBER:-}" ] || return 0
    run="$(jq -r '.annotations["io.xata.run-number"] // 0 | tonumber' <<<"$index")"
    [ "$run" -gt "$GITHUB_RUN_NUMBER" ] || return 0
  elif ! git merge-base --is-ancestor "$REVISION" "$rev"; then
    return 0
  fi
  log "${REPO}:${tag} is from a newer build. Skipping publication."
  echo 'pinned='
  exit 0
}
shopt -s nullglob
files=("$DIR"/*.json)
[ "${#files[@]}" -gt 0 ] || { log "no digest files in ${DIR}"; exit 1; }
platforms="$(jq -s -c 'sort_by(.platform)' "${files[@]}")"
have="$(jq -r '[.[].platform] | join(",")' <<<"$platforms")"
want="$(tr ',' '\n' <<<"$PLATFORMS" | sort | paste -sd, -)"
if [ "$have" != "$want" ]; then
  log "the digest files are for ${have:-no platform}, want ${want}. Refusing to create an index."
  exit 1
fi
sources=()
while read -r d; do sources+=("${REPO}@${d}"); done < <(jq -r '.[].digest' <<<"$platforms")
args=()
for a in "${ANNOTATIONS[@]}"; do args+=(--annotation "index:${a}"); done
if [ -n "$REVISION" ]; then
  args+=(--annotation "index:org.opencontainers.image.revision=${REVISION}")
  if [ "$RELEASE" = 1 ] && [ "$(git rev-parse --is-shallow-repository)" != false ]; then
    log "--revision needs the full git history"
    exit 1
  fi
fi

if [ "$RELEASE" = 1 ]; then
  if [ -n "${GITHUB_RUN_NUMBER:-}" ]; then
    args+=(--annotation "index:io.xata.run-number=${GITHUB_RUN_NUMBER}")
  fi
  current="$(inspect_raw "${REPO}:${VERSION}")"
  check_order "$VERSION" "$current"
  if [ "$LATEST" = 1 ]; then
    latest="$(inspect_raw "${REPO}:latest")"
    check_order latest "$latest"
  fi
fi

if [ "${#SHA_TAGS[@]}" -gt 0 ]; then
  tags=()
  for t in "${SHA_TAGS[@]}"; do tags+=(-t "${REPO}:${t}"); done
  imagetools create "${args[@]}" "${tags[@]}" "${sources[@]}" >&2
  log "tagged ${SHA_TAGS[*]}"
fi

# Buildx flattens the platform indexes, including their attestations.
# Compare the resulting manifests, not the input index digests or SHA.
find_matching_pin() {
  local pin candidate published previous
  pinned=""
  pin="$(jq -r '.annotations["io.xata.pinned-tag"] // empty' <<<"${current:-null}")"
  [ -n "$pin" ] || return 0
  # A new run must advance the ordering metadata even for identical images.
  if [ -n "${GITHUB_RUN_NUMBER:-}" ]; then
    jq -e --arg run "$GITHUB_RUN_NUMBER" --arg rev "$REVISION" '
      .annotations["io.xata.run-number"] == $run and
      (.annotations["org.opencontainers.image.revision"] // "") == $rev
    ' <<<"$current" >/dev/null || return 0
  fi
  published="$(jq -c '[.manifests[].digest] | sort' <<<"$current")"
  candidate="$(imagetools create --dry-run "${args[@]}" "${sources[@]}" | jq -c '[.manifests[].digest] | sort')"
  [ "$published" = "$candidate" ] || return 0
  previous="$(inspect_raw "${REPO}:${pin}")"
  [ "$previous" = "$current" ] || return 0
  pinned="$pin"
}

if [ "$RELEASE" = 1 ]; then
  find_matching_pin
  if [ -n "$pinned" ]; then
    # A partial push may have missed the last tag.
    if [ "$LATEST" = 1 ] && [ "$latest" != "$current" ]; then
      imagetools create -t "${REPO}:latest" "${REPO}:${pinned}" >&2
    fi
    log "unchanged: ${REPO}:${VERSION} keeps ${pinned}"
  else
    pinned="${VERSION}-${NOW}"
    existing="$(inspect_raw "${REPO}:${pinned}")"
    if [ -n "$existing" ]; then
      log "${REPO}:${pinned} exists. Refusing to overwrite a pinned tag."
      exit 1
    fi
    tags=(-t "${REPO}:${VERSION}" -t "${REPO}:${pinned}")
    [ "$LATEST" = 1 ] && tags+=(-t "${REPO}:latest")
    imagetools create "${args[@]}" --annotation "index:io.xata.pinned-tag=${pinned}" \
      "${tags[@]}" "${sources[@]}" >&2
    log "released ${REPO}:${VERSION} as ${pinned}"
  fi
  echo "pinned=${pinned}"
fi
