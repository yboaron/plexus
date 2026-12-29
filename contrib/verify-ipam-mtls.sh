#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Verify that the external IPAM plugin authenticates callers by certificate.
#
# The point of mTLS here is not that TLS is on; it is that a cluster can no
# longer claim to be a different cluster. With the dev header authenticator,
# any caller who could reach the plugin could type any cluster name and
# release that cluster's addresses. So this checks the three ways that must
# now fail, not just the one that must work:
#
#   1. a valid client certificate is accepted                      -> 200
#   2. no client certificate at all is refused at the handshake    -> no TLS
#   3. a certificate from an untrusted CA is refused, even with a
#      Common Name naming a real cluster                           -> no TLS
#   4. a valid certificate used against another cluster's path     -> 403
#
# Case 4 is the one that makes the per-cluster scoping real: the handshake
# succeeds, so only the server-side identity check can reject it.
#
# Usage:
#   contrib/verify-ipam-mtls.sh [OPTIONS]
#
# Options:
#   --hub NAME        Hub cluster name (default: plexus-hub)
#   --spokes N        Number of spoke clusters (default: 2)
#   --spoke-prefix P  Spoke cluster name prefix (default: plexus-spoke)
#   --cert-dir DIR    Where the kind scripts put the PKI
#                     (default: output/ipam-certs)
#   --port PORT       Plugin port published on 127.0.0.1 (default: 9500)

set -euo pipefail

# shellcheck source=contrib/plexus-paths.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/plexus-paths.sh"

HUB_NAME="plexus-hub"
SPOKE_COUNT=2
SPOKE_PREFIX="plexus-spoke"
CERT_DIR="${IPAM_CERT_DIR:-${PLEXUS_IPAM_CERT_DIR}}"
PORT="${IPAM_PORT:-9500}"
IPAM_HOST="${IPAM_CONTAINER:-plexus-ipam}"

usage() { sed -n '3,30p' "$0"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --hub)          HUB_NAME="$2"; shift 2 ;;
    --spokes)       SPOKE_COUNT="$2"; shift 2 ;;
    --spoke-prefix) SPOKE_PREFIX="$2"; shift 2 ;;
    --cert-dir)     CERT_DIR="$2"; shift 2 ;;
    --port)         PORT="$2"; shift 2 ;;
    -h|--help)      usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

if [ ! -f "${CERT_DIR}/ca.crt" ]; then
  echo "error: no CA at ${CERT_DIR}/ca.crt; was the environment brought up with mTLS?" >&2
  exit 1
fi

BASE="https://${IPAM_HOST}:${PORT}"
RESOLVE=(--resolve "${IPAM_HOST}:${PORT}:127.0.0.1")

# http_code runs curl and prints just the status code. curl already writes
# "000" when no HTTP response happened at all -- which is what a refused
# handshake looks like -- so the non-zero exit is swallowed rather than
# turned into a second code.
http_code() {
  curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${RESOLVE[@]}" "$@" 2>/dev/null || true
}

# as_cluster CLUSTER PATH -> HTTP status code.
as_cluster() {
  local cluster=$1 path=$2
  http_code \
    --cacert "${CERT_DIR}/ca.crt" \
    --cert "${CERT_DIR}/${cluster}.crt" \
    --key "${CERT_DIR}/${cluster}.key" \
    "${BASE}${path}"
}

echo "=== External IPAM mTLS: identity is proven, not claimed ==="
echo "plugin:    ${BASE}"
echo "cert dir:  ${CERT_DIR}"
echo ""

echo "--- 1. a valid client certificate is accepted ---"
code="$(as_cluster "$HUB_NAME" /v1/status)"
if [ "$code" != "200" ]; then
  echo "error: ${HUB_NAME} got HTTP ${code} on /v1/status, want 200" >&2
  exit 1
fi
echo "  ${HUB_NAME} -> 200"

echo ""
echo "--- 2. no client certificate is refused at the handshake ---"
code="$(http_code --cacert "${CERT_DIR}/ca.crt" "${BASE}/v1/status")"
if [ "$code" != "000" ]; then
  echo "error: a caller with no certificate got HTTP ${code}; it must not connect" >&2
  exit 1
fi
echo "  no certificate -> connection refused"

echo ""
echo "--- 3. a certificate from an untrusted CA is refused ---"
# Same Common Name as a real cluster, different CA. If the server verified
# the chain only loosely, this is what would get through.
rogue="$(mktemp -d)"
trap 'rm -rf "$rogue"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 \
  -keyout "${rogue}/ca.key" -out "${rogue}/ca.crt" \
  -subj "/CN=rogue-ca" >/dev/null 2>&1
openssl req -newkey rsa:2048 -nodes \
  -keyout "${rogue}/client.key" -out "${rogue}/client.csr" \
  -subj "/CN=${HUB_NAME}" >/dev/null 2>&1
openssl x509 -req -in "${rogue}/client.csr" \
  -CA "${rogue}/ca.crt" -CAkey "${rogue}/ca.key" -CAcreateserial \
  -out "${rogue}/client.crt" -days 1 \
  -extfile <(printf 'extendedKeyUsage=clientAuth\n') >/dev/null 2>&1

code="$(http_code --cacert "${CERT_DIR}/ca.crt" \
  --cert "${rogue}/client.crt" --key "${rogue}/client.key" \
  "${BASE}/v1/status")"
if [ "$code" != "000" ]; then
  echo "error: a forged certificate for ${HUB_NAME} got HTTP ${code}; it must not connect" >&2
  exit 1
fi
echo "  forged CN=${HUB_NAME} from an untrusted CA -> connection refused"

echo ""
echo "--- 4. a valid certificate cannot act for another cluster ---"
if [ "$SPOKE_COUNT" -lt 1 ]; then
  echo "  skipped: needs at least one spoke"
else
  victim="${SPOKE_PREFIX}-1"
  # The handshake succeeds here -- the certificate is genuine. Only the
  # server's identity-versus-path check stands between the hub and the
  # spoke's allocations.
  code="$(as_cluster "$HUB_NAME" "/v1/networks/any-network/clusters/${victim}/allocations")"
  if [ "$code" != "403" ]; then
    echo "error: ${HUB_NAME} reading ${victim}'s allocations got HTTP ${code}, want 403" >&2
    exit 1
  fi
  echo "  ${HUB_NAME} acting as ${victim} -> 403"
fi

echo ""
echo "mTLS verification passed."
