ARG PG_DUCKDB_PKG=scratch
ARG DUCKDB_EXTENSIONS=scratch
ARG BASE=debian:bookworm-slim

# Postgres from PGDG on Debian. Same layout as the CloudNativePG minimal image.
FROM ${BASE} AS base
ARG PG_MAJOR
ARG PG_VERSION
ENV PATH="/usr/lib/postgresql/${PG_MAJOR}/bin:${PATH}"
RUN <<EOF
#!/bin/bash
set -euxo pipefail
. /etc/os-release
apt-get update
apt-get upgrade -y
apt-get install -y --no-install-recommends postgresql-common ca-certificates gnupg \
    systemd-standalone-sysusers systemd-standalone-tmpfiles
/usr/share/postgresql-common/pgdg/apt.postgresql.org.sh -y -c "${PG_MAJOR}"
# The archive keeps every PGDG version, so a pin does not go stale.
echo "deb [signed-by=/usr/share/postgresql-common/pgdg/apt.postgresql.org.asc] https://apt-archive.postgresql.org/pub/repos/apt ${VERSION_CODENAME}-pgdg-archive main" \
    > /etc/apt/sources.list.d/pgdg-archive.list
apt-get update
apt-get install -y --no-install-recommends -o Dpkg::Options::="--force-confdef" -o Dpkg::Options::="--force-confold" postgresql-common
sed -ri 's/#(create_main_cluster) .*$/\1 = false/' /etc/postgresql-common/createcluster.conf
# ssl-cert generates a snakeoil key and certificate at install. CloudNativePG
# supplies its own.
find /etc/ssl/certs -maxdepth 1 -lname ssl-cert-snakeoil.pem -delete
rm /etc/ssl/certs/ssl-cert-snakeoil.pem /etc/ssl/private/ssl-cert-snakeoil.key
apt-get install -y --no-install-recommends libsasl2-modules libldap-common \
    "postgresql-${PG_MAJOR}=${PG_VERSION}" "postgresql-client-${PG_MAJOR}=${PG_VERSION}"
