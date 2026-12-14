#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Install the Plexus x NetObserv observability PoC on an existing kind
# multi-cluster environment, or recreate the environment and install it.
#
# Access model: Plexus only allows hub -> managed-cluster traffic. NetObserv
# therefore writes to a LOCAL Loki on every cluster. The hub runs a small
# puller (contrib/netobserv/loki-pull.py) that reaches each spoke's Loki
# through a hub-initiated port-forward and forwards the flows into the hub's
# Loki, so the central Grafana dashboard can see every cluster.
#
# Usage:
#   contrib/plexus-netobserv.sh [OPTIONS]
#
# Options:
#   --spokes N            Number of spokes to create with --recreate (default: 1)
#   --delete              Uninstall the observability stack (keeps kind clusters)
#   --recreate            Delete the Plexus kind clusters, recreate them, install
#   --skip-install        Skip cert-manager/NetObserv/Loki/Grafana installs
#   --skip-render         Skip rendering and applying FlowCollectors
#   --skip-aggregator     Do not start the hub-side pullers
#   --skip-verify         Do not wait for a PLEXUS flow
#   --strict-verify       Fail if no PLEXUS flow is observed
#   --force-install       Upgrade Helm releases even when already deployed
#   --skip-demo           Do not create a demo AND/traffic if none exists
#   --loki-port N         Hub Loki NodePort (default: 31000)
#   --grafana-port N      Hub Grafana NodePort (default: 30000)
#   --out-dir DIR         Rendered manifest directory (default: out/observability)
#
# The hub/spoke kubeconfigs are read from ~/<cluster>.conf, matching
# contrib/plexus-kind-multi.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLEXUS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# shellcheck source=contrib/plexus-kind-common.sh
source "${SCRIPT_DIR}/plexus-kind-common.sh"

HUB_NAME="${HUB_NAME:-plexus-hub}"
SPOKE_PREFIX="${SPOKE_PREFIX:-plexus-spoke}"
SPOKES="${SPOKES:-1}"
LOKI_PORT="${LOKI_PORT:-31000}"
GRAFANA_PORT="${GRAFANA_PORT:-30000}"
TOPOLOGY_PORT="${TOPOLOGY_PORT:-30080}"
MONITORING_NS="${MONITORING_NS:-monitoring}"
NETOBS_NS="${NETOBS_NS:-netobserv}"
INVENTORY_NS="${INVENTORY_NS:-plexus-system}"
OUT_DIR="${OUT_DIR:-${PLEXUS_DIR}/out/observability}"
RUN_DIR="${RUN_DIR:-${PLEXUS_DIR}/out/netobserv}"
GRAFANA_ADMIN_PASSWORD="${GRAFANA_ADMIN_PASSWORD:-admin}"
NETOBS_CHART_VERSION="${NETOBS_CHART_VERSION:-2.0.3}"
LOKI_CHART_VERSION="${LOKI_CHART_VERSION:-7.7.0}"
# Loki URL written into every cluster's FlowCollector: cluster-local service.
LOCAL_LOKI_URL="http://loki.${MONITORING_NS}.svc.cluster.local:3100"

ACTION="install"
SKIP_INSTALL=false
SKIP_RENDER=false
SKIP_AGGREGATOR=false
SKIP_VERIFY=false
STRICT_VERIFY=false
FORCE_INSTALL=false
SKIP_DEMO=false

while [[ $# -gt 0 ]]; do
  case "$1" in
    --spokes)          SPOKES="$2"; shift 2 ;;
    --delete)          ACTION="delete"; shift ;;
    --recreate)        ACTION="recreate"; shift ;;
    --skip-install)    SKIP_INSTALL=true; shift ;;
    --skip-render)     SKIP_RENDER=true; shift ;;
    --skip-aggregator) SKIP_AGGREGATOR=true; shift ;;
    --skip-verify)     SKIP_VERIFY=true; shift ;;
    --strict-verify)   STRICT_VERIFY=true; shift ;;
    --force-install)   FORCE_INSTALL=true; shift ;;
    --skip-demo)       SKIP_DEMO=true; shift ;;
    --loki-port)       LOKI_PORT="$2"; shift 2 ;;
    --grafana-port)    GRAFANA_PORT="$2"; shift 2 ;;
    --out-dir)         OUT_DIR="$2"; shift 2 ;;
    -h|--help)         sed -n '2,40p' "$0"; exit 0 ;;
    *)                 echo "Unknown option: $1" >&2; exit 1 ;;
  esac
