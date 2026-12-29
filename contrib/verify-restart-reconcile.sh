#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Verify the external-IPAM restart reconcile on a running kind environment.
#
# The leak this guards against can only happen in one window: a pod deleted
# while cluster-manager is down. In steady state the delete event releases the
# address; with cluster-manager stopped there is no event, and because nothing
# is cached locally -- the plugin is the only record -- nothing would ever
# notice the allocation again. So the test has to reproduce that window
# exactly, rather than just restarting cluster-manager and asserting nothing
# broke.
#
#   1. create a pod, record its address and workload_id from the plugin
#   2. stop cluster-manager
#   3. delete the pod while it is down   <- the allocation is now orphaned
#   4. start cluster-manager
#   5. the allocation must be gone from the plugin
#
# Step 5 is also asserted negatively: a second, untouched pod's allocation must
# still be there afterwards. A reconcile that released everything would pass
# step 5 on its own.
#
# Usage:
#   contrib/verify-restart-reconcile.sh --ipam-url URL [OPTIONS]
#
# Options:
#   --hub NAME           Hub cluster name (default: plexus-hub)
#   --and NAME           AND name (default: cockroach-vpc)
#   --subnet NAME        Subnet name (default: db)
#   --cidr CIDR          Subnet CIDR, IPv4 (default: 10.50.0.0/16)
#   --ipam-url URL       External IPAM base URL (required)
#   --timeout SECONDS    How long to wait for the reconcile (default: 180)
#
# Kubeconfigs come from contrib/plexus-paths.sh, as for the kind
# scripts.

set -euo pipefail

# shellcheck source=contrib/plexus-paths.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/plexus-paths.sh"

HUB_NAME="plexus-hub"
AND_NAME="cockroach-vpc"
SUBNET_NAME="db"
AND_CIDR="10.50.0.0/16"
IPAM_URL=""
RECONCILE_TIMEOUT=180
POD_IMAGE="${POD_IMAGE:-registry.k8s.io/pause:3.10}"

usage() {
  sed -n '3,36p' "$0"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hub)        HUB_NAME="$2"; shift 2 ;;
    --and)        AND_NAME="$2"; shift 2 ;;
    --subnet)     SUBNET_NAME="$2"; shift 2 ;;
    --cidr)       AND_CIDR="$2"; shift 2 ;;
    --ipam-url)   IPAM_URL="$2"; shift 2 ;;
    --timeout)    RECONCILE_TIMEOUT="$2"; shift 2 ;;
    -h|--help)    usage; exit 0 ;;
    *)            echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

# When the environment was brought up with mTLS the plugin will not answer
# without a client certificate, so reuse the ones the kind scripts generated.
# This test speaks as the hub, which is also the cluster it acts on.
CERT_DIR="${IPAM_CERT_DIR:-${PLEXUS_IPAM_CERT_DIR}}"
curl_args=()
if [ -f "${CERT_DIR}/ca.crt" ] && [ -f "${CERT_DIR}/${HUB_NAME}.crt" ]; then
  curl_args=(
    --cacert "${CERT_DIR}/ca.crt"
    --cert "${CERT_DIR}/${HUB_NAME}.crt"
    --key "${CERT_DIR}/${HUB_NAME}.key"
    --resolve "${IPAM_CONTAINER:-plexus-ipam}:${IPAM_PORT:-9500}:127.0.0.1"
  )
  : "${IPAM_URL:=https://${IPAM_CONTAINER:-plexus-ipam}:${IPAM_PORT:-9500}}"
  echo "using mTLS client credentials from ${CERT_DIR}"
fi

if [ -z "$IPAM_URL" ]; then
  # Discover it the same way the kind scripts publish it, so callers that
  # already have the environment up do not have to pass an address.
  ipam_ip="$(${OCI_BIN:-docker} inspect "${IPAM_CONTAINER:-plexus-ipam}" \
    -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' 2>/dev/null \
    | awk '{print $1}')"
  if [ -z "$ipam_ip" ]; then
    echo "error: --ipam-url not given and the ${IPAM_CONTAINER:-plexus-ipam} container was not found" >&2
    exit 1
  fi
  IPAM_URL="http://${ipam_ip}:${IPAM_PORT:-9500}"
  echo "discovered external IPAM at ${IPAM_URL}"
