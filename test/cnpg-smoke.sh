#!/usr/bin/env bash
# Runs an image as a CloudNativePG operand on a disposable kind cluster.
#
# Usage: test/cnpg-smoke.sh [--old IMAGE] [--keep] IMAGE PG_MAJOR [SECURITY_LIB] [MANIFEST_DIR]
#
#   --old IMAGE  also start a cluster on IMAGE, then change it to IMAGE and
#                compare the data, extensions and collations
#   --keep       keep the kind cluster and namespaces
#
# CNPG_VERSION selects another CloudNativePG release. Its manifest is then not
# checked against a hash unless CNPG_MANIFEST_SHA256 is set.
#
# KIND_NAME and KIND_KUBECONFIG select an existing kind cluster. The script
# does not delete a cluster that it did not create.
set -euo pipefail

# A new CNPG_VERSION needs a new manifest hash and operator image digest.
# renovate: datasource=github-releases depName=cloudnative-pg/cloudnative-pg extractVersion=^v(?<version>.+)$
CNPG_DEFAULT_VERSION=1.28.0
CNPG_DEFAULT_SHA256=b7f53dd5353ef2e0d8c67006645ab632d68f961053c220449337c8ea5751735e
CNPG_DEFAULT_IMAGE_DIGEST=sha256:34198e85b6e6dd81471cb1c3ee222ca5231b685220e7ae38a634d35ed4826a40
CNPG_VERSION="${CNPG_VERSION:-$CNPG_DEFAULT_VERSION}"
CNPG_MANIFEST="https://github.com/cloudnative-pg/cloudnative-pg/releases/download/v${CNPG_VERSION}/cnpg-${CNPG_VERSION}.yaml"
# renovate: datasource=docker depName=kindest/node
KIND_IMAGE="${KIND_IMAGE:-kindest/node:v1.37.0@sha256:a1ed56cfb0e7b93589bdf97c8cd566405a265939e3620fc4f5de89adff580ae5}"
TIMEOUT="${TIMEOUT:-900}"

OLD_IMAGE=""
KEEP=0
while [ $# -gt 0 ]; do
  case "$1" in
    --old)
      case "${2:-}" in ""|-*) echo "--old needs an IMAGE" >&2; exit 2 ;; esac
      OLD_IMAGE="$2"; shift 2 ;;
    --keep) KEEP=1; shift ;;
    -h|--help) sed -n '2,14p' "$0"; exit 0 ;;
    *) break ;;
  esac
done
USAGE="usage: test/cnpg-smoke.sh [--old IMAGE] [--keep] IMAGE PG_MAJOR [SECURITY_LIB] [MANIFEST_DIR]"
IMAGE="${1:?$USAGE}"
PG_MAJOR="${2:?$USAGE}"
SECURITY_LIB="${3:-xatautils}"
MANIFEST_DIR="${4:-docker/custom-postgres}"

cd "$(dirname "$0")/.."
DIR="test/cnpg"
EXT_JSON="${MANIFEST_DIR}/extensions.${PG_MAJOR}.json"
[ -r "$EXT_JSON" ] || { echo "cannot read manifest: $EXT_JSON" >&2; exit 1; }
for cmd in kind kubectl jq docker curl; do
  command -v "$cmd" >/dev/null || { echo "missing: $cmd" >&2; exit 1; }
done

RUN_ID="$(date +%s)-$$"
CREATED=0
if [ -n "${KIND_NAME:-}" ] || [ -n "${KIND_KUBECONFIG:-}" ]; then
  if [ -z "${KIND_NAME:-}" ] || [ -z "${KIND_KUBECONFIG:-}" ]; then
    echo "set both KIND_NAME and KIND_KUBECONFIG to reuse a cluster" >&2
    exit 2
  fi
  export KUBECONFIG="$KIND_KUBECONFIG"
else
  KIND_NAME="pgimg-smoke-${RUN_ID}"
  CREATED=1
fi
NAMESPACES=()
FAILED=0
WORK="$(mktemp -d)"
if [ "$CREATED" = 1 ]; then export KUBECONFIG="${WORK}/kubeconfig"; fi

