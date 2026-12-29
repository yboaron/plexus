#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Verify the Plexus external-IPAM PoC on a running kind environment:
#   - the AND is Ready
#   - the external IPAM service reports ready (optional --ipam-url)
#   - every cluster rendered the same CUDN with ipam.mode=External
#   - one test pod per cluster gets a distinct address from the stretched subnet
#
# Usage:
#   contrib/verify-external-ipam.sh [OPTIONS]
#
# Options:
#   --hub NAME           Hub cluster name (default: plexus-hub)
#   --spokes N           Number of spoke clusters (default: 1)
#   --spoke-prefix P     Spoke cluster name prefix (default: plexus-spoke)
#   --and NAME           AND name (default: cockroach-vpc)
#   --subnet NAME        Subnet name (default: db)
#   --cidr CIDR          Subnet CIDR, IPv4 (default: 10.50.0.0/16)
#   --ipam-url URL       External IPAM base URL (optional; e.g. http://127.0.0.1:9500)
#   --keep               Keep the test pods for debugging
#
# Kubeconfigs come from contrib/plexus-paths.sh, as for the kind scripts.

set -euo pipefail

# shellcheck source=contrib/plexus-paths.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/plexus-paths.sh"

HUB_NAME="plexus-hub"
SPOKE_COUNT=1
SPOKE_PREFIX="plexus-spoke"
AND_NAME="cockroach-vpc"
SUBNET_NAME="db"
AND_CIDR="10.50.0.0/16"
IPAM_URL=""
KEEP=false
POD_IMAGE="${POD_IMAGE:-registry.k8s.io/pause:3.10}"

usage() {
  cat <<'EOF'
Usage: contrib/verify-external-ipam.sh [OPTIONS]

  --hub NAME           Hub cluster name (default: plexus-hub)
  --spokes N           Number of spoke clusters (default: 1)
  --spoke-prefix P     Spoke cluster name prefix (default: plexus-spoke)
  --and NAME           AND name (default: cockroach-vpc)
  --subnet NAME        Subnet name (default: db)
  --cidr CIDR          Subnet CIDR, IPv4 (default: 10.50.0.0/16)
  --ipam-url URL       External IPAM base URL (optional)
  --keep               Keep the test pods for debugging
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hub)          HUB_NAME="$2"; shift 2 ;;
    --spokes)       SPOKE_COUNT="$2"; shift 2 ;;
    --spoke-prefix) SPOKE_PREFIX="$2"; shift 2 ;;
    --and)          AND_NAME="$2"; shift 2 ;;
    --subnet)       SUBNET_NAME="$2"; shift 2 ;;
    --cidr)         AND_CIDR="$2"; shift 2 ;;
    --ipam-url)     IPAM_URL="$2"; shift 2 ;;
    --keep)         KEEP=true; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              echo "Unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [[ "$AND_CIDR" == *:* ]]; then
  echo "error: this verification currently parses IPv4 pod annotations; got ${AND_CIDR}" >&2
  exit 1
fi

kubeconfig_for() { plexus_kubeconfig "$1"; }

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
namespace="${AND_NAME}-${SUBNET_NAME}"
cudn="${AND_NAME}-${SUBNET_NAME}"

echo "=== External IPAM verification ==="
echo "AND: ${AND_NAME}  subnet: ${SUBNET_NAME}  CIDR: ${AND_CIDR}"
echo "namespace/CUDN: ${namespace}"
echo ""

echo "--- AND status ---"
KUBECONFIG="$hub_kc" kubectl wait \
  --for=condition=Ready "administrativenetworkdomain/${AND_NAME}" --timeout=5m
KUBECONFIG="$hub_kc" kubectl get "administrativenetworkdomain/${AND_NAME}" -o wide

