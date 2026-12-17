#!/usr/bin/env bash
# Runs the extension tests of a manifest against a local image.
# Usage: test/run.sh IMAGE PG_MAJOR [SECURITY_LIB] [MANIFEST_DIR]
set -euo pipefail

USAGE="usage: test/run.sh IMAGE PG_MAJOR [SECURITY_LIB] [MANIFEST_DIR]"
IMAGE="${1:?$USAGE}"
PG_MAJOR="${2:?$USAGE}"
SECURITY_LIB="${3:-xatautils}"
MANIFEST_DIR="${4:-docker/custom-postgres}"

cd "$(dirname "$0")/.."
SRC="${MANIFEST_DIR}/extensions.${PG_MAJOR}.json"
CONFIG="$(mktemp)"
NAME="pg-test-${PG_MAJOR}-${SECURITY_LIB}-$$"
trap 'docker rm -f "$NAME" >/dev/null 2>&1 || true; rm -f "$CONFIG"' EXIT

if [ "$SECURITY_LIB" = "xatautils" ]; then
  cp "$SRC" "$CONFIG"
else
  jq --slurpfile lib "docker/custom-postgres/${SECURITY_LIB}.json" --arg major "$PG_MAJOR" '
    (.extensions | map(.name) | index("xatautils")) as $i
    | .extensions[$i] = ($lib[0] | del(.docs_url) | .file_check = "/usr/lib/postgresql/\($major)/lib/\(.name).so")' \
    "$SRC" > "$CONFIG"
fi

psql() { docker exec -i "$NAME" psql -U postgres -v ON_ERROR_STOP=1 "$@"; }

wait_ready() {
  for _ in $(seq 1 30); do
    if docker exec "$NAME" pg_isready >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  echo "Postgres did not become ready" >&2
  docker logs "$NAME" >&2
  return 1
}

echo "== ${IMAGE} (PG ${PG_MAJOR}, ${SECURITY_LIB})"
docker run -d --network none --name "$NAME" -e PGDATA=/var/lib/postgresql/data/pgdata \
  --tmpfs /var/run/postgresql:uid=26,gid=26 "$IMAGE" \
  bash -c '[ -f "$PGDATA/PG_VERSION" ] || initdb --auth-host=trust --encoding=UTF8 >/dev/null; exec postgres' >/dev/null
wait_ready

test "$(docker exec "$NAME" id -u)" = "26"
psql -tAc "SELECT version();"
test "$(psql -tAc "SELECT current_setting('server_version_num')::int / 10000")" = "$PG_MAJOR"
test "$(docker exec "$NAME" dpkg-query -W -f='${Version}' "$SECURITY_LIB")" = \
  "$(jq -r --arg lib "$SECURITY_LIB" '.extensions[] | select(.name == $lib) | .version' "$CONFIG")"

# The locale archive holds every locale of locale.gen and its aliases.
# The counts are those of the published images.
test "$(docker exec "$NAME" sh -c 'localedef --list-archive | wc -l')" = 878
test "$(docker exec "$NAME" sh -c 'locale -a | wc -l')" = 880
psql -tAc "SELECT 'a' < 'b' COLLATE \"en_US.utf8\", 'a' < 'b' COLLATE \"sr_RS.utf8@latin\",
  'a' < 'b' COLLATE \"en_IN\", 'a' < 'b' COLLATE \"C.utf8\", upper('i' COLLATE \"tr_TR\")" | grep -x 't|t|t|t|İ'
test "$(psql -tAc "SELECT count(*) FROM pg_collation WHERE collprovider = 'c'
  AND collname IN ('swedish', 'german', 'ja_JP.eucjp', 'de_DE@euro', 'ru_RU.koi8r')")" = 5

jq -r '.postgres_config[] | "ALTER SYSTEM SET \(.setting) = \(.value|@sh);"' "$CONFIG" | psql -q

PRELOAD="$(jq -r '[.extensions[] | select(.preload_required==true) | "'"'"'\(.name)'"'"'"] | join(",")' "$CONFIG")"
if [ -n "$PRELOAD" ]; then
  psql -qc "ALTER SYSTEM SET shared_preload_libraries TO ${PRELOAD};"
  docker restart "$NAME" >/dev/null
  wait_ready
  psql -tAc "SHOW shared_preload_libraries;"
fi

if jq -e '(.postgres_config_post_restart // []) | length > 0' "$CONFIG" >/dev/null; then
  jq -r '.postgres_config_post_restart[] | "ALTER SYSTEM SET \(.setting) = \(.value|@sh);"' "$CONFIG" | psql -q
  psql -qc "SELECT pg_reload_conf();" >/dev/null
fi

jq -r '.extensions[] | select((.file_check // "") != "") | .file_check' "$CONFIG" | while read -r path; do
  docker exec "$NAME" test -f "$path" || { echo "Missing: $path" >&2; exit 1; }
done

failed=0
while read -r ext; do
  if ! jq -r --arg ext "$ext" '.extensions[] | select(.name == $ext) | .test_commands[]' "$CONFIG" \
      | psql -q >/dev/null 2>"/tmp/${NAME}.err"; then
    echo "FAIL ${ext}: $(tr '\n' ' ' <"/tmp/${NAME}.err")"
    failed=1
  fi
done < <(jq -r '.extensions[] | select(.test_enabled==true) | .name' "$CONFIG")
rm -f "/tmp/${NAME}.err"
[ "$failed" = 0 ] || exit 1
echo "extension tests passed: $(jq '[.extensions[] | select(.test_enabled==true)] | length' "$CONFIG")"

if [ "$SECURITY_LIB" != "xatautils" ]; then
  found="$(docker exec -u root "$NAME" find / -xdev -iname '*xatautils*')"
  settings="$(psql -tAc "SELECT name FROM pg_settings WHERE name ILIKE '%xatautils%' OR setting ILIKE '%xatautils%'")"
  if [ -n "${found}${settings}" ]; then
    echo "xatautils found in the image: ${found} ${settings}" >&2
    exit 1
  fi
fi

docker exec "$NAME" /usr/local/bin/verify-extensions.sh

# Exercise a full backup and restore on an isolated data directory.
docker exec -i "$NAME" bash -eu <<'BACKUP'
work=$(mktemp -d)
export PGHOST="$work" PGPORT=55432 PGDATA="$work/data"
initdb --no-sync >/dev/null
start() { pg_ctl -w -l "$work/log" -o "-k $work -p $PGPORT -c listen_addresses=''" start; }
start
psql -v ON_ERROR_STOP=1 -c 'CREATE TABLE marker AS SELECT 42 AS value'
pg_ctl -w stop
backrest() {
  pgbackrest --stanza=test --pg1-path="$PGDATA" --repo1-path="$work/repo" \
    --log-level-file=off "$@"
}
backrest --no-online stanza-create
backrest --no-online --type=full --repo1-retention-full=1 backup
mv "$PGDATA" "$work/original"
backrest --type=none restore
start
test "$(psql -Atc 'SELECT value FROM marker')" = 42
pg_ctl -w stop
BACKUP
echo "PASS ${IMAGE}"