apt-get purge -y --auto-remove -o APT::AutoRemove::RecommendsImportant=false gnupg
rm -rf /var/lib/apt/lists/* /var/cache/* /var/log/*
usermod -u 26 postgres
EOF
USER 26

# jq and curl for the stages that read the manifest and download packages.
FROM ${BASE} AS tools
RUN apt-get update && apt-get install -y --no-install-recommends jq ca-certificates curl \
    && rm -rf /var/lib/apt/lists/*

# Reads the extension manifest. The later steps mount only the directory they
# need: install/, lib/ (security library) or image/ (last layer).
FROM tools AS plan
ARG PG_MAJOR
ARG SECURITY_LIB=xatautils
ARG MANIFEST_DIR=docker/custom-postgres
COPY ${MANIFEST_DIR}/extensions.${PG_MAJOR}.json /in/extensions.json
COPY docker/custom-postgres/pgprivs.json /in/pgprivs.json
RUN <<EOF
#!/bin/bash
set -euxo pipefail
mkdir -p /out/install /out/lib /out/image
if [ "${SECURITY_LIB}" = "xatautils" ]; then
  cp /in/extensions.json /tmp/extensions.json
else
  jq --slurpfile lib "/in/${SECURITY_LIB}.json" --arg major "${PG_MAJOR}" '
    (.extensions | map(.name) | index("xatautils")) as $i
    | if $i == null then error("no xatautils entry to replace") else . end
    | .extensions[$i] = ($lib[0] | .file_check = "/usr/lib/postgresql/\($major)/lib/\(.name).so")' \
    /in/extensions.json > /tmp/extensions.json
fi
jq -r '.extensions[] | select((.package // "") | startswith("percona-") | not)
       | select((.package_version // "") != "") | "\(.package)=\(.package_version)"' \
    /tmp/extensions.json | sort -u > /out/install/packages.txt
jq -r '.extensions[] | select(.name=="pg_stat_monitor") | .package_version | sub("^[0-9]+:"; "")' \
    /tmp/extensions.json > /out/install/pg-stat-monitor-version
jq -r --arg lib "${SECURITY_LIB}" '.extensions[] | select(.name==$lib) | .version' \
    /tmp/extensions.json > /out/lib/version
test -s /out/lib/version
cp /out/lib/version /out/image/security-lib-version
jq -r '.extensions[] | [.name, .version, (if .sql == false then "module" else "sql" end)] | join(" ")' \
    /tmp/extensions.json > /out/image/extensions-versions.txt
EOF

# Downloads pg_stat_monitor from the Percona repository.
FROM tools AS fetch-pg-stat-monitor
ARG PG_MAJOR
ARG TARGETARCH
RUN --mount=type=bind,from=plan,source=/out/install/pg-stat-monitor-version,target=/version <<EOF
#!/bin/bash
set -euo pipefail
mkdir -p /out
psm="$(cat /version)"
if [ -n "${psm}" ]; then
  name="percona-pg-stat-monitor${PG_MAJOR}_${psm}_${TARGETARCH}.deb"
  curl -fsSL --retry 5 -o /out/pg-stat-monitor.deb \
    "https://repo.percona.com/ppg-${PG_MAJOR}/apt/pool/main/p/percona-pg-stat-monitor/${name}"
  test "$(dpkg-deb -f /out/pg-stat-monitor.deb Package)" = "percona-pg-stat-monitor${PG_MAJOR}"
  test "$(dpkg-deb -f /out/pg-stat-monitor.deb Version | sed 's/^[0-9]*://')" = "$psm"
fi
EOF

# Downloads the security library from the private pgprivs release.
FROM tools AS fetch-security-lib
ARG PG_MAJOR
ARG SECURITY_LIB=xatautils
ARG TARGETARCH
RUN --mount=type=secret,id=github_token,required=true \
    --mount=type=bind,from=plan,source=/out/lib,target=/plan <<EOF
#!/bin/bash
set -euo pipefail
. /etc/os-release
mkdir -p /out
tag="v$(cat /plan/version)"
asset="${SECURITY_LIB}-${tag}-pg${PG_MAJOR}-${TARGETARCH}-${VERSION_CODENAME}-linux-gnu.deb"
token="$(cat /run/secrets/github_token)"
url="$(curl -fsSL --retry 5 -H "Authorization: token ${token}" -H "Accept: application/vnd.github+json" \
        "https://api.github.com/repos/ClickHouse/pgprivs/releases/tags/${tag}" \
      | jq -r --arg n "${asset}" '.assets[] | select(.name==$n) | .url')"
if [ -z "${url}" ]; then echo "asset ${asset} not found in release ${tag}" >&2; exit 1; fi
curl -fsSL --retry 5 -H "Authorization: token ${token}" -H "Accept: application/octet-stream" \
    -o /out/security-lib.deb "${url}"
EOF

FROM base AS standard
ARG PG_MAJOR
ARG PGBACKREST_VERSION
ARG POSTGIS_CLI_VERSION
USER root
# The slow layer. It must not read the build ID or the security library.
RUN --mount=type=bind,from=plan,source=/out/install,target=/plan \
    --mount=type=bind,from=fetch-pg-stat-monitor,source=/out,target=/fetch \
    --mount=type=bind,source=docker/custom-postgres/harden-ip4r-scripts.sh,target=/harden-ip4r-scripts.sh <<EOF
#!/bin/bash
set -euxo pipefail
apt-get update
pkgs="$(cat /plan/packages.txt)"
for pkg in ${pkgs}; do
  if apt-cache show "${pkg%%=*}-scripts=${pkg#*=}" >/dev/null 2>&1; then
    pkgs="${pkgs} ${pkg%%=*}-scripts=${pkg#*=}"
  fi
done
debs=""
if [ -f /fetch/pg-stat-monitor.deb ]; then debs="/fetch/pg-stat-monitor.deb"; fi
# An extension can require a newer minor. Keep the server and client at
# the requested version because Bake uses it for the image tag.
apt-get install -y --no-install-recommends locales locales-all \
    "postgresql-${PG_MAJOR}=${PG_VERSION}" "postgresql-client-${PG_MAJOR}=${PG_VERSION}" \
    ${pkgs} "postgis=${POSTGIS_CLI_VERSION}" "pgbackrest=${PGBACKREST_VERSION}" ${debs}
for pkg in "postgresql-${PG_MAJOR}" "postgresql-client-${PG_MAJOR}"; do
  installed="$(dpkg-query -W -f='${Version}' "$pkg")"
  if [ "$installed" != "$PG_VERSION" ]; then
    echo "Expected ${pkg}=${PG_VERSION}, got ${installed}" >&2
    exit 1
  fi
done
# Enable each "# <locale> <charmap>" line, not the comment text above them.
# The archive adds locale names that the locales-all directories lack, and
# initdb makes a collation for each name.
sed -i -E 's/^# ([^ ]+ [^ ]+)$/\1/' /etc/locale.gen
# locale-gen, but the slow compile runs in parallel. The archive gets the
# locales in locale.gen order, so it is the same file as from locale-gen.
rm -f /usr/lib/locale/locale-archive
mkdir /tmp/locales
grep -E '^[^#]' /etc/locale.gen | xargs -L 1 -P "$(( $(nproc) < 8 ? $(nproc) : 8 ))" sh -c '
  in="$0"
  if [ ! -e "/usr/share/i18n/locales/$0" ]; then
    base="${0%%.*}"; base="${base%%@*}"; at="${0#*@}"; [ "$at" = "$0" ] && at= || at="@$at"
    in="$base$at"
  fi
  localedef -i "$in" -c -f "$1" -A /usr/share/locale/locale.alias --no-archive "/tmp/locales/$0"'
grep -E '^[^#]' /etc/locale.gen | while read -r name _; do
  localedef --add-to-archive -A /usr/share/locale/locale.alias "/tmp/locales/${name}" >/dev/null
done
rm -rf /tmp/locales
bash /harden-ip4r-scripts.sh "/usr/share/postgresql/${PG_MAJOR}/extension"
command -v shp2pgsql pgsql2shp raster2pgsql
pgbackrest version
rm -f /etc/apt/sources.list.d/pgdg*
rm -rf /var/lib/apt/lists/* /var/cache/* /var/log/*
EOF
# The security library and the files with the build go in last, so the images
# that differ only in them share the layers above.
ARG SECURITY_LIB=xatautils
RUN --mount=type=bind,from=plan,source=/out/image,target=/image \
    --mount=type=bind,from=fetch-security-lib,source=/out,target=/fetch \
    --mount=type=bind,source=scripts/verify-extensions.sh,target=/verify-extensions.sh <<EOF
#!/bin/bash
set -euxo pipefail
dpkg -i /fetch/security-lib.deb
test "$(dpkg-query -W -f='${Version}' "${SECURITY_LIB}")" = "$(cat /image/security-lib-version)"
install -m 0644 /image/extensions-versions.txt /usr/local/share/extensions-versions.txt
install -m 0755 /verify-extensions.sh /usr/local/bin/verify-extensions.sh
rm -rf /var/log/*
EOF
USER 26

FROM ${PG_DUCKDB_PKG} AS pg_duckdb_pkg
FROM ${DUCKDB_EXTENSIONS} AS duckdb_extensions
FROM standard AS analytics
USER root
RUN --mount=from=pg_duckdb_pkg,source=/,target=/pg-duckdb-pkg \
    dpkg -i /pg-duckdb-pkg/pg-duckdb.deb
COPY --from=duckdb_extensions / /usr/local/lib/duckdb/extensions/
ENV motherduck_ext_version=v1.4.3-2026-01-251
USER 26
