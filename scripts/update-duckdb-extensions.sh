#!/usr/bin/env bash
# Usage: scripts/update-duckdb-extensions.sh <duckdb-version>   (e.g. v1.4.3)
#
# Rewrites docker/duckdb-extensions/SHA256SUMS for the given DuckDB version,
# keeping its extension names and platforms. Asks MotherDuck for the current
# implementation build, then updates the motherduck_ext_version pin and the
# duckdb-extensions image references to match.
set -euo pipefail

version=${1:?usage: $0 <duckdb-version>}
cd "$(dirname "$0")/.."
sums=docker/duckdb-extensions/SHA256SUMS

md_build=$(curl -fsS -H "x-md-duckdb-version: ${version}" https://api.motherduck.com/extension_version | jq -er .extensionVersion)
[[ ${md_build} == "${version}"-* ]] || { echo "unexpected MotherDuck build ${md_build} for ${version}" >&2; exit 1; }

platforms=$(awk '{split($2, p, "/"); print p[2]}' "${sums}" | sort -u)
names=$(awk '{n = $2; sub(/.*\//, "", n); sub(/\.duckdb_extension$/, "", n); print n}' "${sums}" | grep -v '^motherduck_impl\.' | sort -u)

tmp=$(mktemp -d)
trap 'rm -rf "${tmp}"' EXIT
for platform in ${platforms}; do
    mkdir -p "${tmp}/${version}/${platform}"
    for name in ${names} "motherduck_impl.${md_build}"; do
        case ${name} in
            motherduck_impl.*) host=ext.motherduck.com ;;
            *) host=extensions.duckdb.org ;;
        esac
        path=${version}/${platform}/${name}.duckdb_extension
        curl -fsSL --proto '=https' --retry 5 "https://${host}/${path}.gz" | gzip -dc > "${tmp}/${path}"
    done
done
(cd "${tmp}" && shasum -a 256 "${version}"/*/*.duckdb_extension) > "${sums}"

perl -pi -e "s/^ENV motherduck_ext_version=.*/ENV motherduck_ext_version=${md_build}/" docker/analytics/Dockerfile

# The image tag is derived from SHA256SUMS. A new tag drops the old digest,
# which belongs to the old image.
tag=$(git hash-object "${sums}" | cut -c1-12)
perl -pi -e "s{(duckdb-extensions:)(?!${tag})[0-9a-f]{12}(\@sha256:[0-9a-f]{64})?}{\${1}${tag}}" Makefile docker/analytics/Dockerfile

git diff --stat -- "${sums}" Makefile docker/analytics/Dockerfile
echo "duckdb-extensions tag: ${tag}"