cleanup() {
  if [ "$KEEP" = 1 ]; then
    echo "kept: KIND_NAME=${KIND_NAME} KIND_KUBECONFIG=${KUBECONFIG} namespaces: ${NAMESPACES[*]:-}"
    if [ "$CREATED" = 1 ]; then return; fi
  else
    for ns in "${NAMESPACES[@]:-}"; do
      [ -n "$ns" ] && kubectl delete namespace "$ns" --wait=false >/dev/null 2>&1 || true
    done
    if [ "$CREATED" = 1 ]; then kind delete cluster --name "$KIND_NAME" --kubeconfig "$KUBECONFIG" || true; fi
  fi
  rm -rf "$WORK"
}
trap cleanup EXIT

log() { echo "[$(date +%H:%M:%S)] $*"; }
fail() { echo "FAIL: $*" >&2; FAILED=1; }
die() { echo "FAIL: $*" >&2; exit 1; }

# psql POD DB [ARGS...] runs psql as postgres over the local socket.
psql_pod() {
  local pod="$1" db="$2"; shift 2
  kubectl exec -i -n "$NS" "$pod" -c postgres -- psql -U postgres -d "$db" -XAtq -v ON_ERROR_STOP=1 "$@"
}

# psql_owner POD ARGS... runs psql as the database owner over TCP.
psql_owner() {
  local pod="$1"; shift
  local pw
  pw="$(kubectl get secret -n "$NS" "${CLUSTER}-app" -o jsonpath='{.data.password}' | base64 -d)"
  kubectl exec -i -n "$NS" "$pod" -c postgres -- env PGPASSWORD="$pw" \
    psql -h localhost -U xata -d xata -XAtq -v ON_ERROR_STOP=1 "$@"
}

primary() { kubectl get cluster -n "$NS" "$CLUSTER" -o jsonpath='{.status.currentPrimary}'; }

replica() {
  local names
  names="$(kubectl get pods -n "$NS" -l "cnpg.io/cluster=${CLUSTER},cnpg.io/instanceRole=replica" \
    -o jsonpath='{.items[*].metadata.name}')"
  [ -n "$names" ] || die "no replica pod in ${NS}/${CLUSTER}"
  echo "${names%% *}"
}

wait_healthy() {
  local deadline=$((SECONDS + TIMEOUT)) phase ready
  while [ $SECONDS -lt $deadline ]; do
    phase="$(kubectl get cluster -n "$NS" "$CLUSTER" -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    ready="$(kubectl get cluster -n "$NS" "$CLUSTER" -o jsonpath='{.status.readyInstances}' 2>/dev/null || true)"
    if [ "$phase" = "Cluster in healthy state" ] && [ "$ready" = 2 ]; then return 0; fi
    sleep 5
  done
  kubectl get cluster,pods -n "$NS" -o wide >&2 || true
  kubectl describe cluster -n "$NS" "$CLUSTER" | tail -30 >&2 || true
  die "cluster ${NS}/${CLUSTER} not healthy after ${TIMEOUT}s (phase: ${phase})"
}

# wait_sql POD DB SQL EXPECTED polls a query until it returns EXPECTED.
wait_sql() {
  local pod="$1" db="$2" sql="$3" want="$4" got=""
  for _ in $(seq 1 60); do
    got="$(psql_pod "$pod" "$db" -c "$sql" 2>/dev/null || true)"
    [ "$got" = "$want" ] && return 0
    sleep 2
  done
  fail "${pod}: '${sql}' returned '${got}', want '${want}'"
  return 1
}

setup_kind() {
  if [ "$CREATED" = 1 ]; then
    log "create kind cluster ${KIND_NAME} (kubeconfig ${KUBECONFIG})"
    kind create cluster --name "$KIND_NAME" --kubeconfig "$KUBECONFIG" --image "$KIND_IMAGE" --wait 10m
  fi
  if ! kubectl get deployment -n cnpg-system cnpg-controller-manager >/dev/null 2>&1; then
    log "install CloudNativePG ${CNPG_VERSION}"
    curl -fsSL --retry 5 -o "${WORK}/cnpg.yaml" "$CNPG_MANIFEST"
    local want="${CNPG_MANIFEST_SHA256:-}" got
    [ "$CNPG_VERSION" != "$CNPG_DEFAULT_VERSION" ] || want="${want:-$CNPG_DEFAULT_SHA256}"
    if [ -n "$want" ]; then
      got="$({ sha256sum "${WORK}/cnpg.yaml" 2>/dev/null || shasum -a 256 "${WORK}/cnpg.yaml"; } | cut -d' ' -f1)"
      [ "$got" = "$want" ] || die "${CNPG_MANIFEST} has sha256 ${got}, want ${want}"
    fi
    # The manifest names the operator image by tag only.
    if [ "$CNPG_VERSION" = "$CNPG_DEFAULT_VERSION" ]; then
      sed -i.orig "s|ghcr.io/cloudnative-pg/cloudnative-pg:${CNPG_VERSION}\$|&@${CNPG_DEFAULT_IMAGE_DIGEST}|" "${WORK}/cnpg.yaml"
    fi
    kubectl apply --server-side -f "${WORK}/cnpg.yaml" >/dev/null
  fi
  kubectl rollout status -n cnpg-system deployment/cnpg-controller-manager --timeout=5m
}