# With mTLS the plugin answers nobody without a client certificate, so reuse
# the ones the kind scripts generated. Any valid identity may read /v1/status.
CERT_DIR="${IPAM_CERT_DIR:-${PLEXUS_IPAM_CERT_DIR}}"
ipam_curl_args=()
if [ -f "${CERT_DIR}/ca.crt" ] && [ -f "${CERT_DIR}/${HUB_NAME}.crt" ]; then
  ipam_curl_args=(
    --cacert "${CERT_DIR}/ca.crt"
    --cert "${CERT_DIR}/${HUB_NAME}.crt"
    --key "${CERT_DIR}/${HUB_NAME}.key"
    --resolve "${IPAM_CONTAINER:-plexus-ipam}:${IPAM_PORT:-9500}:127.0.0.1"
  )
  : "${IPAM_URL:=https://${IPAM_CONTAINER:-plexus-ipam}:${IPAM_PORT:-9500}}"
fi

if [ -n "$IPAM_URL" ]; then
  echo ""
  echo "--- external IPAM status (${IPAM_URL}) ---"
  status="$(curl -fsS "${ipam_curl_args[@]}" "${IPAM_URL%/}/v1/status")"
  echo "$status"
  if command -v jq >/dev/null 2>&1; then
    echo "$status" | jq -e '.ready == true' >/dev/null
  else
    echo "$status" | grep -q '"ready"[[:space:]]*:[[:space:]]*true'
  fi
fi

declare -A pod_names=()
declare -A pod_ips=()

cleanup() {
  if [ "$KEEP" = true ]; then
    return
  fi
  for cluster in "${!pod_names[@]}"; do
    KUBECONFIG="$(kubeconfig_for "$cluster")" \
      kubectl -n "$namespace" delete pod "${pod_names[$cluster]}" --ignore-not-found >/dev/null 2>&1 || true
  done
}
trap cleanup EXIT

# Match the subnet's first two IPv4 octets inside the OVN pod-networks
# annotation; the annotation also carries the cluster default-network address.
cidr_prefix="$(echo "$AND_CIDR" | awk -F. '{print $1"."$2"."}')"
cidr_regex="${cidr_prefix//./\\.}[0-9]+\\.[0-9]+/[0-9]+"

index=0
for cluster in "${clusters[@]}"; do
  index=$((index + 1))
  kc="$(kubeconfig_for "$cluster")"
  echo ""
  echo "--- cluster ${cluster} ---"

  mode="$(KUBECONFIG="$kc" kubectl get cudn "$cudn" -o jsonpath='{.spec.network.layer2.ipam.mode}' 2>/dev/null || true)"
  if [ "$mode" != "External" ]; then
    echo "error: CUDN ${cudn} on ${cluster} has ipam.mode='${mode}', want External" >&2
    exit 1
  fi
  echo "CUDN ${cudn}: ipam.mode=External"

  pod="plexus-ipam-check-${index}"
  pod_names["$cluster"]="$pod"
  KUBECONFIG="$kc" kubectl -n "$namespace" delete pod "$pod" --ignore-not-found >/dev/null 2>&1 || true
  KUBECONFIG="$kc" kubectl -n "$namespace" run "$pod" \
    --image="$POD_IMAGE" --restart=Never --labels=app=plexus-ipam-check >/dev/null
  KUBECONFIG="$kc" kubectl -n "$namespace" wait --for=condition=Ready "pod/$pod" --timeout=3m

  annotation="$(KUBECONFIG="$kc" kubectl -n "$namespace" get pod "$pod" \
    -o jsonpath='{.metadata.annotations.k8s\.ovn\.org/pod-networks}')"
  ip="$(echo "$annotation" | grep -oE "$cidr_regex" | head -1 || true)"
  if [ -z "$ip" ]; then
    echo "error: pod ${pod} on ${cluster} has no address in ${AND_CIDR}" >&2
    echo "annotation: ${annotation}" >&2
    exit 1
  fi
  pod_ips["$cluster"]="$ip"
  echo "pod ${pod}: ${ip}"
done

echo ""
echo "--- address uniqueness ---"
duplicates="$(printf '%s\n' "${pod_ips[@]}" | sort | uniq -d)"
if [ -n "$duplicates" ]; then
  echo "error: duplicate addresses across clusters: ${duplicates}" >&2
  exit 1
fi
for cluster in "${clusters[@]}"; do
  echo "  ${cluster}: ${pod_ips[$cluster]}"
done

echo ""
echo "External IPAM verification passed."
