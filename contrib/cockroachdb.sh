#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Deploy and verify a CockroachDB cluster on the Plexus stretched L2 subnet.
#
# One CockroachDB node per kind cluster, one logical database cluster over
# the stretched subnet: pods discover each other via a join-list ConfigMap
# populated from their external-IPAM addresses, replicate across clusters,
# and survive the loss of any single node (Raft quorum with 3 nodes).
#
# Usage:
#   contrib/cockroachdb.sh [OPTIONS] [COMMAND]
#
# Options:
#   --hub NAME           Hub cluster name (default: plexus-hub)
#   --spokes N           Number of spoke clusters (default: 2 — the demo env)
#   --spoke-prefix P     Spoke cluster name prefix (default: plexus-spoke)
#   --namespace NS       Stretched subnet namespace (default: cockroach-vpc-db)
#   --cidr CIDR          Stretched subnet CIDR, IPv4 (default: 10.50.0.0/16)
#   --image IMAGE        CockroachDB image (default: cockroachdb/cockroach:v25.1.0)
#
# Commands:
#   deploy    Apply manifests, bootstrap the join list, wait for the cluster
#   verify    Node status + cross-cluster SQL read/write
#   fail-test Kill one cluster's node, prove quorum survives, prove rejoin
#   clean     Delete the StatefulSets, PVCs, and join ConfigMaps on all clusters
#   all       deploy + verify + fail-test (default)
#
# Kubeconfigs are expected at "${HOME}/<cluster>.conf", matching the kind scripts.

set -euo pipefail

HUB_NAME="plexus-hub"
SPOKE_COUNT=2
SPOKE_PREFIX="plexus-spoke"
NAMESPACE="cockroach-vpc-db"
AND_CIDR="10.50.0.0/16"
CRDB_IMAGE="cockroachdb/cockroach:v25.1.0"
COMMAND="all"

usage() {
  cat <<'EOF'
Usage: contrib/cockroachdb.sh [OPTIONS] [COMMAND]

  --hub NAME         Hub cluster name (default: plexus-hub)
  --spokes N         Number of spoke clusters (default: 2)
  --spoke-prefix P   Spoke cluster name prefix (default: plexus-spoke)
  --namespace NS     Stretched subnet namespace (default: cockroach-vpc-db)
  --cidr CIDR        Stretched subnet CIDR (default: 10.50.0.0/16)
  --image IMAGE      CockroachDB image
  COMMAND            deploy | verify | fail-test | all (default: all)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hub)          HUB_NAME="$2"; shift 2 ;;
    --spokes)       SPOKE_COUNT="$2"; shift 2 ;;
    --spoke-prefix) SPOKE_PREFIX="$2"; shift 2 ;;
    --namespace)    NAMESPACE="$2"; shift 2 ;;
    --cidr)         AND_CIDR="$2"; shift 2 ;;
    --image)        CRDB_IMAGE="$2"; shift 2 ;;
    deploy|verify|fail-test|clean|all) COMMAND="$1"; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ "$AND_CIDR" == *:* ]]; then
  echo "error: this PoC parses IPv4 addresses; got ${AND_CIDR}" >&2
  exit 1
fi

kubeconfig_for() { echo "${HOME}/${1}.conf"; }

clusters=("$HUB_NAME")
for ((i = 1; i <= SPOKE_COUNT; i++)); do
  clusters+=("${SPOKE_PREFIX}-${i}")
done

for cluster in "${clusters[@]}"; do
  if [ ! -f "$(kubeconfig_for "$cluster")" ]; then
    echo "error: missing kubeconfig $(kubeconfig_for "$cluster")" >&2
    exit 1
  fi
done

hub_kc="$(kubeconfig_for "$HUB_NAME")"
PREFIX="$(echo "$AND_CIDR" | awk -F. '{print $1"."$2"."}')"
cidr_regex="${PREFIX//./\\.}[0-9]+\\.[0-9]+"