done

kubeconfig_for() { echo "${HOME}/${1}.conf"; }

# release_ready returns true when a Helm release is already deployed. Re-running
# the NetObserv upgrade triggers the prometheus-stack admission hook, which is
# not idempotent on this chart version, so existing releases are left alone
# unless --force-install is given.
release_ready() {
  local kc=$1 name=$2 ns=$3
  [[ "${FORCE_INSTALL}" == true ]] && return 1

  local status
  status=$(KUBECONFIG="${kc}" helm status "${name}" -n "${ns}" -o json 2>/dev/null \
    | jq -r '.info.status // empty' 2>/dev/null || true)
  if [[ "${status}" == "deployed" ]]; then
    return 0
  fi
  if [[ -z "${status}" ]]; then
    return 1
  fi

  # A failed or pending upgrade (the NetObserv prometheus-stack admission hook
  # is not idempotent) is recovered by rolling back to the last deployed
  # revision instead of trying the upgrade again.
  local rev
  rev=$(KUBECONFIG="${kc}" helm history "${name}" -n "${ns}" -o json 2>/dev/null \
    | jq -r '[.[] | select(.status=="deployed")] | last | .revision // empty' 2>/dev/null || true)
  if [[ -n "${rev}" ]]; then
    echo "recovering ${name} (status=${status}) to revision ${rev}" >&2
    if KUBECONFIG="${kc}" helm rollback "${name}" "${rev}" -n "${ns}" --wait >/dev/null 2>&1; then
      return 0
    fi
  fi
  return 1
}

discover_clusters() {
  CLUSTERS=("${HUB_NAME}")
  mapfile -t _spokes < <(kind get clusters 2>/dev/null | grep -E "^${SPOKE_PREFIX}-[0-9]+$" | sort -V)
  if [[ "${#_spokes[@]}" -gt 0 ]]; then
    CLUSTERS+=("${_spokes[@]}")
  fi
}

require_clusters() {
  discover_clusters
  if ! kind get clusters 2>/dev/null | grep -qx "${HUB_NAME}"; then
    echo "ERROR: hub kind cluster '${HUB_NAME}' not found. Run 'make kind-multi' first." >&2
    exit 1
  fi
  for cluster in "${CLUSTERS[@]}"; do
    if [[ ! -f "$(kubeconfig_for "${cluster}")" ]]; then
      echo "ERROR: missing kubeconfig $(kubeconfig_for "${cluster}")" >&2
      exit 1
    fi
  done
}

hub_ip() {
  $OCI_BIN inspect "${HUB_NAME}-control-plane" \
    --format '{{(index .NetworkSettings.Networks "kind").IPAddress}}'
}

zone_for_index() {
  case "$1" in
    0) echo "zone-a" ;;
    1) echo "zone-b" ;;
    2) echo "zone-c" ;;
    3) echo "zone-d" ;;
    *) echo "zone-$1" ;;
  esac
}

helm_repos() {
  helm repo add jetstack https://charts.jetstack.io --force-update >/dev/null
  helm repo add netobserv https://netobserv.io/static/helm/ --force-update >/dev/null
  helm repo add grafana https://grafana.github.io/helm-charts --force-update >/dev/null
  helm repo update >/dev/null
}

label_zone() {
  local kc=$1 zone=$2
  local node
  for node in $(KUBECONFIG="${kc}" kubectl get nodes -o name); do
    KUBECONFIG="${kc}" kubectl label "${node}" "topology.kubernetes.io/zone=${zone}" --overwrite >/dev/null
  done
}

allow_netobserv_loki() {
  local kc=$1
  KUBECONFIG="${kc}" kubectl apply -f - >/dev/null <<EOF
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: allow-plexus-loki
  namespace: ${NETOBS_NS}
spec:
  podSelector: {}
  policyTypes:
    - Egress
  egress:
    - to:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: ${MONITORING_NS}
      ports:
        - port: 3100
          protocol: TCP
EOF
}

