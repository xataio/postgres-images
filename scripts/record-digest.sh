#!/usr/bin/env bash
# Checks that a pushed image has the layers of the tested local image, and
# writes the digest file that scripts/publish-index.sh reads.
#
# Usage: scripts/record-digest.sh LOCAL_IMAGE REPO DIGEST PLATFORM OUT
set -euo pipefail

USAGE="usage: record-digest.sh LOCAL_IMAGE REPO DIGEST PLATFORM OUT"
LOCAL="${1:?$USAGE}" REPO="${2:?$USAGE}" DIGEST="${3:?$USAGE}"
PLATFORM="${4:?$USAGE}" OUT="${5:?$USAGE}"

[[ "$DIGEST" =~ ^sha256:[0-9a-f]{64}$ ]] || { echo "invalid digest: ${DIGEST}" >&2; exit 1; }
tested="$(docker image inspect "$LOCAL" --format '{{json .RootFS.Layers}}' | jq -c .)"
pushed="$(docker buildx imagetools inspect "${REPO}@${DIGEST}" --format '{{json .Image}}' \
  | jq -c --arg p "$PLATFORM" 'if has("rootfs") then .rootfs.diff_ids else .[$p].rootfs.diff_ids end')"
if [ "$tested" != "$pushed" ]; then
  echo "${REPO}@${DIGEST} does not have the layers of the tested image ${LOCAL}" >&2
  exit 1
fi
jq -n --arg platform "$PLATFORM" --arg digest "$DIGEST" \
  '{platform: $platform, digest: $digest}' > "$OUT"
cat "$OUT"
