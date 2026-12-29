#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Shared helpers for Plexus KIND cluster scripts.
# Sourced by plexus-kind.sh and plexus-kind-multi.sh.

set -euo pipefail

PLEXUS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=contrib/plexus-paths.sh
source "${PLEXUS_DIR}/contrib/plexus-paths.sh"
OVN_KUBERNETES_PATH="${OVN_KUBERNETES_PATH:-}"
OCI_BIN="${OCI_BIN:-docker}"

# Keep in sync with ovn-kubernetes/contrib/kind-common.sh FRR constants.
readonly FRR_K8S_GIT_REF="b43efcb206be"
readonly FRR_K8S_UPSTREAM_FRR_IMAGE="quay.io/frrouting/frr:10.4.1"
readonly FRR_K8S_ALL_IN_ONE_UPSTREAM_FRR_IMAGE="quay.io/frrouting/frr:10.4.3"
readonly FRR_DEPLOYED_IMAGE="quay.io/frrouting/frr:10.6.0"
readonly FRR_EXTERNAL_DEMO_IMAGE="${FRR_DEPLOYED_IMAGE}"
readonly FRR_CONFIG_LABEL_KEY="plexus.io/frr-configuration"
readonly FRR_CONFIG_LABEL_VALUE="base"
FRR_K8S_FRR_IMAGE="${FRR_K8S_FRR_IMAGE:-${FRR_DEPLOYED_IMAGE}}"
FRR_TMP_DIR=""

resolve_ovn_kubernetes_path() {
  if [ -n "$OVN_KUBERNETES_PATH" ] && [ -d "$OVN_KUBERNETES_PATH" ]; then
    return
  fi

  local candidates=(
    "${PLEXUS_DIR}/../ovn-kubernetes"
  )
  local gopath="${GOPATH:-}"
  if [ -z "$gopath" ] && command -v go >/dev/null 2>&1; then
    gopath=$(go env GOPATH 2>/dev/null || true)
  fi
  if [ -n "$gopath" ]; then
    IFS=: read -ra entries <<< "$gopath"
    for entry in "${entries[@]}"; do
      candidates+=("${entry}/src/github.com/ovn-kubernetes/ovn-kubernetes")
    done
  fi

  for path in "${candidates[@]}"; do
    if [ -d "$path/helm/ovn-kubernetes" ]; then
      OVN_KUBERNETES_PATH="$(cd "$path" && pwd)"
      return
    fi
  done

  echo "error: cannot locate ovn-kubernetes checkout (set OVN_KUBERNETES_PATH)" >&2
  exit 1
}

# compute_cidrs INDEX
# Pod and Service CIDRs must be unique per cluster (routed across clusters via EVPN).
# Join, transit, and masquerade are cluster-internal and can safely overlap.
# Each cluster gets its own Docker network subnet for L2 isolation.
compute_cidrs() {
  local idx=$1
  POD_CIDR="10.$((244 + idx)).0.0/16"
  POD_NETWORK="10.$((244 + idx)).0.0/16/24"
  SVC_CIDR="10.$((96 + idx)).0.0/16"
  JOIN_SUBNET="100.64.0.0/16"
  TRANSIT_SUBNET="100.88.0.0/16"
  MASQ_SUBNET="169.254.0.0/17"
  DOCKER_NETWORK_SUBNET="192.168.$((10 + idx)).0/24"
}

docker_network_cidr() {
  local name=$1
  $OCI_BIN network inspect "$name" --format '{{(index .IPAM.Config 0).Subnet}}'
}

create_docker_network() {
  local name=$1 subnet=$2
  if ! $OCI_BIN network inspect "$name" >/dev/null 2>&1; then
    echo "Creating Docker network ${name} (${subnet})..."
    $OCI_BIN network create "$name" --subnet "$subnet"
  else
    echo "Docker network ${name} already exists"
  fi
}

generate_kind_config() {
  local workers=$1 pod_cidr=$2 svc_cidr=$3
  cat <<EOF
kind: Cluster
apiVersion: kind.x-k8s.io/v1alpha4
networking:
  disableDefaultCNI: true
  kubeProxyMode: "none"
  podSubnet: "${pod_cidr}"
  serviceSubnet: "${svc_cidr}"
nodes:
  - role: control-plane
EOF
  for ((i = 0; i < workers; i++)); do
    echo "  - role: worker"
  done
}

# detect_api_url CLUSTER_NAME DOCKER_NETWORK -> https://<container-ip>:6443
detect_api_url() {
  local name=$1 network=${2:-kind}
  local ip
  ip=$($OCI_BIN inspect -f "{{(index .NetworkSettings.Networks \"${network}\").IPAddress}}" "${name}-control-plane" 2>/dev/null)
  if [ -z "$ip" ]; then
    echo "error: could not get IP for ${name}-control-plane on network '${network}'." \
         "Is the container running and connected to that network?" >&2
    return 1
  fi
  echo "https://${ip}:6443"
}

# get_node_ips CLUSTER_NAME DOCKER_NETWORK (one per line)
get_node_ips() {
  local name=$1 network=${2:-kind}
  for node in $(kind get nodes --name "$name"); do
    $OCI_BIN inspect -f "{{(index .NetworkSettings.Networks \"${network}\").IPAddress}}" "$node"
  done
}

# TODO: OVN-K should set rp_filter=2 on SVL interfaces it creates.
# See https://github.com/ovn-kubernetes/ovn-kubernetes/issues/6631
# Until that's fixed, we disable strict rp_filter on all nodes so that
# EVPN inter-VRF traffic (arriving on svl3.X with a source IP from a
# different subnet) is not dropped by reverse-path filtering.
configure_node_sysctl() {
  local name=$1
  echo "Configuring sysctl rp_filter=2 (loose) on cluster ${name} nodes..."
  for node in $(kind get nodes --name "$name"); do
    $OCI_BIN exec "$node" sysctl -w net.ipv4.conf.all.rp_filter=2
    $OCI_BIN exec "$node" sysctl -w net.ipv4.conf.default.rp_filter=2
  done
}

build_ovn_image() {
  local image_name="${OVN_IMAGE_NAME:-localhost/ovn-daemonset-fedora:dev}"
  if [ "${FORCE_BUILD:-false}" != true ] && $OCI_BIN image inspect "$image_name" >/dev/null 2>&1; then
    echo "OVN image ${image_name} already exists, skipping build (use --force-build to rebuild)"
    OVN_IMAGE="$image_name"
    return
  fi
  echo "Building OVN-Kubernetes image..."
  make -C "${OVN_KUBERNETES_PATH}/dist/images" \
    IMAGE="$image_name" \
    OCI_BIN="$OCI_BIN" \
    fedora-image
  OVN_IMAGE="$image_name"
}

