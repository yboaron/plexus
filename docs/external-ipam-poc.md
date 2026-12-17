# External IPAM PoC (stretched L2 CUDN)

This PoC wires Plexus to an external IPAM service using the OKEP-6831
direction: a single L2 EVPN CUDN is stretched across a hub and one spoke,
and every pod address comes from one flat pool managed outside OVN-Kubernetes.

The IPAM server lives in a separate repository. The development copy used here
is expected at `../atlas-ipam-dev`; it implements the OKEP-6831 HTTP API and
ships a `deploy/kind` manifest for reference.

## Prerequisites

- Docker (or Podman) with the kind provider, `kind`, `kubectl`, `helm`, `go`
- Passwordless `sudo` for `iptables` (the existing multi-cluster kind setup
  uses it to add `DOCKER-USER` rules for cross-cluster routing)
- An OVN-Kubernetes checkout that contains the External IPAM support, at
  `../ovn-kubernetes-ext-ipam`
- The external IPAM server checkout at `../atlas-ipam-dev`

Override the paths when needed:

```bash
make kind-external-ipam \
  EXTERNAL_IPAM_OVN_KUBERNETES_PATH=/path/to/ovn-kubernetes-ext-ipam \
  ATLAS_IPAM_PATH=/path/to/atlas-ipam-dev
```

## Bring-up

```bash
make kind-external-ipam
```

The target:

1. Builds the OVN-K image from the external-IPAM worktree.
2. Builds the IPAM server image and the Plexus controller dev image.
3. Creates a hub + one spoke kind cluster with EVPN and FRR.
4. Runs the IPAM server as a container on the `kind` Docker network, reachable
   from the nodes (cluster-manager runs with `hostNetwork`).
5. Installs OVN-K with `global.externalIPAM.enabled=true` and a unique
   `clusterName` per cluster.
6. Installs Plexus with `ovnKubernetes.externalIPAM.url` pointing at the server.
7. Creates the AND `cockroach-vpc` with one Private L2 subnet
   (`db`, `10.50.0.0/16`) and no `clusterSelector`, so it is rendered on both
   clusters.
8. Verifies that both CUDNs have `ipam.mode=External` and that one test pod per
   cluster gets a distinct address.

At the end it prints the IPAM URL, the AND name, and the verification command.

## Verification only

```bash
contrib/verify-external-ipam.sh \
  --hub plexus-hub --spokes 1 \
  --and cockroach-vpc --subnet db --cidr 10.50.0.0/16 \
  --ipam-url http://127.0.0.1:9500
```

Use `--keep` to leave the test pods in place for debugging.

## Teardown

```bash
make kind-external-ipam-delete
```

This removes the kind clusters, the external FRR container, the IPAM container,
and the IPAM data directory.

## PoC limitations

- IPv4 only; the verification script parses IPv4 pod annotations.
- The IPAM server runs with `-auth=none` because the OVN-K client in this
  branch does not send the dev `X-Cluster-Identity` header. mTLS is the
  intended production path.
- One IPAM replica with a SQLite store; no HA or etcd quorum yet.
- The Plexus controller image is built on the host because the development
  `go.mod` replace points outside the Docker build context. This branch uses
  `Dockerfile.dev`; the upstream image can return to the standard multi-stage
  build once the OVN-K dependency is pinned to a released version.