# load_image IMAGE copies a local image into the kind node. The node pulls
# images that are not local, and pulled multi-platform images that kind
# cannot load.
load_image() {
  if docker image inspect "$1" >/dev/null 2>&1; then
    log "load ${1} into kind"
    kind load docker-image "$1" --name "$KIND_NAME" >/dev/null 2>&1 \
      || log "kind cannot load ${1}, the node pulls it"
  fi
}

# cluster_json NAME IMAGE prints a Cluster with the production settings that
# matter to the image: the security library first in the preload list, its
# settings, and the initdb options of the branch operator.
cluster_json() {
  local lib="$SECURITY_LIB" su=xata_superuser
  # The extension scripts of pgprivs grant to db_superuser.
  [ "$lib" = pgprivs ] && su=db_superuser
  jq -n --arg name "$1" --arg image "$2" --arg lib "$lib" --arg su "$su" --slurpfile ext "$EXT_JSON" '
    ($ext[0]) as $m
    | ([$m.extensions[] | select(.preload_required == true) | .name]
       | map(if . == "xatautils" then $lib else . end)) as $preload
    | ([$lib] + ($preload - [$lib])) as $preload
    | ([$m.extensions[].name] - ["xatautils", $lib, "auto_explain", "auth_delay", "wal2json"]
       | sort | join(", ")) as $privileged
    # CloudNativePG applies all parameters at once, so the settings that the
    # backend sets after the first restart (PG 16) go in with the others.
    | ([($m.postgres_config + ($m.postgres_config_post_restart // []))[]
        | select(.setting | IN("output_plugin_libraries", "max_worker_processes") | not)
        | {key: .setting, value: .value}] | from_entries) as $cfg
    | {
      apiVersion: "postgresql.cnpg.io/v1", kind: "Cluster",
      metadata: {name: $name},
      spec: {
        instances: 2,
        imageName: $image,
        primaryUpdateStrategy: "unsupervised",
        primaryUpdateMethod: "switchover",
        storage: {size: "2Gi"},
        bootstrap: {initdb: {
          database: "xata", owner: "xata", encoding: "UTF8",
          localeCType: "C", localeCollate: "C",
          postInitSQL: [
            "CREATE ROLE \($su) NOLOGIN;",
            "GRANT pg_read_all_data, pg_write_all_data, pg_signal_backend TO \($su);",
            "GRANT \($su) TO xata;",
            "ALTER ROLE xata LOGIN INHERIT CREATEDB CREATEROLE BYPASSRLS REPLICATION;",
            "ALTER SCHEMA public OWNER TO xata;",
            "GRANT CREATE ON DATABASE postgres TO xata;"
          ]}},
        postgresql: {
          shared_preload_libraries: $preload,
          parameters: ($cfg + {
            "lc_messages": "C.utf8", "lc_monetary": "C.utf8",
            "lc_numeric": "C.utf8", "lc_time": "C.utf8",
            "pg_stat_statements.track_utility": "off",
            "recovery_init_sync_method": "syncfs",
            "auto_explain.log_min_duration": "1s",
            ($lib + ".privileged_role"): "xata",
            ($lib + ".privileged_extensions"): $privileged,
            ($lib + ".extension_custom_scripts_path"): ("/etc/" + $lib + "/extensions"),
            ($lib + ".reserved_memberships"): "\($su), pg_read_server_files, pg_write_server_files, pg_execute_server_program",
            ($lib + ".reserved_roles"): "cnpg_pooler_pgbouncer, pgbouncer, postgres, streaming_replica, \($su)"
          })
        }
      }
    }'
}

create_cluster() {
  local image="$1"
  log "create Cluster ${NS}/${CLUSTER} on ${image}"
  cluster_json "$CLUSTER" "$image" > "${WORK}/${NS}.json"
  kubectl apply -n "$NS" -f "${WORK}/${NS}.json" 2>&1 | tee -a "${WORK}/${NS}.apply.log"
  wait_healthy
}

check_pods() {
  local image="$1" pod uid
  for pod in $(kubectl get pods -n "$NS" -l "cnpg.io/cluster=${CLUSTER},cnpg.io/podRole=instance" -o name); do
    pod="${pod#pod/}"
    kubectl get pod -n "$NS" "$pod" -o json | jq -e --arg image "$image" '
      (.spec.containers[] | select(.name == "postgres") | .image) == $image' >/dev/null \
      || fail "${pod} does not run ${image}"
    uid="$(kubectl exec -n "$NS" "$pod" -c postgres -- id -u)"
    [ "$uid" = 26 ] || fail "${pod} runs as uid ${uid}, want 26"
    kubectl get pod -n "$NS" "$pod" -o json | jq -e '.spec.securityContext.runAsNonRoot == true
      and .spec.securityContext.runAsUser == 26' >/dev/null \
      || fail "${pod}: unexpected pod securityContext"
    log "${pod}: image ok, $(kubectl exec -n "$NS" "$pod" -c postgres -- id), $(kubectl exec -n "$NS" "$pod" -c postgres -- postgres --version)"
  done
  log "pod securityContext: $(kubectl get pod -n "$NS" "$(primary)" -o json | jq -c '.spec.securityContext')"
  log "container securityContext: $(kubectl get pod -n "$NS" "$(primary)" -o json | jq -c '.spec.containers[] | select(.name=="postgres") | .securityContext')"
}

check_settings() {
  local p want got
  p="$(primary)"
  want="$(jq -r '.spec.postgresql.shared_preload_libraries | join(",")' "${WORK}/${NS}.json")"
  got="$(psql_pod "$p" postgres -c "SHOW shared_preload_libraries" | tr -d ' ')"
  [ "$got" = "$want" ] || fail "shared_preload_libraries is '${got}', want '${want}'"
  got="$(psql_pod "$p" postgres -c "SHOW ${SECURITY_LIB}.privileged_role")"
  [ "$got" = xata ] || fail "${SECURITY_LIB}.privileged_role is '${got}'"
  psql_pod "$p" postgres -c "CREATE EXTENSION IF NOT EXISTS pg_stat_statements" \
    -c "SELECT count(*) > 0 FROM pg_stat_statements" >/dev/null || fail "pg_stat_statements"
  log "settings ok: shared_preload_libraries=${want}"
}

check_replication() {
  local p r
  p="$(primary)"; r="$(replica)"
  wait_sql "$p" postgres "SELECT count(*) FROM pg_stat_replication WHERE state = 'streaming'" 1 || return 1
  wait_sql "$r" postgres "SELECT pg_is_in_recovery()::text || ' ' || status FROM pg_stat_wal_receiver" "true streaming" || return 1
  log "replication: ${p} -> ${r} streaming"
}

# write_and_check TAG writes a row on the primary and waits for it on the replica.
write_and_check() {
  local p r
  p="$(primary)"; r="$(replica)"
  psql_pod "$p" xata -c "CREATE TABLE IF NOT EXISTS smoke_log (tag text PRIMARY KEY, at timestamptz DEFAULT now(), server text)" \
    -c "INSERT INTO smoke_log (tag, server) VALUES ('$1', '${p}')" >/dev/null || { fail "write on ${p}"; return 1; }
  wait_sql "$r" xata "SELECT count(*) FROM smoke_log WHERE tag = '$1'" 1 && log "row '$1' written on ${p}, read on ${r}"
}

switchover() {
  local from to deadline
  from="$(primary)"; to="$(replica)"
  log "switchover ${from} -> ${to}"
  kubectl patch cluster -n "$NS" "$CLUSTER" --subresource=status --type=merge -p "$(jq -nc --arg t "$to" \
    --arg ts "$(date -u +%Y-%m-%dT%H:%M:%S.000000Z)" \
    '{status: {targetPrimary: $t, targetPrimaryTimestamp: $ts, phase: "Switchover in progress", phaseReason: ("Switching over to " + $t)}}')" >/dev/null
  deadline=$((SECONDS + TIMEOUT))
  while [ "$(primary)" != "$to" ] && [ $SECONDS -lt $deadline ]; do sleep 3; done
  [ "$(primary)" = "$to" ] || die "switchover to ${to} did not happen"
  wait_healthy
  [ "$(psql_pod "$to" postgres -c "SELECT pg_is_in_recovery()")" = f ] || fail "${to} is still in recovery"
}

# amcheck POD runs pg_amcheck. The parent and root checks need a primary.
amcheck() {
  local pod="$1" args=(--heapallindexed)
  if [ "$(psql_pod "$pod" postgres -c "SELECT pg_is_in_recovery()")" = f ]; then
    args+=(--parent-check --rootdescend --install-missing)
  fi
  if kubectl exec -n "$NS" "$pod" -c postgres -- pg_amcheck -U postgres -d xata "${args[@]}" --progress \
      >"${WORK}/amcheck.out" 2>&1; then
    log "pg_amcheck ${args[*]} on ${pod}: ok ($(tail -1 "${WORK}/amcheck.out" | tr '\r' '\n' | tail -1))"
  else
    cat "${WORK}/amcheck.out" >&2
    fail "pg_amcheck on ${pod}"
  fi
}

snapshot() { psql_pod "$1" xata < "${DIR}/snapshot.sql"; }

# scan_logs collects the warnings and errors of the instances and of the
# operator for this cluster.
scan_logs() {
  local pod prev out="${WORK}/${NS}.warnings"
  : > "$out"
  for pod in $(kubectl get pods -n "$NS" -l "cnpg.io/cluster=${CLUSTER}" -o name); do
    for prev in "" "--previous"; do
      kubectl logs -n "$NS" "$pod" --all-containers $prev 2>/dev/null | jq -Rr --arg pod "${pod#pod/}" '
        (fromjson? // {msg: .}) | (if type == "object" then . else {msg: tostring} end)
        | (if (.record | type) == "object" then . else .record = {} end)
        | select(((.level // "") | IN("error", "warning", "warn"))
          or ((.record.error_severity // "") | IN("WARNING", "ERROR", "FATAL", "PANIC")))
        | "\($pod) \(.level // "-") \(.record.error_severity // "") \(.record.message // .msg) \(.error // "")"' >> "$out" || true
    done
  done
  kubectl logs -n cnpg-system deployment/cnpg-controller-manager 2>/dev/null | jq -Rr --arg ns "$NS" '
    fromjson? | objects | select(.namespace == $ns or (.Cluster.namespace // "") == $ns)
    | select(.level == "error" or .level == "warning" or .level == "warn")
    | "operator \(.level) \(.msg) \(.error // "")"' >> "$out" || true
  kubectl get events -n "$NS" --field-selector type=Warning -o json \
    | jq -r '.items[] | "event \(.involvedObject.name) \(.reason) \(.message)"' >> "$out" || true
  grep -i '^warning' "${WORK}/${NS}.apply.log" 2>/dev/null | sed 's/^/apply /' >> "$out" || true
  if [ -s "$out" ]; then
    log "warnings and errors in ${NS} (deduplicated):"
    sed -E 's/[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9:.]+Z?//g' "$out" | sort | uniq -c | sort -rn | sed -n '1,40p'
  else
    log "no warnings or errors in ${NS}"
  fi
  if grep -Eiq 'collation version|PANIC|could not load library|could not access file' "$out"; then
    fail "logs of ${NS} contain a collation, PANIC or library error"
  fi
}

new_namespace() {
  NS="smoke-$1-${PG_MAJOR}-${RUN_ID}"
  CLUSTER="pg"
  kubectl create namespace "$NS" >/dev/null
  NAMESPACES+=("$NS")
}

scenario_basic() {
  new_namespace basic
  log "== basic: ${IMAGE} in ${NS}"
  create_cluster "$IMAGE"
  check_pods "$IMAGE"
  check_settings
  check_replication
  write_and_check before-switchover
  switchover
  check_replication
  write_and_check after-switchover
  [ "$(psql_pod "$(primary)" xata -c "SELECT count(*) FROM smoke_log")" = 2 ] || fail "smoke_log rows lost"
  kubectl exec -n "$NS" "$(primary)" -c postgres -- /usr/local/bin/verify-extensions.sh | tail -1 \
    || fail "verify-extensions.sh"
  amcheck "$(primary)"
  scan_logs
}

scenario_upgrade() {
  local p r
  new_namespace upgrade
  log "== drop-in: ${OLD_IMAGE} -> ${IMAGE} in ${NS}"
  create_cluster "$OLD_IMAGE"
  check_pods "$OLD_IMAGE"
  p="$(primary)"
  psql_owner "$p" < "${DIR}/seed.sql" >/dev/null || die "seed as the owner on ${OLD_IMAGE}"
  psql_pod "$p" xata -c "CREATE EXTENSION amcheck" >/dev/null
  log "extensions created as xata: $(psql_pod "$p" xata -c "SELECT string_agg(extname || ' ' || extversion, ', ' ORDER BY extname) FROM pg_extension")"
  check_replication
  write_and_check before-upgrade
  snapshot "$p" > "${WORK}/before.txt"
  psql_pod "$p" xata -c "SELECT postgis_full_version()" > "${WORK}/postgis-before.txt"
  amcheck "$p"
  r="$(replica)"
  amcheck "$r"

  log "change imageName to ${IMAGE}"
  kubectl patch cluster -n "$NS" "$CLUSTER" --type=merge -p "{\"spec\":{\"imageName\":\"${IMAGE}\"}}" 2>&1 \
    | tee -a "${WORK}/${NS}.apply.log"
  local deadline=$((SECONDS + TIMEOUT))
  until [ "$(kubectl get pods -n "$NS" -l "cnpg.io/cluster=${CLUSTER},cnpg.io/podRole=instance" -o json \
      | jq --arg i "$IMAGE" '[.items[] | select(any(.spec.containers[]; .name == "postgres" and .image == $i)
          and .status.phase == "Running")] | length')" = 2 ]; do
    [ $SECONDS -lt $deadline ] || die "pods did not move to ${IMAGE}"
    sleep 5
  done
  wait_healthy
  check_pods "$IMAGE"
  check_settings
  check_replication
  p="$(primary)"
  snapshot "$p" > "${WORK}/after.txt"
  if diff -u "${WORK}/before.txt" "${WORK}/after.txt"; then
    log "snapshot unchanged ($(wc -l < "${WORK}/after.txt" | tr -d ' ') lines):"
    sed -En '/^(ext|db|coll|coll_mismatch|rows)[|]/s/^/    /p' "${WORK}/after.txt"
  else
    fail "snapshot changed after the image change"
  fi
  psql_pod "$p" xata -c "SELECT postgis_full_version()" > "${WORK}/postgis-after.txt"
  diff "${WORK}/postgis-before.txt" "${WORK}/postgis-after.txt" >/dev/null \
    || log "postgis_full_version before: $(cat "${WORK}/postgis-before.txt") after: $(cat "${WORK}/postgis-after.txt")"
  # A new connection warns when the database collation version changed.
  if psql_owner "$p" -c "SELECT 1" 2>&1 | grep -i 'collation'; then fail "collation warning on connect"; fi
  [ "$(psql_pod "$p" xata -c "SELECT count(*) FROM smoke_log WHERE tag = 'before-upgrade'")" = 1 ] || fail "row lost"
  write_and_check after-upgrade
  amcheck "$p"
  r="$(replica)"
  amcheck "$r"
  switchover
  check_replication
  write_and_check after-upgrade-switchover
  amcheck "$(primary)"
  scan_logs
}

setup_kind
load_image "$IMAGE"
[ -n "$OLD_IMAGE" ] && load_image "$OLD_IMAGE"
log "operator: $(kubectl get deployment -n cnpg-system cnpg-controller-manager -o jsonpath='{.spec.template.spec.containers[0].image}')"
scenario_basic
[ -n "$OLD_IMAGE" ] && scenario_upgrade
if [ "$FAILED" = 0 ]; then
  log "PASS ${IMAGE}${OLD_IMAGE:+ (drop-in for ${OLD_IMAGE})}"
else
  log "FAIL ${IMAGE}"
  exit 1
fi