# Match the subnet's first two IPv4 octets inside the OVN pod-networks
# annotation; the annotation also carries the cluster default-network address.
pod_udn_ip() {
  local kc=$1 pod=$2
  local annotation ip
  annotation="$(KUBECONFIG="$kc" kubectl -n "$NAMESPACE" get pod "$pod" \
    -o jsonpath='{.metadata.annotations.k8s\.ovn\.org/pod-networks}')"
  ip="$(echo "$annotation" | grep -oE "$cidr_regex" | head -1 || true)"
  echo "$ip"
}

crdb() {
  # Run cockroach sql/node commands inside a pod: crdb <cluster> <args...>
  local kc; kc="$(kubeconfig_for "$1")"; shift
  KUBECONFIG="$kc" kubectl -n "$NAMESPACE" exec cockroachdb-0 -- \
    /cockroach/cockroach "$@" --insecure
}

count_live_nodes() {
  # The node status table's timestamp columns contain spaces, so count rows
  # by their LAST field (is_live) rather than a fixed column number.
  crdb "$HUB_NAME" node status 2>/dev/null | awk 'NR>1 && $NF=="true"' | grep -c . || true
}

manifest() {
  cat <<EOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: cockroachdb-join
  namespace: ${NAMESPACE}
data:
  join: ""
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: cockroachdb
  namespace: ${NAMESPACE}
spec:
  serviceName: cockroachdb
  replicas: 1
  selector:
    matchLabels:
      app: cockroachdb
  template:
    metadata:
      labels:
        app: cockroachdb
    spec:
      containers:
        - name: cockroachdb
          image: ${CRDB_IMAGE}
          command: ["/bin/bash", "-c"]
          args:
            - |
              set -euo pipefail
              join=/join/join
              echo "[wrapper] waiting for join list..."
              until [ -s "\$join" ]; do sleep 2; done
              echo "[wrapper] join list: \$(cat \$join)"
              ip=""
              for cand in "\${POD_IP}" \$(hostname -I 2>/dev/null || true); do
                case "\$cand" in ${PREFIX}*) ip="\$cand"; break ;; esac
              done
              [ -n "\$ip" ] || ip="\${POD_IP}"
              echo "[wrapper] advertise addr: \${ip}:26257"
              exec /cockroach/cockroach start --insecure \\
                --advertise-addr=\${ip}:26257 \\
                --http-addr=0.0.0.0:8080 \\
                --join=\$(cat "\$join") \\
                --cache=128MiB --max-sql-memory=128MiB
          env:
            - name: POD_IP
              valueFrom:
                fieldRef:
                  fieldPath: status.podIP
          ports:
            - containerPort: 26257
              name: grpc
            - containerPort: 8080
              name: http
          readinessProbe:
            httpGet:
              path: /health
              port: http
            initialDelaySeconds: 5
            periodSeconds: 5
            failureThreshold: 120
          resources:
            requests:
              memory: 256Mi
            limits:
              # The limit must hold the server (capped at 128MiB cache +
              # 128MiB SQL memory) AND the exec'd 'cockroach sql' clients
              # the tests run inside the pod — 512Mi OOM-killed the server.
              memory: 1Gi
          volumeMounts:
            - name: join
              mountPath: /join
            - name: data
              mountPath: /cockroach/cockroach-data
      volumes:
        - name: join
          configMap:
            name: cockroachdb-join
  volumeClaimTemplates:
    - metadata:
        name: data
      spec:
        accessModes: ["ReadWriteOnce"]
        resources:
          requests:
            storage: 1Gi
EOF
}