install_local_loki() {
  local kc=$1
  KUBECONFIG="${kc}" helm upgrade --install loki grafana/loki \
    --version "${LOKI_CHART_VERSION}" -n "${MONITORING_NS}" --create-namespace \
    -f "${PLEXUS_DIR}/contrib/netobserv/loki-values.yaml" \
    --wait --timeout 10m
}

install_cluster_stack() {
  local kc=$1 cluster=$2 zone=$3
  echo "--- ${cluster}: zones, cert-manager, trust-manager, NetObserv, local Loki ---"
  label_zone "${kc}" "${zone}"
  if release_ready "${kc}" cert-manager cert-manager; then
    echo "cert-manager already deployed; skipping"
  else
    KUBECONFIG="${kc}" helm upgrade --install cert-manager jetstack/cert-manager \
      -n cert-manager --create-namespace --set crds.enabled=true --wait --timeout 10m
  fi
  if release_ready "${kc}" trust-manager cert-manager; then
    echo "trust-manager already deployed; skipping"
  else
    KUBECONFIG="${kc}" helm upgrade --install trust-manager \
      oci://quay.io/jetstack/charts/trust-manager -n cert-manager --wait --timeout 10m
  fi
  if release_ready "${kc}" netobserv "${NETOBS_NS}"; then
    echo "NetObserv already deployed; skipping"
  else
    KUBECONFIG="${kc}" helm upgrade --install netobserv netobserv/netobserv-operator \
      --version "${NETOBS_CHART_VERSION}" -n "${NETOBS_NS}" --create-namespace \
      --set install.loki=false --set install.prom-stack=true \
      --wait --timeout 15m
  fi
  if release_ready "${kc}" loki "${MONITORING_NS}"; then
    echo "local Loki already deployed; skipping"
  else
    install_local_loki "${kc}"
  fi
  allow_netobserv_loki "${kc}"
}

install_hub_grafana() {
  local kc=$1
  echo "--- hub: Grafana and Loki NodePorts ---"
  # Grafana is always upgraded so datasource/sidecar value changes take effect.
  KUBECONFIG="${kc}" helm upgrade --install grafana grafana/grafana -n "${MONITORING_NS}" \
    -f "${PLEXUS_DIR}/contrib/netobserv/grafana-values.yaml" \
    --set adminPassword="${GRAFANA_ADMIN_PASSWORD}" --wait --timeout 10m

  KUBECONFIG="${kc}" kubectl apply -f - >/dev/null <<EOF
apiVersion: v1
kind: Service
metadata:
  name: loki-nodeport
  namespace: ${MONITORING_NS}
spec:
  type: NodePort
  selector:
    app.kubernetes.io/name: loki
    app.kubernetes.io/instance: loki
    app.kubernetes.io/component: single-binary
  ports:
    - name: http
      port: 3100
      targetPort: http-metrics
      protocol: TCP
      nodePort: ${LOKI_PORT}
---
apiVersion: v1
kind: Service
metadata:
  name: grafana-nodeport
  namespace: ${MONITORING_NS}
spec:
  type: NodePort
  selector:
    app.kubernetes.io/name: grafana
    app.kubernetes.io/instance: grafana
  ports:
    - name: http
      port: 3000
      targetPort: 3000
      protocol: TCP
      nodePort: ${GRAFANA_PORT}
EOF
}

render_flowcollectors() {
  local hub_ip=$1
  echo "--- render FlowCollectors (local Loki: ${LOCAL_LOKI_URL}) ---"
  local go_cmd=(go)
  if ! go env GOROOT >/dev/null 2>&1; then
    go_cmd=(env -u GOROOT go)
  fi
  mkdir -p "${OUT_DIR}"
  (
    cd "${PLEXUS_DIR}"
    KUBECONFIG="$(kubeconfig_for "${HUB_NAME}")" "${go_cmd[@]}" run ./cmd/kubectl-plexus observability render \
      --loki-url "${LOCAL_LOKI_URL}" \
      --inventory-namespace "${INVENTORY_NS}" \
      --netobserv-namespace "${NETOBS_NS}" \
      --out-dir "${OUT_DIR}"
  )
}

