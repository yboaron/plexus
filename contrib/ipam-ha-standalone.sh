#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Bring up the external IPAM plugin in its highly available form and verify
# a failover, without any Kubernetes.
#
# The HA stack is PostgreSQL, two server replicas electing a leader, and a
# load balancer -- all containers on the kind Docker network. None of that
# needs a cluster, so this runs in a couple of minutes and is the quickest
# way to see the behaviour, or to reproduce a failover bug, without waiting
# for the full demo environment.
#
# It uses the same deploy functions the kind scripts use, so what it brings
# up is the same thing `--external-ipam --ipam-ha` would.
#
# Usage:
#   contrib/ipam-ha-standalone.sh [OPTIONS]
#
# Options:
#   --no-mtls   Run the stack in plaintext with authentication disabled
#   --keep      Leave the containers running afterwards (default: remove them)
#   --no-build  Use the existing IPAM image instead of building one
#
# Safe to run alongside a live kind environment: the containers, port and
# certificates are namespaced under plexus-ipam-hatest so nothing here
# touches the plexus-ipam server the clusters are using.
#
# Environment:
#   IPAM_IMAGE       image to run      (default: localhost/atlas-ipam:dev)
#   ATLAS_IPAM_PATH  source to build   (default: ../atlas-ipam-dev)
#   OCI_BIN          docker or podman  (default: docker)
#   IPAM_CONTAINER   name prefix       (default: plexus-ipam-hatest)
#   IPAM_PORT        published port    (default: 9600)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PLEXUS_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
# Sourced here rather than relying on plexus-kind-common.sh further down:
# the defaults below are expressed in terms of PLEXUS_OUT.
# shellcheck source=contrib/plexus-paths.sh
source "${SCRIPT_DIR}/plexus-paths.sh"

OCI_BIN="${OCI_BIN:-docker}"
IPAM_IMAGE="${IPAM_IMAGE:-localhost/atlas-ipam:dev}"
ATLAS_IPAM_PATH="${ATLAS_IPAM_PATH:-${PLEXUS_DIR}/../atlas-ipam-dev}"

# Isolated by default. This harness shares the kind Docker network with a
# real environment if one happens to exist, so it must not reuse that
# environment's container name, port, or certificate directory: it deletes
# its containers on exit, and taking over "plexus-ipam" would leave the
# clusters with no IPAM server at all.
IPAM_CONTAINER="${IPAM_CONTAINER:-plexus-ipam-hatest}"
IPAM_PORT="${IPAM_PORT:-9600}"
IPAM_CERT_DIR_OVERRIDE="${IPAM_CERT_DIR_OVERRIDE:-${PLEXUS_OUT}/${IPAM_CONTAINER}-certs}"
IPAM_LB_CONF_DIR="${IPAM_LB_CONF_DIR:-${PLEXUS_OUT}/${IPAM_CONTAINER}-lb}"
WITH_MTLS=true
KEEP=false
BUILD=true

usage() { sed -n '3,28p' "$0"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-mtls)  WITH_MTLS=false; shift ;;
    --keep)     KEEP=true; shift ;;
    --no-build) BUILD=false; shift ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

export OCI_BIN IPAM_IMAGE IPAM_CONTAINER IPAM_PORT
export IPAM_CERT_DIR_OVERRIDE IPAM_LB_CONF_DIR

# shellcheck source=/dev/null
source "${SCRIPT_DIR}/plexus-kind-common.sh"

cleanup() {
  if [ "$KEEP" = true ]; then
    echo ""
    echo "Containers left running (--keep). Remove them with:"
    echo "  ${OCI_BIN} rm -f ${IPAM_CONTAINER} ${IPAM_CONTAINER}-a ${IPAM_CONTAINER}-b ${IPAM_CONTAINER}-db"
    return
  fi
  echo ""
  cleanup_ipam_container
}
trap cleanup EXIT

if [ "$BUILD" = true ]; then
  if [ ! -d "$ATLAS_IPAM_PATH" ]; then
    echo "error: no IPAM source at ${ATLAS_IPAM_PATH}; pass --no-build to use an existing image" >&2
    exit 1
  fi
  echo "Building ${IPAM_IMAGE} from ${ATLAS_IPAM_PATH}..."
  $OCI_BIN build -q -t "$IPAM_IMAGE" "$ATLAS_IPAM_PATH" >/dev/null
fi

# The deploy functions put everything on the kind network; it normally
# exists because a cluster created it, but there is no cluster here.
if ! $OCI_BIN network inspect kind >/dev/null 2>&1; then
  echo "Creating the kind Docker network..."
  $OCI_BIN network create kind >/dev/null
fi

if [ "$WITH_MTLS" = true ]; then
  # Two identities: the probe the health check and the tests use, and one
  # more so the PKI looks like the real environment's. These go in this
  # harness's own certificate directory, so no cluster's trust bundle is
  # affected even though generate_ipam_certs is additive.
  generate_ipam_certs "${IPAM_PROBE_CLUSTER:-plexus-hub}" plexus-spoke-1
  # verify-ipam-ha.sh runs as a separate process and reads IPAM_CERT_DIR to
  # find the PKI. Without this it would fall back to the default directory
  # and present a live environment's certificates to this harness's server,
  # which fails the handshake and looks like two dead replicas.
  export IPAM_CERT_DIR
fi

deploy_ipam_ha_stack

echo ""
$OCI_BIN ps --filter "name=${IPAM_CONTAINER}" --format '{{.Names}}\t{{.Status}}'
echo ""

"${SCRIPT_DIR}/verify-ipam-ha.sh"
