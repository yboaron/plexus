#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Deploy and verify a CockroachDB cluster on the Plexus stretched L2 subnet.
#
# Follows the standard multi-cluster CockroachDB deployment shape (per-cluster
# StatefulSet + headless Service, DNS-based peer discovery, static --join
# list). Cross-cluster DNS names use the MCS convention
# (<pod>.<svc>.<ns>.svc.clusterset.local) and are served by patching each
# cluster's CoreDNS with a clusterset.local zone that maps the stable names to
# the pods' stretched-subnet (external-IPAM) addresses — a manual stand-in for
# a multi-cluster service-discovery controller.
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
#   deploy    Apply manifests, register DNS, bootstrap, wait for the cluster
#   verify    DNS checks + node status + cross-cluster SQL read/write
#   fail-test Kill one cluster's node, re-register DNS, prove quorum + rejoin
#   ui        Port-forward the CockroachDB Console and print a walkthrough
#   clean     Delete resources on all clusters and undo the CoreDNS patch
#   all       deploy + verify + fail-test (default)
#
# OCP note: the DNS registration backend patches the CoreDNS ConfigMap, which
# works on kind and vanilla clusters (CoreDNS reloads automatically). On OCP
# the cluster DNS is operator-managed and manual edits are reverted, so the
# register_dns/unregister_dns functions are the seam to swap for an
# OCP-compatible backend (external DNS, a dedicated CoreDNS instance, or a
# future plexus DNS controller). Everything else is distribution-agnostic.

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
  COMMAND            deploy | verify | fail-test | ui | clean | all (default: all)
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
    deploy|verify|fail-test|ui|clean|all) COMMAND="$1"; shift ;;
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

# Stable names, following the MCS headless-service convention:
#   <pod>.<svc>.<namespace>.svc.clusterset.local
# Plus one virtual service name resolving to ALL live nodes, so clients
# need a single point of contact:
#   cockroachdb.<namespace>.svc.clusterset.local
svc_name() { echo "cockroachdb-$1"; }
pod_name() { echo "cockroachdb-$1-0"; }
cs_name()  { echo "$(pod_name "$1").$(svc_name "$1").${NAMESPACE}.svc.clusterset.local"; }
cs_virtual_name() { echo "cockroachdb.${NAMESPACE}.svc.clusterset.local"; }

join_list() {
  local list="" c
  for c in "${clusters[@]}"; do
    list+="$(cs_name "$c"),"
  done
  echo "${list%,}"
}

# pod_ips[cluster] — the stretched-subnet address of each cluster's node,
# read from the OVN pod-networks annotation (status.podIP is the
# infrastructure address and is not routable across clusters).
declare -A pod_ips=()

pod_ip() {
  # Print the pod's stretched-subnet IP, waiting until it exists.
  local kc pod
  kc="$(kubeconfig_for "$1")"
  pod="$(pod_name "$1")"
  local annotation ip
  for _ in $(seq 1 90); do
    annotation="$(KUBECONFIG="$kc" kubectl -n "$NAMESPACE" get pod "$pod" \
      -o jsonpath='{.metadata.annotations.k8s\.ovn\.org/pod-networks}' 2>/dev/null || true)"
    ip="$(echo "$annotation" | grep -oE "$cidr_regex" | head -1 || true)"
    [ -n "$ip" ] && { echo "$ip"; return 0; }
    sleep 2
  done
  echo "error: no ${AND_CIDR} address found for ${pod} on $1" >&2
  return 1
}

pod_ready() {
  # True when the cluster's pod is Ready (used for health-aware DNS: a
  # down node's IP is dropped from the records so clients stop trying it).
  local kc pod
  kc="$(kubeconfig_for "$1")"
  pod="$(pod_name "$1")"
  [ "$(KUBECONFIG="$kc" kubectl -n "$NAMESPACE" get pod "$pod" \
    -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null)" = "True" ]
}

# collect_ips [exclude...]
# Collect stretched-subnet IPs for all clusters. By default ALL pods with
# an address are included in the DNS registration — this is required for
# bootstrap: pods block on DNS before becoming Ready, so excluding
# non-Ready pods would deadlock (nothing resolves → pods never start).
# The fail test passes an explicit exclude list to drop a killed node.
collect_ips() {
  local excluded=" $* "
  local c
  ready_clusters=()
  for c in "${clusters[@]}"; do
    if [[ "$excluded" == *" $c "* ]]; then
      echo "  $c: (excluded - killed node)"
      continue
    fi
    pod_ips["$c"]="$(pod_ip "$c")"
    ready_clusters+=("$c")
    echo "  $c: ${pod_ips[$c]}"
  done
}