load_ovn_image() {
  local name=$1
  echo "Loading OVN image into cluster ${name}..."
  kind load docker-image "$OVN_IMAGE" --name "$name"
}

# Adapted from ovn-kubernetes/contrib/kind-common.sh: enable_multi_net(),
# install_online_ovn_kubernetes_crds().
# fetch_retry downloads a URL to a file, retrying transient failures with a
# linear backoff. raw.githubusercontent.com serves an occasional 503, and the
# CRD fetches below run once per cluster, so without this a single bad response
# anywhere in a multi-cluster bring-up takes the whole run down.
#
# An empty file counts as a failure: a 200 with a truncated body is the case a
# plain `curl -f` would not catch.
fetch_retry() {
  local url=$1 dest=$2
  local attempts=${FETCH_RETRIES:-5}
  local attempt
  for ((attempt = 1; attempt <= attempts; attempt++)); do
    if curl -fsSL --connect-timeout 10 --max-time 120 -o "$dest" "$url" &&
       [ -s "$dest" ]; then
      return 0
    fi
    if [ "$attempt" -lt "$attempts" ]; then
      echo "    fetch failed (attempt ${attempt}/${attempts}), retrying in $((attempt * 3))s: ${url}" >&2
      sleep $((attempt * 3))
    fi
  done
  echo "ERROR: could not fetch ${url} after ${attempts} attempts" >&2
  return 1
}

# apply_remote_manifest fetches a manifest with retries and applies it from
# disk rather than piping the download straight into kubectl. Applying from a
# file keeps a failed download from reaching the cluster as a partial manifest,
# and keeps the download's exit status from being swallowed by the pipe.
apply_remote_manifest() {
  local kubeconfig=$1 url=$2
  local tmp rc=0
  tmp="$(mktemp)"
  if ! fetch_retry "$url" "$tmp"; then
    rm -f "$tmp"
    return 1
  fi
  KUBECONFIG="$kubeconfig" kubectl apply -f "$tmp" || rc=$?
  rm -f "$tmp"
  return $rc
}

install_ovnk_crds() {
  local kubeconfig=$1
  echo "Installing OVN-Kubernetes prerequisite CRDs..."

  local multus_version="v4.1.3"
  echo "  Multus CNI ${multus_version} (provides NetworkAttachmentDefinition CRD)..."
  local multus_manifest rc=0
  multus_manifest="$(mktemp)"
  if ! fetch_retry "https://raw.githubusercontent.com/k8snetworkplumbingwg/multus-cni/${multus_version}/deployments/multus-daemonset.yml" \
       "$multus_manifest"; then
    rm -f "$multus_manifest"
    return 1
  fi
  sed -i -e "s|multus-cni:snapshot|multus-cni:${multus_version}|g" "$multus_manifest"
  KUBECONFIG="$kubeconfig" kubectl apply -f "$multus_manifest" || rc=$?
  rm -f "$multus_manifest"
  [ "$rc" -eq 0 ] || return $rc

  echo "  Multi-network-policy CRD..."
  apply_remote_manifest "$kubeconfig" \
    "https://raw.githubusercontent.com/k8snetworkplumbingwg/multi-networkpolicy/refs/tags/v1.0.1/scheme.yml"

  echo "  IPAMClaim CRD..."
  apply_remote_manifest "$kubeconfig" \
    "https://raw.githubusercontent.com/k8snetworkplumbingwg/ipamclaims/v0.5.1-alpha/artifacts/k8s.cni.cncf.io_ipamclaims.yaml"

  echo "  AdminNetworkPolicy + BaselineAdminNetworkPolicy CRDs..."
  apply_remote_manifest "$kubeconfig" \
    "https://raw.githubusercontent.com/kubernetes-sigs/network-policy-api/v0.1.5/config/crd/experimental/policy.networking.k8s.io_adminnetworkpolicies.yaml"
  apply_remote_manifest "$kubeconfig" \
    "https://raw.githubusercontent.com/kubernetes-sigs/network-policy-api/v0.1.5/config/crd/experimental/policy.networking.k8s.io_baselineadminnetworkpolicies.yaml"
}

helm_install_ovnk() {
  local name=$1 kubeconfig=$2 network=${3:-kind}
  local api_url
  api_url=$(detect_api_url "$name" "$network")

  install_ovnk_crds "$kubeconfig"

  echo "Installing OVN-Kubernetes via Helm into ${name}..."
  local helm_chart="${OVN_KUBERNETES_PATH}/helm/ovn-kubernetes"
  local values_file="${helm_chart}/values-single-node-zone.yaml"

  local external_ipam_args=()
  if [ "${EXTERNAL_IPAM:-false}" = true ]; then
    # Every cluster sharing the flat pool must present a distinct identity.
    external_ipam_args=(
      --set global.externalIPAM.enabled=true
      --set global.externalIPAM.clusterName="${name}"
    )
    if [ -n "$IPAM_CERT_DIR" ]; then
      # The Secret must exist before cluster-manager starts: it refuses to
      # start a network whose certificate CN disagrees with clusterName,
      # and a missing certificate is the same failure.
      install_ipam_client_cert "$name" "$kubeconfig"
      external_ipam_args+=(
        --set global.externalIPAM.certSecretName="${IPAM_CLIENT_CERT_SECRET:-external-ipam-client-cert}"
      )
    fi
  fi

  KUBECONFIG="$kubeconfig" helm upgrade --install ovn-kubernetes "$helm_chart" \
    -f "$values_file" \
    --set k8sAPIServer="${api_url}" \
    --set podNetwork="${POD_NETWORK}" \
    --set serviceNetwork="${SVC_CIDR}" \
    --set mtu=1400 \
    --set global.image.repository="${OVN_IMAGE%:*}" \
    --set global.image.tag="${OVN_IMAGE##*:}" \
    --set global.gatewayMode=local \
    --set global.enableMultiNetwork=true \
    --set global.enableNetworkSegmentation=true \
    --set global.enableNetworkConnect=true \
    --set global.enableRouteAdvertisements=true \
    --set global.enableEVPN=true \
    --set global.enableAdminNetworkPolicy=true \
    --set global.enablePersistentIPs=true \
    --set global.enableDynamicUDNAllocation=true \
    --set global.advertisedUDNIsolationMode=loose \
    --set-string global.v4JoinSubnet="${JOIN_SUBNET}" \
    --set-string global.v4TransitSubnet="${TRANSIT_SUBNET}" \
    --set-string global.v4MasqueradeSubnet="${MASQ_SUBNET}" \
    ${external_ipam_args[@]+"${external_ipam_args[@]}"}

  # The image tag is stable across runs (kind load), so a re-run that loaded
  # new image content must force the control-plane pods to pick it up; the
  # cluster-manager in that deployment is the only component that talks to
  # the external IPAM plugin. wait_for_ovnk, called right after this, waits
  # for the restart to complete.
  KUBECONFIG="$kubeconfig" kubectl -n ovn-kubernetes rollout restart \
      deployment/ovnkube-control-plane 2>/dev/null || true
}