flowcollector_file() {
  local cluster=$1
  if [[ "${cluster}" == "${HUB_NAME}" ]]; then
    echo "${OUT_DIR}/flowcollector-hub.yaml"
  else
    echo "${OUT_DIR}/flowcollector-${cluster}.yaml"
  fi
}

topology_vnis_json() {
  local hub_kc
  hub_kc=$(kubeconfig_for "${HUB_NAME}")
  KUBECONFIG="${hub_kc}" kubectl get clusteruserdefinednetworks -o json 2>/dev/null \
    | jq -c '[.items[] | select(.metadata.labels["app.kubernetes.io/managed-by"]=="plexus") | {domain:.metadata.labels["plexus.io/network-domain"], subnet:.metadata.labels["plexus.io/subnet"], type:.metadata.labels["plexus.io/subnet-type"], mac:(.spec.network.evpn.macVRF.vni // null), ip:(.spec.network.evpn.ipVRF.vni // null)}]' 2>/dev/null \
    || echo '[]'
}

install_topology_api() {
  local kc=$1
  echo "--- topology API (live graph) ---"
  mkdir -p "${RUN_DIR}"
  local placement="${OUT_DIR}/placement.json"
  if [[ ! -f "${placement}" ]]; then
    echo '[]' > "${RUN_DIR}/placement.json"
    placement="${RUN_DIR}/placement.json"
  fi
  topology_vnis_json > "${RUN_DIR}/vnis.json"
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" create configmap topology-placement \
    --from-file=placement.json="${placement}" \
    --dry-run=client -o yaml \
    | KUBECONFIG="${kc}" kubectl apply -f - >/dev/null
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" create configmap topology-vnis \
    --from-file=vnis.json="${RUN_DIR}/vnis.json" \
    --dry-run=client -o yaml \
    | KUBECONFIG="${kc}" kubectl apply -f - >/dev/null
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" create configmap topology-api \
    --from-file=topology-dot.py="${PLEXUS_DIR}/contrib/netobserv/topology-dot.py" \
    --dry-run=client -o yaml \
    | KUBECONFIG="${kc}" kubectl apply -f - >/dev/null
  KUBECONFIG="${kc}" kubectl apply -f - >/dev/null <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: topology-api
  namespace: ${MONITORING_NS}
  labels:
    app: topology-api
spec:
  replicas: 1
  selector:
    matchLabels:
      app: topology-api
  template:
    metadata:
      labels:
        app: topology-api
    spec:
      containers:
        - name: api
          image: python:3.12-alpine
          command:
            - python3
            - /scripts/topology-dot.py
            - --serve
            - --port
            - "8080"
            - --loki-url
            - http://loki.${MONITORING_NS}.svc.cluster.local:3100
            - --placement
            - /data/placement.json
            - --vnis
            - /vnis/vnis.json
          ports:
            - containerPort: 8080
          volumeMounts:
            - name: script
              mountPath: /scripts
            - name: placement
              mountPath: /data
              readOnly: true
            - name: vnis
              mountPath: /vnis
              readOnly: true
      volumes:
        - name: script
          configMap:
            name: topology-api
        - name: placement
          configMap:
            name: topology-placement
        - name: vnis
          configMap:
            name: topology-vnis
---
apiVersion: v1
kind: Service
metadata:
  name: topology-api
  namespace: ${MONITORING_NS}
spec:
  selector:
    app: topology-api
  ports:
    - name: http
      port: 8080
      targetPort: 8080
---
apiVersion: v1
kind: Service
metadata:
  name: topology-api-nodeport
  namespace: ${MONITORING_NS}
spec:
  type: NodePort
  selector:
    app: topology-api
  ports:
    - name: http
      port: 8080
      targetPort: 8080
      nodePort: ${TOPOLOGY_PORT}
EOF
  # Pick up script changes and wait for the API.
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" rollout restart deployment/topology-api >/dev/null 2>&1 || true
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" rollout status deployment/topology-api --timeout=2m >/dev/null 2>&1 || true
}