deploy() {
  echo "=== Deploying CockroachDB (${#clusters[@]} nodes, one per cluster) ==="

  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    echo "--- applying manifests on ${cluster} ---"
    manifest | KUBECONFIG="$kc" kubectl apply -f -
  done

  echo "--- waiting for pods to be Running ---"
  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" wait \
      --for=jsonpath='{.status.phase}'=Running pod/cockroachdb-0 --timeout=3m
  done

  echo "--- collecting stretched-subnet addresses ---"
  declare -A pod_ips=()
  for cluster in "${clusters[@]}"; do
    local kc ip pod_ip
    kc="$(kubeconfig_for "$cluster")"
    ip=""
    for _ in $(seq 1 60); do
      ip="$(pod_udn_ip "$kc" cockroachdb-0)"
      [ -n "$ip" ] && break
      sleep 2
    done
    if [ -z "$ip" ]; then
      echo "error: no ${AND_CIDR} address found for cockroachdb-0 on ${cluster}" >&2
      exit 1
    fi
    pod_ips["$cluster"]="$ip"
    pod_ip="$(KUBECONFIG="$kc" kubectl -n "$NAMESPACE" get pod cockroachdb-0 \
      -o jsonpath='{.status.podIP}')"
    echo "  ${cluster}: ${ip}/16 (status.podIP=${pod_ip})"
  done

  local join_list=""
  for cluster in "${clusters[@]}"; do
    join_list+="${pod_ips[$cluster]}:26257,"
  done
  join_list="${join_list%,}"
  echo "join list: ${join_list}"

  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" create configmap cockroachdb-join \
      --from-literal=join="$join_list" --dry-run=client -o yaml | \
      KUBECONFIG="$kc" kubectl apply -f - >/dev/null
  done

  echo "--- waiting for pods to become Ready (join list propagates) ---"
  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" wait \
      --for=condition=Ready pod/cockroachdb-0 --timeout=5m
  done

  echo "--- initializing the cluster (cockroach init) ---"
  # Nodes started with --join wait for 'cockroach init' before they serve
  # SQL; nothing becomes live until one node initializes the cluster.
  # Idempotent: on a re-run against an initialized cluster this reports
  # "cluster has already been initialized", which is success for us.
  local initialized=false init_out
  for _ in $(seq 1 30); do
    if init_out="$(crdb "$HUB_NAME" init 2>&1)"; then
      echo "  ${init_out}"
      initialized=true
      break
    fi
    if echo "$init_out" | grep -qi "already been initialized"; then
      echo "  cluster already initialized"
      initialized=true
      break
    fi
    sleep 5
  done
  [ "$initialized" = true ] || { echo "error: cockroach init did not succeed: ${init_out}" >&2; exit 1; }

  echo "--- waiting for the cluster to form (3 live nodes) ---"
  local live=""
  for _ in $(seq 1 60); do
    live="$(count_live_nodes)"
    [ "${live:-0}" -ge "${#clusters[@]}" ] && break
    sleep 5
  done
  if [ "${live:-0}" -lt "${#clusters[@]}" ]; then
    echo "error: expected ${#clusters[@]} live nodes, found ${live:-0}" >&2
    crdb "$HUB_NAME" node status || true
    exit 1
  fi

  crdb "$HUB_NAME" sql -e "CREATE DATABASE IF NOT EXISTS demo;" >/dev/null
  crdb "$HUB_NAME" sql -e "CREATE TABLE IF NOT EXISTS demo.kv (k INT PRIMARY KEY, v STRING, ts TIMESTAMP DEFAULT now());" >/dev/null
  echo "CockroachDB cluster is up."
}

verify() {
  echo "=== Verification ==="

  echo "--- node status (run on ${HUB_NAME}) ---"
  crdb "$HUB_NAME" node status | sed 's/^/  /'

  echo "--- cross-cluster write (via ${HUB_NAME}) / read (via spokes) ---"
  local marker
  marker="written-on-${HUB_NAME}-$(date +%s)"
  crdb "$HUB_NAME" sql -e "INSERT INTO demo.kv (k, v) SELECT COALESCE(MAX(k),0)+1, '${marker}' FROM demo.kv;" >/dev/null

  local cluster
  for cluster in "${clusters[@]:1}"; do
    for _ in $(seq 1 30); do
      if crdb "$cluster" sql -e "SELECT v FROM demo.kv WHERE v='${marker}';" 2>/dev/null | grep -q "$marker"; then
        echo "  ${cluster}: row '${marker}' visible"
        break
      fi
      sleep 2
    done
    if ! crdb "$cluster" sql -e "SELECT v FROM demo.kv WHERE v='${marker}';" 2>/dev/null | grep -q "$marker"; then
      echo "error: row not visible on ${cluster}" >&2
      exit 1
    fi
  done

  local rows
  rows="$(crdb "$HUB_NAME" sql -e "SELECT count(*) FROM demo.kv;" | awk 'NR==2 {print $1}')"
  echo "  total rows: ${rows}"
  echo "Cross-cluster replication verified."
}