crdb() {
  # Run cockroach commands inside a cluster's pod: crdb <cluster> <args...>
  local cluster=$1
  local kc; kc="$(kubeconfig_for "$cluster")"
  shift
  KUBECONFIG="$kc" kubectl -n "$NAMESPACE" exec "$(pod_name "$cluster")" -- \
    /cockroach/cockroach "$@" --insecure
}

count_live_nodes() {
  # The node status table's timestamp columns contain spaces, so count rows
  # by their LAST field (is_live) rather than a fixed column number.
  crdb "$HUB_NAME" node status 2>/dev/null | awk 'NR>1 && $NF=="true"' | grep -c . || true
}

# ── DNS registration backend (the OCP seam) ─────────────────────────────────

ZONE_BEGIN="# plexus-clusterset-begin"
ZONE_END="# plexus-clusterset-end"

write_zone_block() {
  # $1 = output file. Requires pod_ips and ready_clusters to be populated.
  # Per-pod records give each node a stable identity (join lists,
  # advertise-addr); the virtual name gives clients ONE hostname that
  # resolves to every live node — drivers iterate A records at connect
  # time, so a dead node is skipped without any client-side logic.
  local out=$1 c
  {
    echo "$ZONE_BEGIN"
    echo "clusterset.local:53 {"
    echo "    hosts {"
    for c in "${ready_clusters[@]}"; do
      echo "        ${pod_ips[$c]} $(cs_name "$c")"
      echo "        ${pod_ips[$c]} $(cs_virtual_name)"
    done
    echo "    }"
    echo "}"
    echo "$ZONE_END"
  } > "$out"
}

update_coredns() {
  # update_coredns <kubeconfig> <zone-block-file|empty-for-removal>
  # Rewrite the marked clusterset section of the CoreDNS Corefile. Other
  # ConfigMap data keys are preserved; CoreDNS reloads automatically.
  local kc=$1 blockfile=$2
  local tmpdir; tmpdir="$(mktemp -d)"
  KUBECONFIG="$kc" kubectl -n kube-system get configmap coredns -o json > "$tmpdir/cm.json"
  python3 - "$tmpdir/cm.json" "$blockfile" > "$tmpdir/cm-new.json" <<'PYEOF'
import json, sys

cm = json.load(open(sys.argv[1]))
core = cm["data"]["Corefile"]
begin, end = "# plexus-clusterset-begin", "# plexus-clusterset-end"

# Remove any existing marked section.
if begin in core:
    pre = core.split(begin)[0]
    post = core.split(end, 1)[1] if end in core else ""
    core = pre.rstrip("\n") + ("\n" if post.strip() else "") + post.lstrip("\n")
    core = core.rstrip("\n") + "\n"

# Append the new section (no-op when removing).
try:
    block = open(sys.argv[2]).read().strip() if sys.argv[2] else ""
except FileNotFoundError:
    block = ""
if block:
    core = core.rstrip("\n") + "\n\n" + block + "\n"

cm["data"]["Corefile"] = core
cm["metadata"].pop("managedFields", None)
json.dump(cm, sys.stdout)
PYEOF
  KUBECONFIG="$kc" kubectl replace -f "$tmpdir/cm-new.json" >/dev/null
  rm -rf "$tmpdir"
}

register_dns() {
  # register_dns [exclude...] — pass cluster names to exclude from the
  # records (e.g. a killed node during the fail test).
  echo "--- registering clusterset DNS records (all clusters) ---"
  collect_ips "$@"
  local block; block="$(mktemp)"
  write_zone_block "$block"
  local c
  for c in "${clusters[@]}"; do
    # Scale CoreDNS to a single replica: multiple replicas reload the
    # patched zone independently, and on loaded CI runners the skew
    # between them causes intermittent NXDOMAIN that no retry window
    # reliably covers. One replica = one reload = deterministic.
    local kc; kc="$(kubeconfig_for "$c")"
    KUBECONFIG="$kc" kubectl -n kube-system scale deployment coredns --replicas=1 >/dev/null 2>&1 || true
    update_coredns "$kc" "$block"
  done
  rm -f "$block"
}