install_topology_data() {
  local kc=$1
  local placement="${OUT_DIR}/placement.json"
  if [[ ! -f "${placement}" ]]; then
    return 0
  fi
  mkdir -p "${RUN_DIR}"
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" create configmap topology-placement \
    --from-file=placement.json="${placement}" \
    --dry-run=client -o yaml \
    | KUBECONFIG="${kc}" kubectl apply -f - >/dev/null
  topology_vnis_json > "${RUN_DIR}/vnis.json"
  cp "${RUN_DIR}/vnis.json" "${OUT_DIR}/vnis.json" 2>/dev/null || true
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" create configmap topology-vnis \
    --from-file=vnis.json="${RUN_DIR}/vnis.json" \
    --dry-run=client -o yaml \
    | KUBECONFIG="${kc}" kubectl apply -f - >/dev/null
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" rollout restart deployment/topology-api \
    >/dev/null 2>&1 || true
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" rollout status deployment/topology-api \
    --timeout=2m >/dev/null 2>&1 || true
}

install_dashboard_configmap() {
  local kc=$1 hub_ip=$2
  local dashboard="${OUT_DIR}/grafana-dashboard.json"
  [[ -f "${dashboard}" ]] || return 0
  local rendered="${RUN_DIR}/grafana-dashboard.json"
  mkdir -p "${RUN_DIR}"
  sed "s|http://TOPOLOGY_API|http://${hub_ip}:${TOPOLOGY_PORT}|g" \
    "${dashboard}" > "${rendered}"
  echo "--- provision Grafana dashboard from ConfigMap ---"
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" create configmap plexus-dashboard \
    --from-file=dashboard-plexus.json="${rendered}" \
    --dry-run=client -o yaml \
    | KUBECONFIG="${kc}" kubectl apply -f - >/dev/null
  KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" label configmap plexus-dashboard \
    grafana_dashboard=1 --overwrite >/dev/null
}

ensure_demo_and() {
  local hub_kc
  hub_kc=$(kubeconfig_for "${HUB_NAME}")
  if KUBECONFIG="${hub_kc}" kubectl get administrativenetworkdomains -o name 2>/dev/null | grep -q .; then
    return 0
  fi
  echo "--- no ANDs found; creating demo AND 'blue' ---"
  KUBECONFIG="${hub_kc}" kubectl apply -f - >/dev/null <<EOF
apiVersion: plexus.io/v1beta1
kind: AdministrativeNetworkDomain
metadata:
  name: blue
spec:
  subnets:
    - name: web
      cidrs: ["10.1.0.0/24"]
      type: Public
    - name: app
      cidrs: ["10.1.10.0/24"]
      type: Private
    - name: db
      cidrs: ["10.1.20.0/24"]
      type: Isolated
EOF
  KUBECONFIG="${hub_kc}" kubectl wait --for=condition=Ready administrativenetworkdomain/blue --timeout=5m
}

ensure_demo_traffic() {
  local cluster kc ns
  for cluster in "${CLUSTERS[@]}"; do
    kc=$(kubeconfig_for "${cluster}")
    for ns in $(KUBECONFIG="${kc}" kubectl get namespaces \
        -l plexus.io/network-domain -o name 2>/dev/null | sed 's|namespace/||'); do
      if KUBECONFIG="${kc}" kubectl -n "${ns}" get pod plexus-obs-traffic >/dev/null 2>&1; then
        continue
      fi
      echo "--- demo traffic pod in ${cluster}/${ns} ---"
      KUBECONFIG="${kc}" kubectl -n "${ns}" run plexus-obs-traffic \
        --image=nicolaka/netshoot --restart=Never --labels=plexus.io/demo=true \
        --command -- sh -c 'while true; do curl -sk -o /dev/null --max-time 3 https://example.com; sleep 5; done'
    done
  done
}

apply_flowcollectors() {
  local cluster kc file
  for cluster in "${CLUSTERS[@]}"; do
    kc=$(kubeconfig_for "${cluster}")
    file=$(flowcollector_file "${cluster}")
    if [[ ! -f "${file}" ]]; then
      echo "WARNING: ${file} not found; skipping ${cluster}" >&2
      continue
    fi
    echo "--- apply ${file} to ${cluster} ---"
    KUBECONFIG="${kc}" kubectl apply -f "${file}"
  done
}

