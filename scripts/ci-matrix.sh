#!/usr/bin/env bash
# Prints the CI matrices from the bake group "ci" as two lines for
# GITHUB_OUTPUT: build= (one entry per target and platform) and publish=
# (one entry per target).
#
# Environment:
#   IMAGE                only this image, e.g. postgres (optional)
#   PG_VERSION_OVERRIDE  build only its major at this PGDG version (optional)
#
# The CloudNativePG smoke test runs on amd64 for each cnpg-postgres-plus major
# and for postgres-18, and on arm64 for cnpg-postgres-plus-18.
set -euo pipefail

cd "$(dirname "$0")/.."
IMAGE="${IMAGE:-}"
MAJOR=""
if [ -n "${PG_VERSION_OVERRIDE:-}" ]; then
  if ! [[ "$PG_VERSION_OVERRIDE" =~ ^[0-9]+\.[0-9]+-[0-9A-Za-z.+~]+$ ]]; then
    echo "invalid PGDG version: ${PG_VERSION_OVERRIDE}" >&2
    exit 1
  fi
  MAJOR="${PG_VERSION_OVERRIDE%%.*}"
  # The tag of the pinned minor must keep the pinned build.
  pinned="$(PG_VERSION_OVERRIDE='' docker buildx bake --print ci 2>/dev/null | jq -r --arg major "$MAJOR" '
    [.target[] | select(.args.PG_MAJOR == $major) | .args.PG_VERSION] | first // empty')"
  if [ "${PG_VERSION_OVERRIDE%%-*}" = "${pinned%%-*}" ] && [ "$PG_VERSION_OVERRIDE" != "$pinned" ]; then
    echo "${PG_VERSION_OVERRIDE} has the minor of the pin ${pinned}. Change the pin in docker-bake.hcl instead." >&2
    exit 1
  fi
fi

targets="$(docker buildx bake --print ci 2>/dev/null | jq -c \
  --arg image "$IMAGE" --arg major "$MAJOR" '
  [.target | to_entries[] | .value as $t | {
    target: .key,
    image: $t.labels["org.opencontainers.image.title"],
    description: $t.labels["org.opencontainers.image.description"],
    major: $t.args.PG_MAJOR,
    version: $t.labels["org.opencontainers.image.version"],
    security_lib: $t.args.SECURITY_LIB,
    manifest_dir: ($t.args.MANIFEST_DIR // "docker/custom-postgres")
  }
  | select($image == "" or .image == $image)
  | select($major == "" or .major == $major)
  # The smoke test reads the manifests in docker/custom-postgres.
  | .smoke = (.manifest_dir == "docker/custom-postgres"
              and (.image == "cnpg-postgres-plus" or .target == "postgres-18"))]')"

if [ "$(jq length <<<"$targets")" = 0 ]; then
  echo "no target for image '${IMAGE}' and major '${MAJOR}'" >&2
  exit 1
fi

platforms='[
  {"platform": "linux/amd64", "arch": "amd64", "runner": "ubuntu-24.04"},
  {"platform": "linux/arm64", "arch": "arm64", "runner": "ubuntu-24.04-arm"}
]'
echo "build=$(jq -c --argjson p "$platforms" \
  '{include: [.[] as $t | $p[] | $t + .
    | .smoke = ($t.smoke and (.arch == "amd64" or $t.target == "cnpg-postgres-plus-18"))]}' <<<"$targets")"
echo "publish=$(jq -c '{include: [.[] | del(.smoke)]}' <<<"$targets")"