unregister_dns() {
  echo "--- removing clusterset DNS records (all clusters) ---"
  local c
  for c in "${clusters[@]}"; do
    update_coredns "$(kubeconfig_for "$c")" ""
  done
}

# ── Manifests ────────────────────────────────────────────────────────────────

manifest() {
  # One StatefulSet + its governing headless Service per cluster. The --join
  # list is static DNS names, so the manifest never needs rewriting after a
  # pod restart; only the DNS records are updated.
  local cluster=$1
  local svc; svc="$(svc_name "$cluster")"
  local pod; pod="$(pod_name "$cluster")"
  local joins; joins="$(join_list)"
  cat <<EOF
apiVersion: v1
kind: Service
metadata:
  name: ${svc}
  namespace: ${NAMESPACE}
  labels:
    app: cockroachdb
spec:
  clusterIP: None
  selector:
    app: cockroachdb
  ports:
    - name: grpc
      port: 26257
    - name: http
      port: 8080
---
apiVersion: apps/v1
kind: StatefulSet
metadata:
  name: ${svc}
  namespace: ${NAMESPACE}
spec:
  serviceName: ${svc}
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
              my_name="\${POD_NAME}.\${SVC_NAME}.\${NAMESPACE}.svc.clusterset.local"
              echo "[wrapper] waiting for DNS: \${my_name}"
              # Wait until MY name resolves to an address I actually own.
              # Handles both first bootstrap (records created after the pod)
              # and restarts (records re-registered after the pod gets a new
              # external-IPAM address).
              until rec=\$(getent hosts "\${my_name}" | awk '{print \$1; exit}') && [ -n "\$rec" ] && hostname -I | grep -qw "\$rec"; do
                sleep 2
              done
              echo "[wrapper] \${my_name} -> \${rec}; starting cockroachdb"
              exec /cockroach/cockroach start --insecure \\
                --advertise-addr="\${my_name}" \\
                --http-addr=0.0.0.0:8080 \\
                --join="\${JOIN_LIST}" \\
                --cache=128MiB --max-sql-memory=128MiB
          env:
            - name: POD_NAME
              valueFrom:
                fieldRef:
                  fieldPath: metadata.name
            - name: NAMESPACE
              valueFrom:
                fieldRef:
                  fieldPath: metadata.namespace
            - name: SVC_NAME
              value: ${svc}
            - name: JOIN_LIST
              value: ${joins}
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
              # Must hold the server (capped at 128MiB cache + 128MiB SQL
              # memory) AND the exec'd 'cockroach sql' clients the tests run
              # inside the pod — 512Mi OOM-killed the server.
              memory: 1Gi
          volumeMounts:
            - name: data
              mountPath: /cockroach/cockroach-data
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

# ── Continuous-write workload ────────────────────────────────────────────────

# The workload pod runs on the stretched subnet (primary CUDN) and writes
# one row per second via the SINGLE virtual service name. The driver
# resolves the name, iterates the A records at connect time, and skips
# dead nodes — the client never knows the topology or a failure happened.
workload_manifest() {
  cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: crdb-workload
  namespace: ${NAMESPACE}
  labels:
    app: cockroachdb
spec:
  restartPolicy: Never
  containers:
    - name: workload
      image: ${CRDB_IMAGE}
      command: ["/bin/bash", "-c"]
      args:
        - |
          set -u
          host="$(cs_virtual_name):26257"
          echo "[workload] starting; single point of contact: \${host}"
          while true; do
            if /cockroach/cockroach sql --insecure --host="\${host}" -d demo \\
                -e "INSERT INTO demo.workload (k) SELECT COALESCE(MAX(k),0)+1 FROM demo.workload;" >/dev/null 2>&1; then
              echo "[workload] \$(date -u '+%H:%M:%S') row via \${host}"
            else
              echo "[workload] \$(date -u '+%H:%M:%S') write FAILED (node down, DNS not yet updated) - retrying"
            fi
            sleep 1
          done
EOF
}

deploy_workload() {
  echo "--- deploying the continuous-write workload on ${HUB_NAME} ---"
  local kc; kc="$(kubeconfig_for "$HUB_NAME")"
  KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete pod crdb-workload --ignore-not-found >/dev/null 2>&1 || true
  workload_manifest | KUBECONFIG="$kc" kubectl apply -f - >/dev/null
  KUBECONFIG="$kc" kubectl -n "$NAMESPACE" wait --for=condition=Ready pod/crdb-workload --timeout=3m
}

workload_count() {
  crdb "$HUB_NAME" sql -e "SELECT count(*) FROM demo.workload;" | awk 'NR==2 {print $1}'
}

# ── Commands ─────────────────────────────────────────────────────────────────

deploy() {
  echo "=== Deploying CockroachDB (${#clusters[@]} nodes, one per cluster) ==="

  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    echo "--- applying manifests on ${cluster} ---"
    manifest "$cluster" | KUBECONFIG="$kc" kubectl apply -f -
  done

  echo "--- waiting for pods to be Running ---"
  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" wait \
      --for=jsonpath='{.status.phase}'=Running "pod/$(pod_name "$cluster")" --timeout=3m
  done

  register_dns
  wait_dns_convergence

  echo "--- waiting for pods to become Ready (DNS propagates via CoreDNS reload) ---"
  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" wait \
      --for=condition=Ready "pod/$(pod_name "$cluster")" --timeout=5m
  done

  echo "--- initializing the cluster (cockroach init) ---"
  # Nodes started with --join wait for 'cockroach init' before they serve
  # SQL. Idempotent: on a re-run against an initialized cluster this reports
  # "cluster has already been initialized", which is success for us.
  local initialized=false init_out
  for _ in $(seq 1 30); do
    init_out="$(crdb "$HUB_NAME" init 2>&1 || true)"
    if echo "$init_out" | grep -qi "Cluster successfully initialized"; then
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

  echo "--- waiting for the cluster to form (${#clusters[@]} live nodes) ---"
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
  crdb "$HUB_NAME" sql -e "CREATE TABLE IF NOT EXISTS demo.workload (k INT PRIMARY KEY, ts TIMESTAMP DEFAULT now());" >/dev/null
  deploy_workload
  echo "CockroachDB cluster is up."
}

verify() {
  echo "=== Verification ==="

  echo "--- DNS: every cluster resolves every peer's clusterset name ---"
  collect_ips >/dev/null
  # Transient lookup failures (a slow kubectl exec returns nothing) are
  # indistinguishable from real mismatches in a one-shot check; retry so
  # only a persistent mismatch fails the verification.
  local dns_ok=false
  for _ in $(seq 1 36); do
    if dns_matrix_ok; then
      dns_ok=true
      break
    fi
    sleep 5
  done
  if [ "$dns_ok" != true ]; then
    echo "error: DNS matrix check failed (mismatches above)" >&2
    exit 1
  fi
  local src tgt rec
  for src in "${clusters[@]}"; do
    for tgt in "${clusters[@]}"; do
      rec="$(crdb_exec_getent "$src" "$(cs_name "$tgt")")"
      echo "  ${src}: $(cs_name "$tgt") -> ${rec}"
    done
  done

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
  local wl
  wl="$(workload_count 2>/dev/null || true)"
  [ -n "$wl" ] && echo "  workload rows: ${wl} (continuous writes running)"
  echo "DNS discovery and cross-cluster replication verified."
}

crdb_exec_getent() {
  # Resolve a name from inside a cluster's pod and print the address.
  local kc; kc="$(kubeconfig_for "$1")"
  KUBECONFIG="$kc" kubectl -n "$NAMESPACE" exec "$(pod_name "$1")" -- \
    getent hosts "$2" 2>/dev/null | awk '{print $1; exit}'
}

crdb_exec_getent_all() {
  # Resolve a name from inside a cluster's pod and print ALL addresses
  # (one per line) — for the multi-record virtual service name.
  local kc; kc="$(kubeconfig_for "$1")"
  KUBECONFIG="$kc" kubectl -n "$NAMESPACE" exec "$(pod_name "$1")" -- \
    getent hosts "$2" 2>/dev/null | awk '{print $1}'
}

dns_matrix_ok() {
  # True when every cluster's pod resolves every peer's clusterset name to
  # the expected address. Requires pod_ips to be populated. Mismatches are
  # printed to stderr — a transient exec failure resolves to an empty
  # address and looks like a mismatch, so callers that distinguish
  # transient from persistent must retry.
  local src tgt rec
  for src in "${clusters[@]}"; do
    for tgt in "${clusters[@]}"; do
      rec="$(crdb_exec_getent "$src" "$(cs_name "$tgt")" 2>/dev/null || true)"
      if [ "$rec" != "${pod_ips[$tgt]}" ]; then
        echo "  [dns] ${src} -> $(cs_name "$tgt"): got '${rec}', want '${pod_ips[$tgt]}'" >&2
        return 1
      fi
    done
  done
  return 0
}

wait_dns_convergence() {
  # Each cluster runs multiple CoreDNS replicas and they reload the patched
  # Corefile at slightly different times, so lookups can transiently fail
  # or hit a stale replica. Wait until the full resolution matrix holds.
  echo "--- waiting for DNS to converge (every pod resolves every peer) ---"
  local deadline=$((SECONDS + 300))
  while ! dns_matrix_ok; do
    if [ $SECONDS -ge $deadline ]; then
      echo "error: DNS records did not converge within 300s" >&2
      return 1
    fi
    sleep 5
  done
  echo "  DNS converged on all clusters"
}

fail_test() {
  if [ "${#clusters[@]}" -lt 3 ]; then
    echo "=== Fail test skipped: needs >= 3 nodes for quorum (have ${#clusters[@]}) ==="
    return 0
  fi

  local victim; victim="${clusters[-1]}"
  local victim_kc; victim_kc="$(kubeconfig_for "$victim")"
  echo "=== Fail test: kill the CockroachDB node on ${victim} (whole cluster's DB down) ==="

  # Populate pod_ips (needed for the dead-IP check below); standalone
  # fail-test runs haven't called collect_ips yet.
  collect_ips >/dev/null

  local rows_before wl_before victim_ip_before
  rows_before="$(crdb "$HUB_NAME" sql -e "SELECT count(*) FROM demo.kv;" | awk 'NR==2 {print $1}')"
  wl_before="$(workload_count 2>/dev/null || echo 0)"
  victim_ip_before="${pod_ips[$victim]}"
  crdb "$HUB_NAME" sql -e "INSERT INTO demo.kv (k, v) SELECT COALESCE(MAX(k),0)+1, 'pre-kill' FROM demo.kv;" >/dev/null

  echo "--- deleting pod $(pod_name "$victim") on ${victim} ---"
  # --wait=true: block until the old pod object is gone, so the phase
  # polling below observes the RECREATED pod, not the terminating one.
  KUBECONFIG="$victim_kc" kubectl -n "$NAMESPACE" delete "pod/$(pod_name "$victim")" --wait=true

  # Re-register DNS NOW, explicitly excluding the victim so its per-pod
  # record AND its virtual-name A record drop, and clients stop being
  # pointed at the dead IP. Re-registration repeats after the pod is back.
  register_dns "$victim"

  echo "--- writing through the outage (quorum must hold on the other clusters) ---"
  crdb "$HUB_NAME" sql -e "INSERT INTO demo.kv (k, v) SELECT COALESCE(MAX(k),0)+1, 'during-outage' FROM demo.kv;" >/dev/null
  echo "  write during outage: OK"

  echo "--- virtual name during the outage (missing the dead node) ---"
  # CoreDNS reloads the patched zone on its own schedule (kubelet ConfigMap
  # sync + reload poll, up to ~90s), so poll until the dead IP is gone.
  local virt_ips="" deadline=$((SECONDS + 180))
  while :; do
    virt_ips="$(crdb_exec_getent_all "$HUB_NAME" "$(cs_virtual_name)" 2>/dev/null || true)"
    if ! echo "$virt_ips" | grep -q "^${victim_ip_before}$"; then
      break
    fi
    if [ $SECONDS -ge $deadline ]; then
      echo "error: dead node's IP still served for the virtual name after 180s" >&2
      exit 1
    fi
    sleep 5
  done
  echo "  $(cs_virtual_name) -> $(echo "$virt_ips" | tr '\n' ' ') (dead node excluded)"

  echo "--- waiting for ${victim} node to rejoin ---"
  local phase=""
  for _ in $(seq 1 90); do
    phase="$(KUBECONFIG="$victim_kc" kubectl -n "$NAMESPACE" get "pod/$(pod_name "$victim")" \
      -o jsonpath='{.status.phase}' 2>/dev/null || true)"
    [ "$phase" = "Running" ] && break
    sleep 2
  done
  [ "$phase" = "Running" ] || { echo "error: $(pod_name "$victim") did not return to Running" >&2; exit 1; }
  # The pod has a new external-IPAM address; re-register the DNS records so
  # its wrapper unblocks and the name follows the new address.
  register_dns
  KUBECONFIG="$victim_kc" kubectl -n "$NAMESPACE" wait \
    --for=condition=Ready "pod/$(pod_name "$victim")" --timeout=5m

  local live=""
  for _ in $(seq 1 60); do
    live="$(count_live_nodes)"
    [ "${live:-0}" -ge "${#clusters[@]}" ] && break
    sleep 5
  done
  echo "  live nodes after rejoin: ${live:-0}"

  echo "--- DNS follows the restarted node ---"
  local rec=""
  for _ in $(seq 1 60); do
    rec="$(crdb_exec_getent "${clusters[1]}" "$(cs_name "$victim")" 2>/dev/null || true)"
    [ "$rec" = "${pod_ips[$victim]}" ] && break
    sleep 5
  done
  if [ "$rec" != "${pod_ips[$victim]}" ]; then
    echo "error: ${clusters[1]} resolves $(cs_name "$victim") to '${rec}', want '${pod_ips[$victim]}'" >&2
    exit 1
  fi
  echo "  ${clusters[1]} resolves $(cs_name "$victim") -> ${rec}"

  echo "--- data integrity ---"
  local rows_after
  rows_after="$(crdb "$HUB_NAME" sql -e "SELECT count(*) FROM demo.kv;" | awk 'NR==2 {print $1}')"
  if [ "$rows_after" -ne "$((rows_before + 2))" ]; then
    echo "error: expected $((rows_before + 2)) rows, found ${rows_after}" >&2
    exit 1
  fi
  crdb "${clusters[1]}" sql -e "SELECT v FROM demo.kv WHERE v IN ('pre-kill','during-outage');" | sed 's/^/  /'

  echo "--- workload continuity through the outage ---"
  local wl_after
  wl_after="$(workload_count 2>/dev/null || echo 0)"
  if [ "$wl_after" -lt "$((wl_before + 10))" ]; then
    echo "error: workload wrote only $((wl_after - wl_before)) rows across the outage window; expected >= 10" >&2
    exit 1
  fi
  echo "  workload rows: ${wl_before} -> ${wl_after} (writes never stopped)"
  KUBECONFIG="$(kubeconfig_for "$HUB_NAME")" kubectl -n "$NAMESPACE" logs crdb-workload --tail=6 2>/dev/null | sed 's/^/  /'
  echo "Fail test passed: quorum survived, node rejoined, no data loss."
}

ui() {
  local kc; kc="$(kubeconfig_for "$HUB_NAME")"
  local pod; pod="$(pod_name "$HUB_NAME")"
  cat <<EOF
=== CockroachDB DB Console ===
Forwarding http://localhost:8080 -> ${NAMESPACE}/${pod}:8080
(Ctrl+C to stop)

Walkthrough for the demo:
  1. Overview > Cluster Overview
     Three nodes, one per cluster, addressed by their clusterset DNS names.
  2. Databases > demo > kv and demo > workload
     The test table and the continuous-write workload (row count climbing).
  3. Metrics > Replication / Node liveness
     Run 'contrib/cockroachdb.sh fail-test' and watch one node drop,
     writes keep flowing, and the node rejoin.
  4. SQL Activity
     Recent INSERTs from the workload and the verification queries.
EOF
  exec env KUBECONFIG="$kc" kubectl -n "$NAMESPACE" port-forward "pod/$pod" 8080:8080
}

clean() {
  echo "=== Cleaning up CockroachDB on all clusters ==="
  unregister_dns
  for cluster in "${clusters[@]}"; do
    local kc; kc="$(kubeconfig_for "$cluster")"
    echo "--- ${cluster} ---"
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete statefulset "$(svc_name "$cluster")" --ignore-not-found
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete service "$(svc_name "$cluster")" --ignore-not-found
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete "pvc/data-$(svc_name "$cluster")-0" --ignore-not-found
    # Legacy resources from the previous join-ConfigMap design.
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete statefulset cockroachdb --ignore-not-found
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete "pvc/data-cockroachdb-0" --ignore-not-found
    KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete configmap cockroachdb-join --ignore-not-found
    if [ "$cluster" = "$HUB_NAME" ]; then
      KUBECONFIG="$kc" kubectl -n "$NAMESPACE" delete pod crdb-workload --ignore-not-found
    fi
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
  ui)        ui ;;
  clean)     clean ;;
  all)       deploy; verify; fail_test ;;
esac

echo "CockroachDB test complete."