fail_test() {
  if [ "${#clusters[@]}" -lt 3 ]; then
    echo "=== Fail test skipped: needs >= 3 nodes for quorum (have ${#clusters[@]}) ==="
    return 0
  fi

  local victim; victim="${clusters[-1]}"
  local victim_kc; victim_kc="$(kubeconfig_for "$victim")"
  echo "=== Fail test: kill the CockroachDB node on ${victim} (whole cluster's DB down) ==="

  local rows_before
  rows_before="$(crdb "$HUB_NAME" sql -e "SELECT count(*) FROM demo.kv;" | awk 'NR==2 {print $1}')"
  crdb "$HUB_NAME" sql -e "INSERT INTO demo.kv (k, v) SELECT COALESCE(MAX(k),0)+1, 'pre-kill' FROM demo.kv;" >/dev/null

  echo "--- deleting pod cockroachdb-0 on ${victim} ---"
  KUBECONFIG="$victim_kc" kubectl -n "$NAMESPACE" delete pod cockroachdb-0 --wait=false
  sleep 5

  echo "--- writing through the outage (quorum must hold on the other clusters) ---"
  crdb "$HUB_NAME" sql -e "INSERT INTO demo.kv (k, v) SELECT COALESCE(MAX(k),0)+1, 'during-outage' FROM demo.kv;" >/dev/null
  echo "  write during outage: OK"

  echo "--- waiting for ${victim} node to rejoin ---"
  KUBECONFIG="$victim_kc" kubectl -n "$NAMESPACE" wait \
    --for=condition=Ready pod/cockroachdb-0 --timeout=5m

  local live=""
  for _ in $(seq 1 60); do
    live="$(count_live_nodes)"
    [ "${live:-0}" -ge "${#clusters[@]}" ] && break
    sleep 5
  done
  echo "  live nodes after rejoin: ${live:-0}"

  echo "--- data integrity ---"
  local rows_after
  rows_after="$(crdb "$HUB_NAME" sql -e "SELECT count(*) FROM demo.kv;" | awk 'NR==2 {print $1}')"
  if [ "$rows_after" -ne "$((rows_before + 2))" ]; then
    echo "error: expected $((rows_before + 2)) rows, found ${rows_after}" >&2
    exit 1
  fi
  crdb "${clusters[1]}" sql -e "SELECT v FROM demo.kv WHERE v IN ('pre-kill','during-outage');" | sed 's/^/  /'
  echo "Fail test passed: quorum survived, node rejoined, no data loss."
}

clean() {
  echo "=== Cleaning up CockroachDB on all clusters ==="
  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    echo "--- ${cluster} ---"
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete statefulset cockroachdb --ignore-not-found
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete pvc data-cockroachdb-0 --ignore-not-found
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete configmap cockroachdb-join --ignore-not-found
  done
  # Wait for the pods to be gone so their IPAM allocations are released.
  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    for _ in $(seq 1 30); do
      [ -z "$(KUBECONFIG="$kc" kubectl -n "$NAMESPACE" get pods -l app=cockroachdb -o name 2>/dev/null)" ] && break
      sleep 2
    done
  done
  echo "Cleanup complete."
}

case "$COMMAND" in
  deploy)    deploy ;;
  verify)    verify ;;
  fail-test) fail_test ;;
  clean)     clean ;;
  all)       deploy; verify; fail_test ;;
esac

echo "CockroachDB test complete."
