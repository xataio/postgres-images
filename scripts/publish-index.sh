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
#   --revision SHA       the commit of the build. With --release, VERSION and
#                        latest do not move when the current VERSION index is
#                        from a later commit. Needs the full git history.
#
# Each release gets a new pinned tag. Never replace a pinned tag.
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
# is_later A B: commit A is a descendant of commit B.
is_later() {
  [ "$1" != "$2" ] && git merge-base --is-ancestor "$2" "$1"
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

if [ "${#SHA_TAGS[@]}" -gt 0 ]; then
  tags=()
  for t in "${SHA_TAGS[@]}"; do tags+=(-t "${REPO}:${t}"); done
  imagetools create "${args[@]}" "${tags[@]}" "${sources[@]}" >&2
  log "tagged ${SHA_TAGS[*]}"
fi

if [ "$RELEASE" = 1 ]; then
  current="$(inspect_raw "${REPO}:${VERSION}")"
  old_revision="$(jq -r '.annotations["org.opencontainers.image.revision"] // empty' <<<"${current:-null}")"
  if [ -n "$REVISION" ] && [ -n "$old_revision" ] && ! git cat-file -e "${old_revision}^{commit}" 2>/dev/null; then
    log "Cannot verify revision ${old_revision} of ${REPO}:${VERSION}. Refusing to move release tags."
    exit 1
  fi
  if [ -n "$REVISION" ] && [ -n "$old_revision" ] && is_later "$old_revision" "$REVISION"; then
    log "older: ${REPO}:${VERSION} is from the later commit ${old_revision}. VERSION and latest stay."
    pinned=""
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