fi
IPAM_URL="${IPAM_URL%/}"

if ! command -v jq >/dev/null 2>&1; then
  echo "error: jq is required" >&2
  exit 1
fi

KC="$(plexus_kubeconfig "$HUB_NAME")"
if [ ! -f "$KC" ]; then
  echo "error: kubeconfig not found: ${KC}" >&2
  exit 1
fi
export KUBECONFIG="$KC"

NAMESPACE="${AND_NAME}-${SUBNET_NAME}"
CUDN="${AND_NAME}-${SUBNET_NAME}"

# The plugin keys networks by an RFC 1123 label, which is what cluster-manager
# sends after sanitizing OVN's internal name ("cluster_udn_<cudn>"). Mirror
# that transform here rather than guessing: getting it wrong would make every
# lookup below silently return an empty list, which reads as a pass.
NETWORK_LABEL="$(printf 'cluster_udn_%s' "$CUDN" \
  | tr '[:upper:]' '[:lower:]' \
  | sed -e 's/[^a-z0-9]/-/g' -e 's/^-*//' -e 's/-*$//')"

ALLOC_URL="${IPAM_URL}/v1/networks/${NETWORK_LABEL}/clusters/${HUB_NAME}/allocations"

# list_allocations prints "<workload_id> <ip>[,<ip>...]" per allocation,
# following pagination.
list_allocations() {
  local cont="" page
  while :; do
    if [ -n "$cont" ]; then
      page="$(curl -fsS "${curl_args[@]}" --get --data-urlencode "continue=${cont}" "$ALLOC_URL")"
    else
      page="$(curl -fsS "${curl_args[@]}" "$ALLOC_URL")"
    fi
    echo "$page" | jq -r '.references[]? | "\(.workload_id) \(.ips | join(","))"'
    cont="$(echo "$page" | jq -r '.continue // ""')"
    [ -z "$cont" ] && break
  done
}

# workload_for_ip resolves a pod address to the workload_id holding it.
#
# Deriving the ID from the nadKey convention instead would couple this test to
# an internal naming detail; if that convention changed, every lookup would
# return nothing and the test would read as a pass.
workload_for_ip() {
  list_allocations | awk -v ip="$1" '
    { n = split($2, ips, ","); for (i = 1; i <= n; i++) if (ips[i] == ip) { print $1; exit } }'
}

holds_allocation() {
  list_allocations | awk '{print $1}' | grep -qx "$1"
}

pod_subnet_ip() {
  local prefix regex
  prefix="$(echo "$AND_CIDR" | awk -F. '{print $1"."$2"."}')"
  regex="${prefix//./\\.}[0-9]+\\.[0-9]+/[0-9]+"
  kubectl -n "$NAMESPACE" get pod "$1" \
    -o jsonpath='{.metadata.annotations.k8s\.ovn\.org/pod-networks}' \
    | grep -oE "$regex" | head -1
}

create_pod() {
  kubectl -n "$NAMESPACE" delete pod "$1" --ignore-not-found >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" run "$1" \
    --image="$POD_IMAGE" --restart=Never --labels=app=plexus-reconcile-check >/dev/null
  kubectl -n "$NAMESPACE" wait --for=condition=Ready "pod/$1" --timeout=3m >/dev/null
}

cm_pods() {
  kubectl -n ovn-kubernetes get pods -l name=ovnkube-control-plane \
    --no-headers 2>/dev/null | wc -l
}

stop_cluster_manager() {
  kubectl -n ovn-kubernetes scale deployment/ovnkube-control-plane --replicas=0 >/dev/null
  # Waiting on the pod count, not on `rollout status`: at replicas=0 the
  # rollout is "complete" the moment the spec changes, while the old pod is
  # still terminating -- and a terminating cluster-manager still processes
  # the pod delete this test depends on not being seen.
  local deadline=$((SECONDS + 300))
  while [ "$(cm_pods)" != "0" ]; do
    if [ $SECONDS -ge $deadline ]; then
      echo "error: cluster-manager pods still present 300s after scaling to 0" >&2
      exit 1
    fi
    sleep 2
  done
}