aggregator_healthy() {
  local cluster=$1 port
  port=$(sed -n 's/.*127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' \
    "${RUN_DIR}/port-forward-${cluster}.log" 2>/dev/null | tail -1)
  [[ -n "${port}" ]] && timeout 3 curl -sf "http://127.0.0.1:${port}/ready" >/dev/null 2>&1
}

start_aggregator() {
  local cluster=$1 kc=$2 hub_ip=$3
  local log="${RUN_DIR}/port-forward-${cluster}.log"
  local agg_log="${RUN_DIR}/aggregator-${cluster}.log"
  mkdir -p "${RUN_DIR}"
  if [[ -f "${RUN_DIR}/aggregator-${cluster}.pid" ]] \
      && [[ -f "${RUN_DIR}/port-forward-${cluster}.pid" ]] \
      && kill -0 "$(cat "${RUN_DIR}/aggregator-${cluster}.pid")" 2>/dev/null \
      && kill -0 "$(cat "${RUN_DIR}/port-forward-${cluster}.pid")" 2>/dev/null \
      && aggregator_healthy "${cluster}"; then
    echo "aggregator for ${cluster} already running; skipping"
    return
  fi
  rm -f "${RUN_DIR}/aggregator-${cluster}.pid" "${RUN_DIR}/port-forward-${cluster}.pid"
  echo "--- start hub puller for ${cluster} ---"
  nohup env KUBECONFIG="${kc}" kubectl -n "${MONITORING_NS}" port-forward svc/loki :3100 >"${log}" 2>&1 &
  local pf_pid=$!
  echo "${pf_pid}" > "${RUN_DIR}/port-forward-${cluster}.pid"

  local port=""
  local i
  for i in $(seq 1 60); do
    port=$(sed -n 's/.*127\.0\.0\.1:\([0-9][0-9]*\).*/\1/p' "${log}" | head -1)
    [[ -n "${port}" ]] && break
    sleep 0.5
  done
  if [[ -z "${port}" ]]; then
    echo "ERROR: port-forward for ${cluster} did not become ready" >&2
    cat "${log}" >&2 || true
    kill "${pf_pid}" 2>/dev/null || true
    return 1
  fi

  nohup python3 "${PLEXUS_DIR}/contrib/netobserv/loki-pull.py" \
    --source "http://127.0.0.1:${port}" \
    --target "http://${hub_ip}:${LOKI_PORT}" \
    --state "${RUN_DIR}/aggregator-${cluster}.state" \
    >>"${agg_log}" 2>&1 &
  echo $! > "${RUN_DIR}/aggregator-${cluster}.pid"
}

