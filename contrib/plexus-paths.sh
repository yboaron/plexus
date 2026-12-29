#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Where the demo writes what it generates.
#
# Kubeconfigs, the IPAM CA and its certificates, the IPAM database and the
# load balancer config all land under one directory inside the checkout
# rather than scattered across $HOME and /tmp. One place to look when
# something is wrong, one place to delete when you are done, and nothing
# belonging to the demo left outside the repository.
#
# output/ is in .gitignore, so none of it can be committed by accident.
#
# Override PLEXUS_OUT to put the whole tree elsewhere, or any individual
# directory to move just that one.
#
# Sourced by every script that needs one of these paths; defines no
# behaviour of its own.

PLEXUS_OUT="${PLEXUS_OUT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/output}"

PLEXUS_KUBECONFIG_DIR="${PLEXUS_KUBECONFIG_DIR:-${PLEXUS_OUT}/kubeconfigs}"
PLEXUS_IPAM_CERT_DIR="${PLEXUS_IPAM_CERT_DIR:-${PLEXUS_OUT}/ipam-certs}"
PLEXUS_IPAM_DATA_DIR="${PLEXUS_IPAM_DATA_DIR:-${PLEXUS_OUT}/ipam-data}"
PLEXUS_IPAM_LB_DIR="${PLEXUS_IPAM_LB_DIR:-${PLEXUS_OUT}/ipam-lb}"

# plexus_kubeconfig <cluster> — path to that cluster's kubeconfig.
plexus_kubeconfig() { echo "${PLEXUS_KUBECONFIG_DIR}/${1}.conf"; }
