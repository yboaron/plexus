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

The environment is parameterized:

```bash
make kind-external-ipam CLUSTERS=3 WORKERS=0
```

- `CLUSTERS` (default `2`): total kind clusters — hub + (CLUSTERS-1) spokes.
  Set `CLUSTERS=3` for the CockroachDB one-node-per-cluster demo.
- `WORKERS` (default `1`): worker nodes per cluster. `WORKERS=0` gives
  single-node clusters — the 3-cluster environment then uses *less* RAM than
  the default 2-cluster one (~0.6-1.1 GB per kind node).

The target:

1. Builds the OVN-K image from the external-IPAM worktree.
2. Builds the IPAM server image and the Plexus controller dev image.
3. Creates the kind clusters with EVPN and FRR.
4. Runs the IPAM server as a container on the `kind` Docker network, reachable
   from the nodes (cluster-manager runs with `hostNetwork`).
5. Installs OVN-K with `global.externalIPAM.enabled=true` and a unique
   `clusterName` per cluster.
6. Installs Plexus with `ovnKubernetes.externalIPAM.url` pointing at the server.
7. Creates the AND `cockroach-vpc` with one Private L2 subnet
   (`db`, `10.50.0.0/16`) and no `clusterSelector`, so it is rendered on every
   cluster.
8. Verifies that every CUDN has `ipam.mode=External` and that one test pod per
   cluster gets a distinct address.

Teardown removes every cluster the script created regardless of the
`CLUSTERS` value used at creation time:

```bash
make kind-external-ipam-delete
```

At the end it prints the IPAM URL, the AND name, and the verification command.

## CockroachDB on the stretched subnet

After the environment is up (`make kind-external-ipam CLUSTERS=3 WORKERS=0`
gives one node per cluster):

```bash
make kind-cockroachdb
```

Deploys one CockroachDB node per cluster (3 nodes, RF=3) following the
standard multi-cluster pattern — a per-cluster StatefulSet + headless
Service, DNS-based peer discovery, and a static `--join` list — and
verifies the demo story end to end:

- peer discovery uses stable MCS-convention names
  (`<pod>.<svc>.<ns>.svc.clusterset.local`). The script registers them in
  each cluster's CoreDNS (a marked `clusterset.local` zone block mapping
  the names to the pods' external-IPAM addresses) — a manual stand-in for
  a multi-cluster service-discovery controller. Nodes advertise themselves
  by DNS name, so identity survives IP changes.
- `cockroach init` bootstraps the cluster; 3 live nodes, one per cluster;
- a row written through the hub is readable from both spokes
  (cross-cluster replication over the EVPN-stretched L2);
- killing one cluster's node keeps the database writable through the
  outage (Raft quorum 2/3); the pod is recreated, DNS is re-registered,
  the node rejoins, and data-integrity checks prove zero loss.

Also usable directly: `contrib/cockroachdb.sh [deploy|verify|fail-test|clean|all]`.

DNS registration backend: the script patches each cluster's CoreDNS
Corefile (kind / vanilla clusters; CoreDNS reloads it automatically). On
OCP the cluster DNS is operator-managed and hand-edits are reverted; the
sanctioned equivalents are the `coredns-custom` ConfigMap (a
`<name>.server` key holding the same block) or the
`dns.operator.openshift.io` DNS CR's `spec.servers` forwarding — the same
two mechanisms Submariner Lighthouse uses. The `register_dns` /
`unregister_dns` functions are the seam to swap for an OCP backend.

## PoC limitations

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
