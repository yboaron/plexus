#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Remove every trace of the kind demo environment, so the next bring-up
# starts from nothing.
#
# The per-environment teardowns (`plexus-kind-multi.sh --delete` and
# `plexus-kind.sh --delete`) remove the clusters, the FRR route reflector
# and the IPAM containers, but deliberately leave state that is expensive
# or dangerous to recreate on every teardown:
#
#   output/ipam-certs   the IPAM CA and leaf certificates. Clusters receive
#                       the CA once, at ovn-k deploy time, so regenerating
#                       it under a running environment breaks every cluster
#                       at once. Safe to remove here only because the
#                       clusters go first.
#   plexus-ipam-hatest* the standalone HA harness. It removes its own
#                       containers on exit, but --keep or a hard kill leaves
#                       them, and its directories always survive.
#
# Container images are NOT removed: rebuilding ovn-k alone is most of the
# 25 minutes a bring-up takes, and a stale image is not the kind of leftover
# that breaks a run. Remove them by hand if that is what you want:
#
#   docker rmi localhost/ovn-daemonset-fedora:ext-ipam \
#              localhost/plexus-controller:ext-ipam \
#              localhost/atlas-ipam:ext-ipam
#
# Usage:
#   contrib/plexus-kind-clean.sh
#
# Environment:
#   OCI_BIN   container CLI  (default: docker)

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=contrib/plexus-paths.sh
source "${SCRIPT_DIR}/plexus-paths.sh"
OCI_BIN="${OCI_BIN:-docker}"

echo "=== Deleting kind environments ==="
# Both, unconditionally: either may have been the one that ran, and each is
# a no-op when its clusters do not exist.
OCI_BIN="$OCI_BIN" "${SCRIPT_DIR}/plexus-kind-multi.sh" --delete || true
OCI_BIN="$OCI_BIN" "${SCRIPT_DIR}/plexus-kind.sh" --delete 2>/dev/null || true

echo
echo "=== Removing standalone HA harness containers ==="
hatest="${IPAM_CONTAINER:-plexus-ipam-hatest}"
for c in "$hatest" "${hatest}-a" "${hatest}-b" "${hatest}-db"; do
  if $OCI_BIN ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$c"; then
    echo "Removing ${c}..."
    $OCI_BIN rm -f "$c" >/dev/null 2>&1 || true
  fi
done

echo
echo "=== Removing generated state ==="
# Everything current lives under output/, so that one directory is the whole
# of it. The /tmp glob stays for environments built before the move, and
# for anything an older revision of these scripts left behind -- a
# hand-maintained list would miss those.
for d in "${PLEXUS_OUT}" "$(dirname "${PLEXUS_OUT}")/out" /tmp/plexus-ipam-*; do
  if [ -e "$d" ]; then
    echo "Removing ${d}..."
    rm -rf "$d"
  fi
done

# Kubeconfigs used to be written straight into $HOME; the per-cluster
# teardown now only knows about the new location, so clean those up too.
for f in "${HOME}"/plexus-hub.conf "${HOME}"/plexus-spoke-*.conf "${HOME}"/plexus.conf; do
  if [ -e "$f" ]; then
    echo "Removing legacy ${f}..."
    rm -f "$f"
  fi
done

echo
echo "=== What is left ==="
leftover_clusters="$(kind get clusters 2>/dev/null | grep -E '^plexus-' || true)"
if [ -n "$leftover_clusters" ]; then
  echo "WARNING: kind clusters still present:"
  echo "$leftover_clusters" | sed 's/^/  /'
else
  echo "No plexus kind clusters."
fi

leftover_containers="$($OCI_BIN ps -a --format '{{.Names}}' 2>/dev/null \
  | grep -E '^(plexus-|ovn-)' || true)"
if [ -n "$leftover_containers" ]; then
  echo "WARNING: containers still present:"
  echo "$leftover_containers" | sed 's/^/  /'
else
  echo "No plexus containers."
fi

images="$($OCI_BIN images --format '{{.Repository}}:{{.Tag}}' 2>/dev/null \
  | grep -E ':ext-ipam$' || true)"
if [ -n "$images" ]; then
  echo "Images kept (a rebuild would take ~25 min):"
  echo "$images" | sed 's/^/  /'
fi

echo
echo "Done. The next bring-up starts from scratch."