# Adapted from ovn-kubernetes/contrib/kind-common.sh: clone_frr().
# Clones metallb/frr-k8s, applies ovn-kubernetes patches, bumps the FRR image,
# and renames the container to plexus-frr.
# Sets FRR_TMP_DIR to the temp directory containing the clone.
clone_frr_k8s() {
  [ -n "$FRR_TMP_DIR" ] && [ -d "$FRR_TMP_DIR" ] && return

  FRR_TMP_DIR=$(mktemp -d)
  # Compose with any existing EXIT handler so we don't overwrite caller cleanup.
  local _prev_exit
  _prev_exit=$(trap -p EXIT | sed "s/trap -- \('.*'\) EXIT/\1/")
  if [ -n "$_prev_exit" ]; then
    # shellcheck disable=SC2064
    trap "${_prev_exit}; rm -rf \$FRR_TMP_DIR" EXIT
  else
    trap 'rm -rf $FRR_TMP_DIR' EXIT
  fi

  pushd "$FRR_TMP_DIR" >/dev/null
  git clone --quiet --no-tags --single-branch --branch main https://github.com/metallb/frr-k8s
  pushd frr-k8s >/dev/null
  git checkout --quiet --detach "$FRR_K8S_GIT_REF"
  popd >/dev/null

  # Download OVN-K patches (route-reflector-client support, etc.)
  curl -Ls https://github.com/jcaamano/frr-k8s/archive/refs/heads/ovnk-bgp-v0.0.21.tar.gz \
    | tar xzf - frr-k8s-ovnk-bgp-v0.0.21/patches --strip-components 1

  pushd frr-k8s >/dev/null
  # Normalize the image tag so the OVN-K patch context applies cleanly
  sed -i 's|quay.io/frrouting/frr:10.4.3|quay.io/frrouting/frr:9.1.0|g' hack/demo/demo.sh
  git apply ../patches/*

  # Bump the external demo container to FRR 10.6.0 (fixes EVPN + coredump issues)
  sed -i "s|${FRR_K8S_UPSTREAM_FRR_IMAGE}|${FRR_EXTERNAL_DEMO_IMAGE}|g" hack/demo/demo.sh

  # Rename the container from 'frr' to 'plexus-frr' so we don't collide
  # with an existing ovn-kubernetes kind cluster's FRR container.
  sed -i 's/--name frr\b/--name plexus-frr/g' hack/demo/demo.sh
  sed -i 's/docker rm -f frr$/docker rm -f plexus-frr/' hack/demo/demo.sh
  sed -i 's/" frr)/" plexus-frr)/' hack/demo/demo.sh

  popd >/dev/null
  popd >/dev/null
}

# Adapted from ovn-kubernetes/contrib/kind-common.sh: deploy_frr_external_container().
# Uses frr-k8s's demo.sh to create the external FRR container, then configures
# EVPN on the running instance.
deploy_external_frr() {
  local kubeconfig=$1; shift
  local node_ips=("$@")

  if $OCI_BIN ps --format '{{.Names}}' | grep -Eq '^plexus-frr$'; then
    echo "External FRR (plexus-frr) already running, reusing"
    if [ ${#node_ips[@]} -gt 0 ]; then
      add_frr_neighbors "${node_ips[@]}"
    fi
    return
  fi

  echo "Deploying external FRR route reflector via frr-k8s demo..."
  clone_frr_k8s

  pushd "${FRR_TMP_DIR}/frr-k8s/hack/demo" >/dev/null

  # demo.sh uses 'kubectl get nodes' to discover IPs; point it at our cluster
  KUBECONFIG="$kubeconfig" ./demo.sh
  popd >/dev/null

  # Wait for FRR daemons inside the container
  echo "Waiting for FRR daemons to start..."
  local attempts=0
  while ! $OCI_BIN exec plexus-frr vtysh -c "show daemons" >/dev/null 2>&1; do
    if (( ++attempts > 30 )); then
      echo "error: FRR daemons did not start after 30s"
      exit 1
    fi
    sleep 1
  done

  # Configure EVPN on the external FRR, same as ovn-kubernetes does when
  # ENABLE_EVPN=true: activate all neighbors in l2vpn evpn address-family
  # and set them as route-reflector-clients.
  echo "Configuring EVPN on external FRR..."
  local bgp_neighbors vtysh_cmds
  bgp_neighbors=$($OCI_BIN exec plexus-frr vtysh -c "show running-config" \
    | grep "^ neighbor.*remote-as" | awk '{print $2}')
  vtysh_cmds=(-c "configure terminal" -c "router bgp 64512" -c "address-family l2vpn evpn")
  for neighbor in $bgp_neighbors; do
    vtysh_cmds+=(-c "neighbor $neighbor activate")
    vtysh_cmds+=(-c "neighbor $neighbor route-reflector-client")
  done
  vtysh_cmds+=(-c "advertise-all-vni" -c "exit-address-family" -c "end" -c "write memory")
  $OCI_BIN exec plexus-frr vtysh "${vtysh_cmds[@]}"
  echo "FRR route reflector is running with EVPN"
}

# add_frr_neighbors IPS...
# Adds new BGP neighbors to the already-running plexus-frr container
# (used by multi-cluster to expand the neighbor set after initial creation).
add_frr_neighbors() {
  local ips=("$@")
  echo "Adding ${#ips[@]} BGP neighbor(s) to external FRR..."

  local vtysh_cmds=(-c "configure terminal" -c "router bgp 64512")
  for ip in "${ips[@]}"; do
    vtysh_cmds+=(-c "neighbor ${ip} remote-as 64512")
  done

  vtysh_cmds+=(-c "address-family l2vpn evpn")
  for ip in "${ips[@]}"; do
    vtysh_cmds+=(-c "neighbor ${ip} activate")
    vtysh_cmds+=(-c "neighbor ${ip} route-reflector-client")
  done
  vtysh_cmds+=(-c "exit-address-family")

  vtysh_cmds+=(-c "address-family ipv4 unicast")
  for ip in "${ips[@]}"; do
    vtysh_cmds+=(-c "neighbor ${ip} activate")
    vtysh_cmds+=(-c "neighbor ${ip} route-reflector-client")
  done
  vtysh_cmds+=(-c "exit-address-family")

  vtysh_cmds+=(-c "end" -c "write memory")

  $OCI_BIN exec plexus-frr vtysh "${vtysh_cmds[@]}"
  echo "BGP neighbors configured"
}

# Adapted from ovn-kubernetes/contrib/kind-common.sh: install_frr_k8s().
install_frr_k8s() {
  local kubeconfig=$1
  echo "Installing FRR-K8s in-cluster..."
  clone_frr_k8s

  KUBECONFIG="$kubeconfig" kubectl apply -f "${FRR_TMP_DIR}/frr-k8s/charts/frr-k8s/charts/crds/templates/"

  # Replace the upstream FRR image reference in the all-in-one manifest with
  # the version we actually deploy (10.6.0), matching ovn-kubernetes.
  sed -i "s|${FRR_K8S_ALL_IN_ONE_UPSTREAM_FRR_IMAGE}|${FRR_K8S_FRR_IMAGE}|g" \
    "${FRR_TMP_DIR}/frr-k8s/config/all-in-one/frr-k8s.yaml"
  # gcr.io/kubebuilder/kube-rbac-proxy is gone; use the k8s.io mirror.
  sed -i 's|gcr.io/kubebuilder/kube-rbac-proxy|registry.k8s.io/kubebuilder/kube-rbac-proxy|g' \
    "${FRR_TMP_DIR}/frr-k8s/config/all-in-one/frr-k8s.yaml"

  KUBECONFIG="$kubeconfig" kubectl apply -f "${FRR_TMP_DIR}/frr-k8s/config/all-in-one/frr-k8s.yaml"

  echo "Waiting for FRR-K8s to be ready..."
  if ! KUBECONFIG="$kubeconfig" kubectl rollout status \
      -n frr-k8s-system daemonset frr-k8s-daemon --timeout 5m; then
    echo "Warning: frr-k8s-daemon did not roll out within 5m; current pod state:"
    KUBECONFIG="$kubeconfig" kubectl get pods -n frr-k8s-system
  fi
}

# configure_frr_k8s_peering KUBECONFIG CLUSTER_NAME FRR_NETWORK
# Waits for the frr-k8s webhook, then applies a FRRConfiguration that tells
# frr-k8s nodes to accept all BGP routes from the external FRR route reflector.
#
# FRR_NETWORK is the Docker network on which FRR is connected to this cluster's
# nodes (e.g. "plexus-hub" or "plexus-spoke-1"). Each cluster's frr-k8s nodes
# must peer with FRR using FRR's IP on *their* Docker network; using FRR's hub
# IP for spoke clusters prevents BGP sessions from establishing.
configure_frr_k8s_peering() {
  local kubeconfig=$1 cluster_name=$2 frr_network=${3:-kind}

  echo "Waiting for FRR-K8s webhook to become ready..."
  # The webhook declares readiness before its endpoint is actually serving,
  # so curl from inside the control-plane node to verify.
  local r=0
  timeout 120s bash -x <<PROBE || r=$?
while true; do
  CLUSTER_IP=\$(KUBECONFIG="$kubeconfig" kubectl get svc -n frr-k8s-system frr-k8s-webhook-service -o jsonpath='{.spec.clusterIP}')
  $OCI_BIN exec "${cluster_name}-control-plane" curl -ksS --connect-timeout 10 "https://\${CLUSTER_IP}" && exit 0
  echo "Waiting for frr-k8s webhook..."
  sleep 1
done
PROBE
  if [ "$r" -ne 0 ]; then
    KUBECONFIG="$kubeconfig" kubectl describe pod -n frr-k8s-system -l app=frr-k8s-webhook-server
    KUBECONFIG="$kubeconfig" kubectl logs -n frr-k8s-system -l app=frr-k8s-webhook-server
  fi

  # Resolve FRR's IP on this cluster's Docker network so frr-k8s nodes peer
  # with the correct address (each cluster reaches FRR via its own subnet).
  # docker inspect exits 1 with a template error when the container has no
  # endpoint on that network; `|| true` keeps the kind-bridge fallback
  # reachable — without it, set -e aborts the script silently (the error
  # goes to the suppressed stderr) before the fallback can run.
  local frr_ip
  frr_ip=$($OCI_BIN inspect plexus-frr \
    --format "{{(index .NetworkSettings.Networks \"${frr_network}\").IPAddress}}" 2>/dev/null || true)
  if [ -z "$frr_ip" ]; then
    echo "Warning: could not get FRR IP on network '${frr_network}'; falling back to kind bridge"
    frr_ip=$($OCI_BIN inspect plexus-frr \
      --format "{{(index .NetworkSettings.Networks \"kind\").IPAddress}}" 2>/dev/null || true)
  fi

  echo "Applying FRR-K8s peering config (FRR neighbor: ${frr_ip})..."
  KUBECONFIG="$kubeconfig" kubectl apply -n frr-k8s-system -f - <<EOF
apiVersion: frrk8s.metallb.io/v1beta1
kind: FRRConfiguration
metadata:
  name: receive-all
  labels:
    ${FRR_CONFIG_LABEL_KEY}: ${FRR_CONFIG_LABEL_VALUE}
spec:
  bgp:
    routers:
    - asn: 64512
      neighbors:
      - address: ${frr_ip}
        asn: 64512
        toReceive:
          allowed:
            mode: all
EOF
}

build_plexus_image() {
  local image_name="${PLEXUS_IMAGE_NAME:-localhost/plexus-controller:dev}"
  if [ "${FORCE_BUILD:-false}" != true ] && $OCI_BIN image inspect "$image_name" >/dev/null 2>&1; then
    echo "Plexus image ${image_name} already exists, skipping build (use --force-build to rebuild)"
    PLEXUS_IMAGE="$image_name"
    return
  fi
  # The PoC branch carries a development-only replace to the local
  # OVN-Kubernetes worktree. That path is outside the Docker build context, so
  # any build on this branch must use the host-built binary + Dockerfile.dev.
  # CGO_ENABLED=0 is required: the dev image is distroless/static, and a
  # host-built cgo binary (dynamic glibc interpreter) fails there with
  # "exec /plexus-controller: no such file or directory".
  if [ "${EXTERNAL_IPAM:-false}" = true ] || \
      grep -q '^replace github.com/ovn-kubernetes/ovn-kubernetes/go-controller ' "$PLEXUS_DIR/go.mod"; then
    echo "Building Plexus controller binary against the local OVN-K worktree..."
    ( cd "$PLEXUS_DIR" && CGO_ENABLED=0 go build -o bin/plexus-controller ./cmd/controller/ )
    echo "Building Plexus controller dev image..."
    $OCI_BIN build -f "$PLEXUS_DIR/Dockerfile.dev" -t "$image_name" "$PLEXUS_DIR"
  else
    echo "Building Plexus controller image..."
    $OCI_BIN build -t "$image_name" "$PLEXUS_DIR"
  fi
  PLEXUS_IMAGE="$image_name"
}

build_ipam_image() {
  local image_name="${IPAM_IMAGE:-localhost/atlas-ipam:dev}"
  local path="${ATLAS_IPAM_PATH:-${PLEXUS_DIR}/../atlas-ipam-dev}"

  if [ "${FORCE_BUILD:-false}" != true ] && $OCI_BIN image inspect "$image_name" >/dev/null 2>&1; then
    echo "External IPAM image ${image_name} already exists, skipping build (use --force-build to rebuild)"
    IPAM_IMAGE="$image_name"
    return
  fi
  if [ ! -f "${path}/Dockerfile" ]; then
    echo "error: external IPAM repository not found at ${path} (set ATLAS_IPAM_PATH)" >&2
    exit 1
  fi
  echo "Building external IPAM image from ${path}..."
  $OCI_BIN build -t "$image_name" "$path"
  IPAM_IMAGE="$image_name"
}

# generate_ipam_certs builds a throwaway PKI for the external IPAM plugin:
# one CA, a server certificate for the plugin, and one client certificate per
# cluster whose Common Name is that cluster's name.
#
# The CN is not cosmetic. The plugin takes the caller's identity from it and
# rejects a {cluster} path value that disagrees, and cluster-manager refuses to
# start a network whose --cluster-name does not match its own certificate. So
# "one cert per cluster, CN = cluster name" is the whole provisioning rule.
#
# The server certificate is issued for the DNS name plexus-ipam rather than an
# IP: the container's address is not known until it starts, but the
# certificate has to exist before that. Kind nodes are themselves containers on
# the kind network, so Docker's embedded DNS resolves the name for them.
#
# One CA signs both sides here for brevity. A real deployment would more
# likely have a server CA and a client CA, which the two flags already allow.
#
# The CA is a long-lived TRUST ANCHOR and is deliberately NOT regenerated on
# every run. Clusters receive it once, at ovn-k deploy time, through the Helm
# chart's externalIPAM.caBundle; nothing re-reads it afterwards. So minting a
# new CA while clusters are running silently breaks every one of them --
# cluster-manager fails the handshake with "certificate signed by unknown
# authority" and crash-loops, and the only recovery is redeploying ovn-k
# everywhere. Redeploying just the IPAM server must never do that.
#
# This matches how a real deployment behaves: the CA comes from cert-manager,
# the OCP service CA, or a corporate PKI, is provisioned once when a cluster
# is onboarded, and outlives any individual server rollout. Leaf certificates
# are issued FROM it as needed.
#
# So this function is idempotent and additive: it reuses a usable CA, issues
# only the leaf certificates that are missing or no longer chain to it, and
# never removes a certificate belonging to a cluster it was not asked about.
# Set IPAM_CA_ROTATE=1 to deliberately rotate the CA, which reissues
# everything and requires redeploying ovn-k on every cluster.
IPAM_CERT_DIR=""
IPAM_CA_PEM=""

# issue_leaf_cert <dir> <name> <purpose: client|server> [dns]
# Issues <name>.crt/.key from the CA in <dir>, but only if the existing one
# is missing or does not chain to the current CA.
issue_leaf_cert() {
  local dir=$1 name=$2 purpose=$3 dns=${4:-}
  local ext

  if [ -s "${dir}/${name}.crt" ] && [ -s "${dir}/${name}.key" ] \
     && openssl verify -CAfile "${dir}/ca.crt" "${dir}/${name}.crt" >/dev/null 2>&1 \
     && openssl x509 -checkend 86400 -noout -in "${dir}/${name}.crt" >/dev/null 2>&1; then
    # A server certificate must also still cover the name clients dial.
    if [ "$purpose" != server ] \
       || openssl x509 -noout -ext subjectAltName -in "${dir}/${name}.crt" 2>/dev/null \
          | grep -q "DNS:${dns}\b"; then
      return 1  # reusable: nothing issued
    fi
  fi

  if [ "$purpose" = server ]; then
    ext="$(printf 'subjectAltName=DNS:%s,DNS:localhost,IP:127.0.0.1\nextendedKeyUsage=serverAuth\n' "$dns")"
  else
    ext="$(printf 'extendedKeyUsage=clientAuth\n')"
  fi

  openssl req -newkey rsa:2048 -nodes \
    -keyout "${dir}/${name}.key" -out "${dir}/${name}.csr" \
    -subj "/CN=${name}" >/dev/null 2>&1
  openssl x509 -req -in "${dir}/${name}.csr" \
    -CA "${dir}/ca.crt" -CAkey "${dir}/ca.key" -CAcreateserial \
    -out "${dir}/${name}.crt" -days 3650 \
    -extfile <(printf '%s' "$ext") >/dev/null 2>&1
  return 0  # issued
}

generate_ipam_certs() {
  local clusters=("$@")
  local dir="${IPAM_CERT_DIR_OVERRIDE:-${PLEXUS_IPAM_CERT_DIR}}"
  local dns="${IPAM_CONTAINER:-plexus-ipam}"

  mkdir -p "$dir"

  if [ "${IPAM_CA_ROTATE:-0}" = 1 ]; then
    echo "IPAM_CA_ROTATE=1: rotating the external IPAM CA."
    echo "  every cluster must have ovn-k redeployed to pick up the new bundle."
    rm -f "${dir}"/*.crt "${dir}"/*.key "${dir}"/*.csr "${dir}"/*.srl
  fi

  if [ -s "${dir}/ca.crt" ] && [ -s "${dir}/ca.key" ] \
     && openssl x509 -checkend 86400 -noout -in "${dir}/ca.crt" >/dev/null 2>&1; then
    echo "Reusing the external IPAM CA in ${dir} (clusters already trust it)."
  else
    echo "Creating the external IPAM CA in ${dir}..."
    openssl req -x509 -newkey rsa:2048 -nodes -days 3650 \
      -keyout "${dir}/ca.key" -out "${dir}/ca.crt" \
      -subj "/CN=plexus-ipam-ca" >/dev/null 2>&1
  fi

  # Server certificate. subjectAltName is what clients actually verify;
  # the CN is ignored for that purpose by any modern TLS stack.
  if issue_leaf_cert "$dir" server server "$dns"; then
    echo "  issued server certificate (DNS:${dns})"
  fi

  local cluster
  for cluster in "${clusters[@]}"; do
    if issue_leaf_cert "$dir" "$cluster" client; then
      echo "  issued client certificate for ${cluster} (CN=${cluster})"
    else
      echo "  reusing client certificate for ${cluster} (CN=${cluster})"
    fi
  done

  # The server runs as nonroot and reads these from a bind mount.
  chmod 0644 "${dir}"/*.crt "${dir}"/*.key
  IPAM_CERT_DIR="$dir"
  IPAM_CA_PEM="$(cat "${dir}/ca.crt")"
}

# install_ipam_client_cert creates the Secret cluster-manager mounts.
install_ipam_client_cert() {
  local cluster=$1 kubeconfig=$2
  local secret="${IPAM_CLIENT_CERT_SECRET:-external-ipam-client-cert}"

  KUBECONFIG="$kubeconfig" kubectl create namespace ovn-kubernetes \
    --dry-run=client -o yaml | KUBECONFIG="$kubeconfig" kubectl apply -f - >/dev/null
  KUBECONFIG="$kubeconfig" kubectl -n ovn-kubernetes create secret tls "$secret" \
    --cert="${IPAM_CERT_DIR}/${cluster}.crt" \
    --key="${IPAM_CERT_DIR}/${cluster}.key" \
    --dry-run=client -o yaml | KUBECONFIG="$kubeconfig" kubectl apply -f - >/dev/null
  echo "  installed client certificate secret ${secret} in ${cluster}"
}

# deploy_ipam_container starts the external IPAM server on the shared kind
# Docker network. OVN-K's cluster-manager runs with hostNetwork and cannot use
# cluster DNS, so the server is reached over the kind network (same pattern as
# plexus-frr). With certificates generated it runs with -auth=mtls and takes
# each caller's identity from the client certificate; without them it falls
# back to -auth=none for a plaintext PoC run.
IPAM_IP=""
deploy_ipam_container() {
  local container="${IPAM_CONTAINER:-plexus-ipam}"
  local image="${IPAM_IMAGE:-localhost/atlas-ipam:dev}"
  local data_dir="${IPAM_DATA_DIR:-${PLEXUS_IPAM_DATA_DIR}}"
  local port="${IPAM_PORT:-9500}"

  cleanup_ipam_container
  mkdir -p "$data_dir"
  # The server image runs as nonroot; keep the PoC bind mount writable.
  chmod 0777 "$data_dir" 2>/dev/null || true

  local mounts=(-v "${data_dir}:/data")
  local server_args=(-listen=:9500 -db=/data/ipam.db)
  if [ -n "$IPAM_CERT_DIR" ]; then
    mounts+=(-v "${IPAM_CERT_DIR}:/certs:ro")
    server_args+=(
      -auth=mtls
      -tls-cert=/certs/server.crt
      -tls-key=/certs/server.key
      -tls-client-ca=/certs/ca.crt
    )
    echo "Starting external IPAM container ${container} with mTLS..."
  else
    server_args+=(-auth=none)
    echo "Starting external IPAM container ${container} without TLS (auth disabled)..."
  fi

  $OCI_BIN run -d --name "$container" --network kind \
    -p "127.0.0.1:${port}:9500" \
    "${mounts[@]}" \
    "$image" "${server_args[@]}" >/dev/null

  local ip=""
  for _ in $(seq 1 30); do
    ip=$($OCI_BIN inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$container" 2>/dev/null || true)
    if [ -n "$ip" ]; then
      break
    fi
    sleep 1
  done
  if [ -z "$ip" ]; then
    echo "error: external IPAM container has no kind-network IP" >&2
    $OCI_BIN logs "$container" 2>&1 | tail -20 || true
    exit 1
  fi
  IPAM_IP="$ip"
  echo "External IPAM kind-network IP: ${IPAM_IP}"
}

# deploy_ipam_ha_stack starts the plugin as a highly available set instead of
# a single container: PostgreSQL, two server replicas electing a leader, and a
# load balancer in front.
#
# This mirrors how it is deployed on a real cluster, so the same topology is
# exercised locally:
#
#   kind (here)                      Kubernetes / OCP
#   -------------------------------  -----------------------------
#   plexus-ipam-db container         PostgreSQL StatefulSet or RDS
#   plexus-ipam-{a,b} containers     Deployment, replicas: 2
#   plexus-ipam (haproxy)            Service
#   haproxy /v1/status check         readinessProbe on /v1/status
#
# The load balancer takes the name plexus-ipam -- the name the single
# container uses -- on purpose. The server certificate, the URL handed to
# cluster-manager and the mTLS verification all keep working untouched, which
# is the same trick a Service plays: the stable name belongs to the service,
# not to any one replica.
#
# Routing is leader-aware rather than round-robin. A standby answers 503 to
# everything including /v1/status, so an HTTP health check against that path
# marks it down and traffic only ever reaches the leader -- the behaviour a
# readinessProbe gives on a cluster. The 503 then only covers the gap between
# a leadership change and the health check noticing.
deploy_ipam_ha_stack() {
  local lb="${IPAM_CONTAINER:-plexus-ipam}"
  local image="${IPAM_IMAGE:-localhost/atlas-ipam:dev}"
  local port="${IPAM_PORT:-9500}"
  local pg_image="${IPAM_PG_IMAGE:-docker.io/library/postgres:17-alpine}"
  local db="${lb}-db"
  local replicas=("${lb}-a" "${lb}-b")

  cleanup_ipam_container

  echo "Starting external IPAM database ${db}..."
  $OCI_BIN run -d --name "$db" --network kind \
    -e POSTGRES_USER=atlas -e POSTGRES_PASSWORD=atlas -e POSTGRES_DB=atlas \
    "$pg_image" >/dev/null

  # The replicas have no retry on their first connection, so wait for the
  # database to accept one rather than letting them exit.
  #
  # Probe over TCP, not the Unix socket. The postgres entrypoint runs a
  # temporary server while it executes initdb, and that server deliberately
  # sets listen_addresses='' -- it is reachable on the socket and nowhere
  # else, precisely so nothing connects before initialisation finishes. A
  # socket probe therefore reports ready during a window when the TCP port
  # the replicas dial is still refusing, and whichever replica starts inside
  # that window exits on "connection refused" and never comes back.
  local ready=""
  local i
  for i in $(seq 1 60); do
    if $OCI_BIN exec "$db" pg_isready -h 127.0.0.1 -p 5432 -U atlas -d atlas \
         >/dev/null 2>&1; then
      ready=1
      break
    fi
    sleep 1
  done
  if [ -z "$ready" ]; then
    echo "error: external IPAM database did not become ready" >&2
    $OCI_BIN logs "$db" 2>&1 | tail -20 || true
    exit 1
  fi
  echo "  database ready"

  local dsn="postgres://atlas:atlas@${db}:5432/atlas?sslmode=disable"
  local lease_ttl="${IPAM_LEASE_TTL:-6s}"

  local replica
  for replica in "${replicas[@]}"; do
    local mounts=()
    local server_args=(
      -listen=:9500
      "-health-listen=:${IPAM_HEALTH_PORT:-9501}"
      -store=postgres
      "-dsn=${dsn}"
      -leader-election
      "-identity=${replica}"
      "-lease-ttl=${lease_ttl}"
    )
    if [ -n "$IPAM_CERT_DIR" ]; then
      mounts+=(-v "${IPAM_CERT_DIR}:/certs:ro")
      server_args+=(
        -auth=mtls
        -tls-cert=/certs/server.crt
        -tls-key=/certs/server.key
        -tls-client-ca=/certs/ca.crt
      )
    else
      server_args+=(-auth=none)
    fi
    $OCI_BIN run -d --name "$replica" --network kind \
      "${mounts[@]}" "$image" "${server_args[@]}" >/dev/null
    echo "  started replica ${replica}"
  done

  deploy_ipam_lb "$lb" "$port" "${replicas[@]}"

  local ip=""
  for i in $(seq 1 30); do
    ip=$($OCI_BIN inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$lb" 2>/dev/null || true)
    [ -n "$ip" ] && break
    sleep 1
  done
  if [ -z "$ip" ]; then
    echo "error: external IPAM load balancer has no kind-network IP" >&2
    $OCI_BIN logs "$lb" 2>&1 | tail -20 || true
    exit 1
  fi
  IPAM_IP="$ip"
  echo "External IPAM (HA) kind-network IP: ${IPAM_IP}"

  # Nothing is reachable until a replica has won the lease and the health
  # check has seen it: until then the load balancer has no live backend.
  # wait_for_ipam already tests exactly that, since a standby's /v1/status is
  # a 503 and curl -f treats it as a failure.
  wait_for_ipam
}

# deploy_ipam_lb runs the haproxy that stands in for a Service.
deploy_ipam_lb() {
  local lb=$1 port=$2
  shift 2
  local replicas=("$@")
  local conf_dir="${IPAM_LB_CONF_DIR:-${PLEXUS_IPAM_LB_DIR}}"

  rm -rf "$conf_dir"
  mkdir -p "$conf_dir"

  # TCP mode, not HTTP: with mTLS the TLS session has to reach the replica
  # intact or the client certificate -- the caller's whole identity -- would
  # terminate here and be lost. A Kubernetes Service passes through the same
  # way.
  #
  # The health check goes to the plaintext health port rather than to the
  # API, for the same reason kubelet does: a check against the mTLS API
  # would need a client certificate of its own, and would fail the handshake
  # for the leader just as surely as for a standby. /readyz reports
  # leadership and needs no credentials.
  local check_port="${IPAM_HEALTH_PORT:-9501}"

  {
    echo "global"
    echo "  log stdout format raw local0"
    echo ""
    echo "defaults"
    echo "  mode tcp"
    echo "  log global"
    echo "  timeout connect 5s"
    echo "  timeout client 120s"
    echo "  timeout server 120s"
    echo ""
    echo "frontend ipam"
    echo "  bind *:9500"
    echo "  default_backend ipam_replicas"
    echo ""
    echo "backend ipam_replicas"
    # The leader-aware part: /readyz is 200 only on the replica holding the
    # lease, so only that one is ever a live backend. This is the job a
    # readinessProbe would do, except that a Deployment cannot gate
    # readiness on leadership without stalling its own rollouts -- so on
    # Kubernetes this falls to the client retrying the standby's 503
    # instead. See deploy/ha/deployment.yaml in the atlas repo.
    echo "  option httpchk GET /readyz"
    echo "  http-check expect status 200"
    local replica
    for replica in "${replicas[@]}"; do
      echo "  server ${replica} ${replica}:9500 check port ${check_port} inter 1s fall 2 rise 1"
    done
  } > "${conf_dir}/haproxy.cfg"

  echo "Starting external IPAM load balancer ${lb}..."
  $OCI_BIN run -d --name "$lb" --network kind \
    -p "127.0.0.1:${port}:9500" \
    -v "${conf_dir}:/conf:ro" \
    "${IPAM_LB_IMAGE:-docker.io/library/haproxy:2.9-alpine}" \
    -f /conf/haproxy.cfg >/dev/null
}

# ipam_curl runs curl against the plugin's published port, adding the client
# credentials when mTLS is on. The hub's certificate is used for probes: with
# mTLS every request needs some identity, and /v1/status accepts any valid one.
ipam_curl() {
  local scheme="http"
  local args=()
  if [ -n "$IPAM_CERT_DIR" ]; then
    scheme="https"
    args+=(
      --cacert "${IPAM_CERT_DIR}/ca.crt"
      --cert "${IPAM_CERT_DIR}/${IPAM_PROBE_CLUSTER:-plexus-hub}.crt"
      --key "${IPAM_CERT_DIR}/${IPAM_PROBE_CLUSTER:-plexus-hub}.key"
      # The published port is on 127.0.0.1 but the certificate names the
      # container, so point the SNI/verification at the name it carries.
      --resolve "${IPAM_CONTAINER:-plexus-ipam}:${IPAM_PORT:-9500}:127.0.0.1"
    )
  fi
  local host="127.0.0.1"
  [ -n "$IPAM_CERT_DIR" ] && host="${IPAM_CONTAINER:-plexus-ipam}"
  curl -fsS "${args[@]}" "${scheme}://${host}:${IPAM_PORT:-9500}$1"
}

wait_for_ipam() {
  echo "Waiting for external IPAM /v1/status..."
  for _ in $(seq 1 60); do
    if ipam_curl /v1/status >/dev/null 2>&1; then
      echo "External IPAM is ready"
      return 0
    fi
    sleep 1
  done
  echo "error: external IPAM did not become ready" >&2
  local container
  for container in $(ipam_containers); do
    echo "--- ${container} ---" >&2
    $OCI_BIN logs "$container" 2>&1 | tail -20 >&2 || true
  done
  exit 1
}

# cleanup_ipam_container removes every container the plugin may be running
# as, single or HA. It covers both so that switching a running environment
# between the two modes does not leave the other mode's containers behind,
# holding the name or the published port.
cleanup_ipam_container() {
  local base="${IPAM_CONTAINER:-plexus-ipam}"
  local container
  for container in "$base" "${base}-a" "${base}-b" "${base}-db"; do
    if $OCI_BIN ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$container"; then
      echo "Removing external IPAM container ${container}..."
      $OCI_BIN rm -f "$container" >/dev/null 2>&1 || true
    fi
  done
}

# ipam_containers prints the names of the running plugin containers, so
# callers that dump logs do not have to know which mode is in use.
ipam_containers() {
  local base="${IPAM_CONTAINER:-plexus-ipam}"
  local container
  for container in "$base" "${base}-a" "${base}-b" "${base}-db"; do
    if $OCI_BIN ps -a --format '{{.Names}}' 2>/dev/null | grep -qx "$container"; then
      echo "$container"
    fi
  done
}

deploy_plexus_controller() {
  local cluster_name=$1 kubeconfig=$2
  shift 2
  local vtep_cidrs=("$@")

  echo "Loading Plexus image into cluster ${cluster_name}..."
  kind load docker-image "$PLEXUS_IMAGE" --name "$cluster_name"

  local helm_args=(
    --set image.repository="${PLEXUS_IMAGE%:*}"
    --set image.tag="${PLEXUS_IMAGE##*:}"
    --set image.pullPolicy=Never
    --set-json "ovnKubernetes.frrConfigurationSelector.matchLabels={\"${FRR_CONFIG_LABEL_KEY}\":\"${FRR_CONFIG_LABEL_VALUE}\"}"
  )
  if [ ${#vtep_cidrs[@]} -gt 0 ]; then
    local vtep_json
    vtep_json=$(printf ',"%s"' "${vtep_cidrs[@]}")
    helm_args+=(--set-json "ovnKubernetes.vtepCIDRs=[${vtep_json:1}]")
  fi
  if [ -n "${EXTERNAL_IPAM_URL:-}" ]; then
    helm_args+=(
      --set "ovnKubernetes.externalIPAM.name=${EXTERNAL_IPAM_NAME:-atlas-ipam-dev}"
      --set "ovnKubernetes.externalIPAM.url=${EXTERNAL_IPAM_URL}"
      --set "ovnKubernetes.externalIPAM.timeoutSeconds=${EXTERNAL_IPAM_TIMEOUT:-5}"
    )
    if [ -n "$IPAM_CA_PEM" ]; then
      # Travels in the CUDN so every cluster verifies the same server;
      # client credentials deliberately do not, they are per-cluster.
      helm_args+=(--set-string "ovnKubernetes.externalIPAM.caBundle=${IPAM_CA_PEM}")
    fi
  fi

  echo "Installing Plexus via Helm into ${cluster_name}..."
  KUBECONFIG="$kubeconfig" helm upgrade --install plexus "${PLEXUS_DIR}/helm/plexus" "${helm_args[@]}"

  # The image tag is stable across runs (imagePullPolicy: Never + kind load),
  # so a re-run that loaded new image content must force the deployment to
  # pick it up; otherwise the previous pod keeps serving the old binary.
  KUBECONFIG="$kubeconfig" kubectl -n plexus-system rollout restart \
      deployment/plexus-controller 2>/dev/null || true

  echo "Waiting for Plexus controller..."
  if ! KUBECONFIG="$kubeconfig" kubectl rollout status \
      deployment -n plexus-system plexus-controller --timeout 2m; then
    echo "Warning: plexus-controller did not roll out within 2m; current pod state:"
    KUBECONFIG="$kubeconfig" kubectl get pods -n plexus-system
  fi
}

wait_for_ovnk() {
  local kubeconfig=$1
  echo "Waiting for OVN-Kubernetes pods..."
  local failed=false
  for resource in \
      "daemonset/ovs-node" \
      "deployment/ovnkube-control-plane" \
      "daemonset/ovnkube-node"; do
    if ! KUBECONFIG="$kubeconfig" kubectl rollout status \
        -n ovn-kubernetes "$resource" --timeout 5m; then
      echo "Warning: ${resource} did not roll out within 5m"
      failed=true
    fi
  done
  if [ "$failed" = true ]; then
    echo "Current OVN-Kubernetes pod state:"
    KUBECONFIG="$kubeconfig" kubectl get pods -n ovn-kubernetes
  fi
}

connect_frr_to_network() {
  local network=$1
  if ! $OCI_BIN network inspect "$network" >/dev/null 2>&1; then
    echo "error: Docker network ${network} does not exist" >&2
    return 1
  fi
  if $OCI_BIN inspect plexus-frr -f "{{(index .NetworkSettings.Networks \"${network}\").IPAddress}}" 2>/dev/null | grep -q .; then
    echo "FRR already connected to ${network}"
    return
  fi
  echo "Connecting FRR to Docker network ${network}..."
  $OCI_BIN network connect "$network" plexus-frr
}

cleanup_external_frr() {
  if $OCI_BIN ps -a --format '{{.Names}}' | grep -Eq '^plexus-frr$'; then
    echo "Removing external FRR container..."
    $OCI_BIN rm -f plexus-frr
  fi
}

delete_docker_network() {
  local name=$1
  if ! $OCI_BIN network inspect "$name" >/dev/null 2>&1; then
    return
  fi
  echo "Removing Docker network ${name}..."
  # A network with active endpoints cannot be removed; disconnect whatever
  # is still attached (leftover containers from a failed run) first.
  local ep
  for ep in $($OCI_BIN network inspect -f '{{range .Containers}}{{.Name}} {{end}}' "$name" 2>/dev/null); do
    $OCI_BIN network disconnect "$name" "$ep" 2>/dev/null || true
  done
  if ! $OCI_BIN network rm "$name" 2>/dev/null; then
    echo "Warning: could not remove Docker network ${name}; remove it manually: ${OCI_BIN} network rm ${name}" >&2
  fi
}

create_spoke_secret() {
  local hub_kubeconfig=$1 spoke_name=$2 spoke_index=$3 spoke_network=${4:-kind}

  local spoke_api_url
  spoke_api_url=$(detect_api_url "$spoke_name" "$spoke_network")

  echo "Creating spoke Secret for ${spoke_name} on hub..."

  local raw_kubeconfig
  raw_kubeconfig=$(kind get kubeconfig --name "$spoke_name")

  local patched_kubeconfig
  patched_kubeconfig=$(echo "$raw_kubeconfig" | \
    sed "s|server: https://127.0.0.1:[0-9]*|server: ${spoke_api_url}|" | \
    sed 's|    certificate-authority-data:.*|    insecure-skip-tls-verify: true|')

  KUBECONFIG="$hub_kubeconfig" kubectl create namespace plexus-system 2>/dev/null || true

  echo "$patched_kubeconfig" | \
    KUBECONFIG="$hub_kubeconfig" kubectl create secret generic "${spoke_name}" \
      --namespace=plexus-system \
      --from-file=kubeconfig=/dev/stdin \
      --dry-run=client -o yaml | \
    KUBECONFIG="$hub_kubeconfig" kubectl apply -f -

  KUBECONFIG="$hub_kubeconfig" kubectl label secret "${spoke_name}" \
    --namespace=plexus-system \
    --overwrite \
    plexus.io/cluster=true \
    topology.kubernetes.io/zone="spoke-${spoke_index}"
}