stop_aggregators() {
  local pidfile
  for pidfile in "${RUN_DIR}"/*.pid; do
    [[ -f "${pidfile}" ]] || continue
    kill "$(cat "${pidfile}")" 2>/dev/null || true
    rm -f "${pidfile}"
  done
}

verify_flow() {
  local hub_ip=$1
  local start
  start=$(date -d '15 minutes ago' +%s)000000000
  local i
  for i in $(seq 1 30); do
    if curl -sG "http://${hub_ip}:${LOKI_PORT}/loki/api/v1/query_range" \
        --data-urlencode 'query={app="netobserv-flowcollector"} | json | SrcSubnetLabel=~"PLEXUS:.*"' \
        --data-urlencode 'limit=1' \
        --data-urlencode "start=${start}" 2>/dev/null \
        | jq -e '.data.result | length > 0' >/dev/null 2>&1; then
      echo "observed a PLEXUS flow in the hub Loki"
      return 0
    fi
    sleep 5
  done
  echo "WARNING: no PLEXUS flow observed in the hub Loki after 150s" >&2
  if [[ "${STRICT_VERIFY}" == true ]]; then
    return 1
  fi
  return 0
}

wait_flowcollectors() {
  local cluster kc
  for cluster in "${CLUSTERS[@]}"; do
    kc=$(kubeconfig_for "${cluster}")
    echo "--- wait for FlowCollector on ${cluster} ---"
    KUBECONFIG="${kc}" kubectl wait --for=condition=Ready flowcollector/cluster --timeout=5m
  done
}

delete_stack() {
  stop_aggregators
  local cluster kc
  for cluster in "${CLUSTERS[@]}"; do
    kc=$(kubeconfig_for "${cluster}")
    echo "--- uninstall ${cluster} stack ---"
    KUBECONFIG="${kc}" helm uninstall netobserv -n "${NETOBS_NS}" 2>/dev/null || true
    KUBECONFIG="${kc}" helm uninstall loki -n "${MONITORING_NS}" 2>/dev/null || true
    KUBECONFIG="${kc}" helm uninstall trust-manager -n cert-manager 2>/dev/null || true
    KUBECONFIG="${kc}" helm uninstall cert-manager -n cert-manager 2>/dev/null || true
    KUBECONFIG="${kc}" kubectl delete flowcollector cluster --ignore-not-found 2>/dev/null || true
    KUBECONFIG="${kc}" kubectl delete networkpolicy allow-plexus-loki -n "${NETOBS_NS}" --ignore-not-found 2>/dev/null || true
    KUBECONFIG="${kc}" kubectl delete svc loki-nodeport grafana-nodeport -n "${MONITORING_NS}" --ignore-not-found 2>/dev/null || true
  done
  KUBECONFIG="$(kubeconfig_for "${HUB_NAME}")" helm uninstall grafana -n "${MONITORING_NS}" 2>/dev/null || true
  rm -rf "${RUN_DIR}"
}

recreate_environment() {
  echo "=== recreating kind clusters (hub + ${SPOKES} spoke(s)) ==="
  stop_aggregators
  rm -rf "${RUN_DIR}"
  "${SCRIPT_DIR}/plexus-kind-multi.sh" --delete || true
  "${SCRIPT_DIR}/plexus-kind-multi.sh" --spokes "${SPOKES}"
}

install_stack() {
  require_clusters
  local hub_kc
  hub_kc=$(kubeconfig_for "${HUB_NAME}")
  HUB_IP=$(hub_ip)

  if [[ "${SKIP_INSTALL}" != true ]]; then
    helm_repos
    local i
    for i in "${!CLUSTERS[@]}"; do
      install_cluster_stack "$(kubeconfig_for "${CLUSTERS[$i]}")" "${CLUSTERS[$i]}" "$(zone_for_index "${i}")"
    done
    install_hub_grafana "${hub_kc}"
    install_topology_api "${hub_kc}"
  fi

  if [[ "${SKIP_RENDER}" != true ]]; then
    if [[ "${SKIP_DEMO}" != true ]]; then
      ensure_demo_and
      ensure_demo_traffic
    fi
    render_flowcollectors "${HUB_IP}"
    apply_flowcollectors
    wait_flowcollectors
    install_topology_data "$(kubeconfig_for "${HUB_NAME}")"
    install_dashboard_configmap "$(kubeconfig_for "${HUB_NAME}")" "${HUB_IP}"
  fi

  if [[ "${SKIP_AGGREGATOR}" != true ]]; then
    local cluster
    for cluster in "${CLUSTERS[@]}"; do
      [[ "${cluster}" == "${HUB_NAME}" ]] && continue
      start_aggregator "${cluster}" "$(kubeconfig_for "${cluster}")" "${HUB_IP}"
    done
  fi

  if [[ "${SKIP_VERIFY}" != true ]]; then
    verify_flow "${HUB_IP}"
  fi

  echo ""
  echo "============================================"
  echo "  Plexus observability stack is ready"
  echo "============================================"
  echo "  Grafana: http://${HUB_IP}:${GRAFANA_PORT}  (admin / ${GRAFANA_ADMIN_PASSWORD})"
  echo "  Hub Loki: http://${HUB_IP}:${LOKI_PORT}"
  echo "  Kubeconfigs: $(kubeconfig_for "${HUB_NAME}") + spokes"
  echo ""
}

case "${ACTION}" in
  delete)
    require_clusters
    delete_stack
    ;;
  recreate)
    recreate_environment
    install_stack
    ;;
  install)
    install_stack
    ;;
esac