start_cluster_manager() {
  kubectl -n ovn-kubernetes scale deployment/ovnkube-control-plane --replicas=1 >/dev/null
  kubectl -n ovn-kubernetes rollout status deployment/ovnkube-control-plane --timeout=5m >/dev/null
}

VICTIM="plexus-reconcile-victim"
BYSTANDER="plexus-reconcile-bystander"

cleanup() {
  kubectl -n ovn-kubernetes scale deployment/ovnkube-control-plane --replicas=1 >/dev/null 2>&1 || true
  kubectl -n "$NAMESPACE" delete pod "$VICTIM" "$BYSTANDER" --ignore-not-found >/dev/null 2>&1 || true
}
trap cleanup EXIT

echo "=== Restart reconcile: orphaned allocations are released ==="
echo "network label: ${NETWORK_LABEL}"
echo "cluster:       ${HUB_NAME}"
echo ""

echo "--- creating the victim and bystander pods ---"
create_pod "$VICTIM"
create_pod "$BYSTANDER"

victim_ip="$(pod_subnet_ip "$VICTIM")"
bystander_ip="$(pod_subnet_ip "$BYSTANDER")"

echo ""
echo "--- both allocations are present in the plugin ---"
victim_workload="$(workload_for_ip "$victim_ip")"
bystander_workload="$(workload_for_ip "$bystander_ip")"
if [ -z "$victim_workload" ] || [ -z "$bystander_workload" ]; then
  echo "error: could not find an allocation for ${victim_ip} and/or ${bystander_ip}" >&2
  echo "allocations:" >&2
  list_allocations >&2
  exit 1
fi
echo "  ${VICTIM}:    ${victim_ip}  (${victim_workload})"
echo "  ${BYSTANDER}: ${bystander_ip}  (${bystander_workload})"

echo ""
echo "--- stopping cluster-manager ---"
stop_cluster_manager

echo "--- deleting ${VICTIM} while cluster-manager is down ---"
kubectl -n "$NAMESPACE" delete pod "$VICTIM" --wait=true >/dev/null

# The point of the whole test: with no cluster-manager to see the delete, the
# address is still booked. If it is already gone, something else released it
# and the reconcile is not what is being measured.
if ! holds_allocation "$victim_workload"; then
  echo "error: ${victim_workload} was released while cluster-manager was down;" >&2
  echo "       the test cannot show the reconcile did it" >&2
  exit 1
fi
echo "  allocation is now orphaned (still held, no pod)"

echo ""
echo "--- starting cluster-manager ---"
start_cluster_manager

echo "--- waiting for the reconcile to release the orphan ---"
deadline=$((SECONDS + RECONCILE_TIMEOUT))
while holds_allocation "$victim_workload"; do
  if [ $SECONDS -ge $deadline ]; then
    echo "error: ${victim_workload} still held ${RECONCILE_TIMEOUT}s after restart" >&2
    echo "allocations:" >&2
    list_allocations >&2
    echo "cluster-manager log:" >&2
    kubectl -n ovn-kubernetes logs deployment/ovnkube-control-plane \
      -c ovnkube-cluster-manager --tail=50 >&2 2>/dev/null || true
    exit 1
  fi
  sleep 5
done
echo "  orphan released"

echo ""
echo "--- the untouched pod kept its address ---"
# Without this, a reconcile that released every allocation would pass.
if ! holds_allocation "$bystander_workload"; then
  echo "error: ${bystander_workload} was released, but its pod is still running" >&2
  exit 1
fi
still_ip="$(pod_subnet_ip "$BYSTANDER")"
if [ "$still_ip" != "$bystander_ip" ]; then
  echo "error: ${BYSTANDER} address changed: ${bystander_ip} -> ${still_ip}" >&2
  exit 1
fi
echo "  ${BYSTANDER}: ${bystander_ip} (unchanged)"

echo ""
echo "Restart reconcile verification passed."
