# The External IPAM Demo

## 1. What this demonstrates

**Goal: run one distributed CockroachDB cluster across several Kubernetes
clusters, on a single stretched Layer-2 network, and show it survives losing
a node with no data loss and nothing visible to the client.**

Pulling that apart, there are four claims and the demo tests each one:

1. **One L2 network spans many clusters.** A single Plexus
   `AdministrativeNetworkDomain` (AND) renders a Cluster User Defined Network
   (CUDN) on every cluster, and BGP EVPN joins them into one broadcast
   domain. Pods on different clusters are L2-adjacent.
2. **One address pool, no collisions.** Every pod on that network gets its
   address from a single external IPAM service, not from per-cluster IPAM.
   This is the part that makes a stretched subnet safe: per-cluster IPAM
   would hand out the same address in two clusters, and on one L2 segment
   that is a silent collision.
3. **A real distributed application works on it.** CockroachDB forms one
   database cluster across all three Kubernetes clusters, replicates, and
   serves cross-cluster reads and writes.
4. **It is highly available.** Kill the node holding one replica: writes
   continue (Raft quorum 2/3), no rows are lost, and a client using one
   hostname never learns anything happened. The IPAM service itself is also
   HA, since it is on the critical path for every pod start.

The whole environment runs locally on kind, on a single machine.

## 2. Software components

| Component | Repo / branch | Role |
|---|---|---|
| **OVN-Kubernetes (fork)** | [yboaron/ovn-kubernetes @ `poc/external-ipam`](https://github.com/yboaron/ovn-kubernetes/tree/poc/external-ipam) | OVN-K with **CUDN external-IPAM support** |
| **atlas-ipam** | [yboaron/atlas-ipam-dev @ `feat/okep-6831-server`](https://github.com/yboaron/atlas-ipam-dev/tree/feat/okep-6831-server) | The **external IPAM server** |
| **Plexus** | [yboaron/plexus @ `poc/external-ipam`](https://github.com/yboaron/plexus/tree/poc/external-ipam) (this repo) | Plexus with **external-IPAM support** |
| **FRR** | upstream image | iBGP route reflector for EVPN, one container outside the clusters |
| **CoreDNS** | in-cluster, patched | Serves the cross-cluster `clusterset.local` names |
| **CockroachDB** | upstream image | The workload under test |

### OVN-Kubernetes with external IPAM

Implements the client side of
**[OKEP-6831 — External IPAM Plugin Support](https://github.com/ovn-kubernetes/ovn-kubernetes/pull/6832)**.
When a primary Layer2 CUDN sets `ipam.mode: External`, cluster-manager stops
allocating addresses itself and calls an HTTP plugin instead.

The branch also carries two features this demo relies on: **restart
reconcile**, which releases allocations orphaned while cluster-manager was
down, and **mTLS**, which lets the plugin identify the calling cluster by
certificate.

### atlas-ipam

The server side of OKEP-6831: an HTTP/JSON IPAM service that owns one
address pool per network and hands out addresses to every cluster sharing
that network.

Two features beyond the basic contract: **mTLS with certificate-derived
identity** ([§7](#7-how-a-cluster-proves-who-it-is-mtls)) and **high
availability** ([§8](#8-how-the-ipam-service-survives-losing-a-replica-ha)).

### Plexus with external IPAM

Plexus already turns one `AdministrativeNetworkDomain` into a consistent
network across many clusters. This branch adds external-IPAM support: when
the controller is configured with an external IPAM endpoint, the CUDN it
renders on each cluster carries `ipam.mode: External` pointing at that
service, instead of letting each cluster allocate its own addresses.

## 3. Topology

This is the standard Plexus multi-cluster kind environment; the external
IPAM work does not change it. It is described here because the demo's
claims only mean something if you know what the clusters and the network
between them actually are.

### Clusters

The environment creates **N kind clusters with M worker nodes each**, both
parameters:

```bash
make kind-external-ipam CLUSTERS=3 WORKERS=0
```

**This creates 3 clusters, each a single node.** `WORKERS=0` means no
worker nodes, so each cluster is just its control-plane node, which also
runs the workload.

- `CLUSTERS` — total clusters, hub + spokes (default 2; the CockroachDB demo
  uses 3, one database node per cluster).
- `WORKERS` — worker nodes per cluster (default 1). `WORKERS=0` keeps three
  clusters inside a 16 GB CI runner.

With `CLUSTERS=3`: `plexus-hub`, `plexus-spoke-1`, `plexus-spoke-2`.

### Underlay networking between clusters

Each cluster gets **its own Docker network**, so clusters are genuinely
separate L3 domains rather than neighbours on one bridge:

| Network | Subnet | Carries |
|---|---|---|
| `plexus-hub` | 192.168.11.0/24 | that cluster's node network + its BGP sessions |
| `plexus-spoke-1` | 192.168.12.0/24 | same, for spoke 1 |
| `plexus-spoke-2` | 192.168.13.0/24 | same, for spoke 2 |
| `kind` (shared) | 172.18.0.0/16 | the **EVPN overlay** between all clusters |

Every node has two interfaces: `eth0` on its own cluster network, and `eth1`
on the shared `kind` bridge, which OVN-K bridges as `breth1`. Nodes are
attached to `kind` *before* OVN-K is deployed, so OVN-K picks its
`ovn-encap-ip` from 172.18.0.0/16 — which makes the tunnel source address
match the interface the traffic actually leaves by.

`iptables` rules in `DOCKER-USER` permit cluster↔cluster traffic (for BGP)
and kind↔cluster traffic (for the overlay), which Docker would otherwise
drop between separate networks.

So: **control plane on the per-cluster networks, data plane on the shared
bridge.** Pod MTU is set to 1400 to leave room for encapsulation inside the
1500-byte underlay.

### BGP EVPN across clusters

```
                    plexus-frr  (iBGP route reflector, AS 64512)
                    one container, OUTSIDE every cluster
                    eth0 192.168.11.4 │ eth1 192.168.12.4 │ eth2 192.168.13.4
                          │                   │                   │
                    ┌─────┴──────┐    ┌───────┴──────┐    ┌───────┴──────┐
                    │ plexus-hub │    │   spoke-1    │    │   spoke-2    │
                    │  frr-k8s   │    │   frr-k8s    │    │   frr-k8s    │
                    │  ovnkube   │    │   ovnkube    │    │   ovnkube    │
                    └─────┬──────┘    └───────┬──────┘    └───────┬──────┘
                          └───────────────────┼───────────────────┘
                              VXLAN tunnels over the kind bridge
                                 (VTEP = node IP on 172.18.0.0/16)
```

**Inside each cluster:** `frr-k8s` runs the BGP speaker, and `ovnkube`
programs the EVPN data plane. frr-k8s is installed separately by the
environment scripts (upstream `metallb/frr-k8s` plus the OVN-K patches);
OVN-K drives it by generating `FRRConfiguration` objects from
`RouteAdvertisements`. Each node opens exactly one BGP session, to the route
reflector, over `eth0` on its own cluster network.

**Outside the clusters:** a single `plexus-frr` container acts as the **iBGP
route reflector** (AS 64512) with one interface on each cluster network. A
reflector is needed because iBGP does not re-advertise routes learned from
another iBGP peer — without one, every node would need a session with every
other node.

The EVPN control plane carries MAC/IP reachability between clusters; the pod
traffic itself is VXLAN-encapsulated between node VTEPs on the shared
bridge.

## 4. Plexus topology

```
 ┌──────────────────────────────────────────────────────────────┐
 │ plexus-hub            │ plexus-spoke-1      │ plexus-spoke-2  │
 │ ─────────────         │ ──────────────      │ ─────────────   │
 │ Plexus controller     │                     │                 │
 │ AND CRs live here     │                     │                 │
 │                       │                     │                 │
 │ HUB **and** SPOKE     │ SPOKE               │ SPOKE           │
 │ (renders onto itself) │                     │                 │
 └───────────┬───────────┴──────────┬──────────┴────────┬────────┘
             │  kubeconfig Secrets  │                   │
             └──────────────────────┴───────────────────┘
                                │
             ┌──────────────────▼───────────────────┐
             │ plexus-ipam (atlas)                  │
             │ container on the kind bridge,        │
             │ OUTSIDE every cluster                │
             └──────────────────────────────────────┘
```

- **One cluster is the hub.** The Plexus controller runs there and that is
  where AND CRs are created. It reaches the spokes using kubeconfig Secrets
  labelled `plexus.io/cluster=true` in `plexus-system`.
- **Every cluster is a spoke**, including the hub — the hub renders network
  resources onto itself as well, so it is both. There is nothing special
  about the hub from the data plane's point of view.
- **atlas runs outside the clusters**, as a container on the kind bridge,
  reachable from every cluster's nodes. That matches how the OKEP frames the
  plugin: an external service several clusters share, not a workload inside
  one of them. On OCP it becomes a Deployment + Service (see
  [§8](#8-how-the-ipam-service-survives-losing-a-replica-ha)).

## 5. The stretched L2 network

One AND on the hub produces the whole thing:

```yaml
apiVersion: plexus.io/v1beta1
kind: AdministrativeNetworkDomain
metadata:
  name: cockroach-vpc
spec:
  subnets:
    - name: db
      cidrs: ["10.50.0.0/16"]
      type: Private
```

No `clusterSelector`, so the subnet is stretched to **every** cluster.
`Private` means intra-domain routing is enabled but the subnet is not
exported outside via BGP.

Plexus renders onto each cluster a namespace `cockroach-vpc-db`, a VTEP, and
a primary Layer2 CUDN. **Because this Plexus controller is configured with
an external IPAM endpoint**, that CUDN points at the shared service instead
of leaving each cluster to allocate its own addresses — the AND above says
nothing about IPAM, it is a property of how the controller was deployed:

```yaml
spec:
  network:
    layer2:
      subnets: ["10.50.0.0/16"]      # still required: OVN-K programs gateways,
      ipam:                          # routes and port security from it
        mode: External               # ← cluster-manager does not allocate
        externalIPAM:
          name: atlas-ipam
          url: https://plexus-ipam:9500   # ← the shared plugin
          caBundle: <PEM>                 # ← verifies the *server*
```

Note what is *not* there: the client credential. This config is replicated
identically to every cluster sharing the network, so a credential here would
give every cluster the same identity. It comes from each cluster's own
`--external-ipam-cert-dir` instead.

The result is one L2 broadcast domain carrying 10.50.0.0/16, present on all
three clusters, joined by EVPN, with **a single address pool behind it**:

```
Pod scheduled → cluster-manager sees ipam.mode: External
  → POST /v1/networks/<network>/clusters/<cluster>/allocations
  → atlas returns an address unique across ALL clusters
  → cluster-manager annotates the pod → CNI programs the datapath
```

No CIDR partitioning per cluster, and no chance of two clusters picking the
same address.

## 6. The workload: CockroachDB

### What it is and why it fits

CockroachDB is a distributed SQL database that replicates each range across
nodes and commits writes by **Raft quorum**. With three nodes and replication
factor 3, any two surviving nodes can still commit — so it is a workload that
*proves* the network did its job: if cross-cluster L2 and DNS work, a node in
one cluster can lose power and the database keeps serving from the other two.

### How it runs

**One StatefulSet (`replicas: 1`) plus its headless Service on each cluster**,
all in the stretched namespace, so there is exactly one database node per
Kubernetes cluster, each with a PVC for durable identity across restarts.
One object per cluster rather than a single spanning object, because no
controller spans clusters — the standard multi-cluster CockroachDB shape.

The manifests are **byte-for-byte identical everywhere**: StatefulSet
`cockroachdb`, Service `cockroachdb`, pod `cockroachdb-0` on all three.
Nothing in them records which cluster they were applied to — each node
discovers its own address and its peers at startup instead.

### Multi-cluster discovery (the tweak)

Three nodes only become one database if each can find the other two, and
cluster DNS stops at the cluster boundary: `plexus-hub`'s CoreDNS knows
nothing about pods in `plexus-spoke-1`.

#### The records we patch

The same block is appended to **every** cluster's CoreDNS `Corefile`:

```
clusterset.local:53 {
    hosts {
        10.50.0.3 cockroachdb.cockroach-vpc-db.svc.clusterset.local
        10.50.0.4 cockroachdb.cockroach-vpc-db.svc.clusterset.local
        10.50.0.5 cockroachdb.cockroach-vpc-db.svc.clusterset.local
    }
}
```

One name, one A record per node — the name `<svc>.<ns>.svc.clusterset.local`
that Multi-Cluster Services (KEP-1645) defines for a headless service. The
addresses are the stretched-subnet ones from the external IPAM pool, the only
ones reachable from all three clusters. Each pod *also* has a default-network
address, private to its own cluster; a node advertising that one would appear
to join and then be unreachable.

#### How CockroachDB uses them

A node needs two values: `--join`, peers to contact, and `--advertise-addr`,
how peers should reach it. A startup wrapper derives both, so nothing
cluster-specific is baked into the manifests:

```bash
# peers: one lookup of the clusterset name returns all three nodes
peers=$(getent ahostsv4 cockroachdb.cockroach-vpc-db.svc.clusterset.local | ...)

# own address: from the k8s.ovn.org/pod-networks annotation, handed to the
# container by the downward API and selected by <namespace>/<cudn>, so the
# default-network address cannot be picked by mistake
my_ip=$(printf '%s' "$POD_NETWORKS" | sed "s|.*\"$UDN_KEY\":||" | ...)

cockroach start --advertise-addr="$my_ip" --join="$peers"
```

Clients use the same name: the workload pod connects to it and the driver
skips an address that does not answer.

Because a pod's address does not exist until the pod does, the records
cannot be written in advance. `deploy()` waits for **Running**, patches DNS,
then waits for Ready — and the wrapper blocks until the answer contains its
own address, which also makes a restart onto a new address safe.

> Patching CoreDNS by hand is a stand-in for a service-discovery controller
> and is the one piece that is not production shape; `register_dns` /
> `unregister_dns` are the seam. See
> [open questions](external-ipam-poc-open-questions.md) §13.

## 7. How a cluster proves who it is (mTLS)

```
cluster-manager                              atlas
  presents tls.crt from                        verifies it chains to the
  --external-ipam-cert-dir   ───handshake───▶  client CA, reads CN
  (CN = plexus-hub)                            identity = "plexus-hub"
                                                     │
  POST /v1/networks/<net>/clusters/plexus-hub/...    │
                              └── must match ────────┘  else 403
```

The identity is the certificate's Common Name, so it cannot be typed by the
caller. Two consequences shape the deployment:

- **The CN must equal `--cluster-name`.** cluster-manager checks this at
  startup and refuses to start the network otherwise — a mismatch would
  otherwise 403 every allocation and look like pods stuck `Pending`.
- **Credentials are per-cluster and never in the CUDN.** Only the `caBundle`
  (which verifies the *server*) travels in the API object; each cluster's
  client certificate comes from its own mounted Secret.

Both sides re-read their certificate when the file changes, so an issuer such
as cert-manager can rotate without restarting either.

The CA is a trust anchor, not a per-deployment artifact: clusters receive it
once, at ovn-k deploy time, through the chart's `externalIPAM.caBundle`.
Minting a new one while clusters are running breaks every one of them at
once, so the kind scripts reuse an existing CA and issue only the missing
leaf certificates; rotation is opt-in via `IPAM_CA_ROTATE=1`.

## 8. How the IPAM service survives losing a replica (HA)

The plugin is on the critical path for every pod start, so the demo can also
run it as two replicas behind a load balancer sharing a PostgreSQL store
(`make kind-external-ipam-ha`). It is **not stateless** — its allocator
holds the free-address set in memory — so leader election is a correctness
requirement rather than a speed-up, and a standby answers **503 with
`Retry-After`**, which the OKEP contract already requires clients to retry.

On a real cluster the same shape is a `Deployment` behind a `Service`, with
the database as a StatefulSet or a managed instance. For Plexus either way
changes nothing: the load balancer takes the name the single container used,
so the URL and `caBundle` in the CUDN, the server certificate and the mTLS
tests are all unchanged, and a failover looks to cluster-manager like one
slow request. The lease, the health endpoints and how to probe them on
Kubernetes belong to the plugin — see the
[atlas README](https://github.com/yboaron/atlas-ipam-dev/blob/feat/okep-6831-server/README.md#high-availability).

## 9. How to run

Every command below both sets something up and checks it, so running them in
order is also the test suite. The claim numbers refer to §1.

To drive the same thing by hand instead — one step at a time, watching the
DB Console and the IPAM server as you go — follow
[demo-walkthrough.md](demo-walkthrough.md).

```bash
make kind-external-ipam CLUSTERS=3 WORKERS=0   # ~25 min
```

Builds the images and brings up everything: three kind clusters on their own
Docker networks, the FRR route reflector, the IPAM service, OVN-K with CUDN
external-IPAM support on every cluster, the Plexus controller on the hub,
and the `cockroach-vpc` AND. Ends by checking the AND is Ready, every cluster's CUDN is
`ipam.mode: External`, and each cluster's pod holds a distinct address from
the shared pool. **Claims 1 and 2.**

```bash
make kind-cockroachdb                          # ~5 min
```

Deploys the StatefulSets and headless Services, patches CoreDNS with the
`clusterset.local` records, and bootstraps the database. Then **verify** —
three live nodes, and a row written on the hub readable from both spokes —
and **fail-test**: kill a node and writes keep succeeding on quorum, the dead
address leaves DNS, the node rejoins, no rows are lost, and the workload pod
never stops writing. **Claims 3 and 4.**

```bash
make kind-restart-reconcile                    # ~3 min
```

Orphans an allocation by deleting a pod while cluster-manager is down, then
restarts it and checks the orphan is released while an untouched pod keeps
its address — addresses are not leaked, and the reconcile is selective
rather than a wipe.

```bash
make kind-ipam-mtls                            # ~1 min
```

Checks the plugin takes identity from the certificate and not from the
request: absent, untrusted, and wrong-cluster credentials are all refused.

```bash
contrib/ipam-ha-standalone.sh                  # ~2 min
```

The IPAM HA stack needs no clusters at all. Brings up PostgreSQL, two
replicas and the load balancer, kills the leader, and checks the standby
takes over without losing an allocation or handing the same address out
twice. Safe to run next to a live environment, and tears itself down.

To run the **whole demo on the HA stack** instead of the single container:

```bash
make kind-external-ipam-ha CLUSTERS=3 WORKERS=0  # same bring-up, HA plugin
make kind-ipam-ha                                # ~1 min, failover test
```

Other useful commands:

```bash
contrib/cockroachdb.sh ui          # port-forward the DB console, print a walkthrough
make kind-cleanup                  # remove everything, so the next run starts from scratch
```

`make kind-cleanup` is the one to run before rebuilding: it deletes the
clusters, the FRR and IPAM containers and all generated state including the
IPAM CA. Container images are kept, since rebuilding ovn-k is most of the
25 minutes. `make kind-external-ipam-delete` is the narrower version — it
tears down the environment but keeps the CA, which is what you want when
the clusters are coming back.

The environment uses mTLS by default; `--no-ipam-mtls` on
`contrib/plexus-kind-multi.sh` falls back to a plaintext plugin with
authentication disabled.

Or use CI: Actions → **Demo Verification** → Run workflow. Same thing on a
fresh GitHub runner, which doubles as a reproducibility proof.

## 10. Design decisions (why, not just what)

| Decision | Why |
|---|---|
| External IPAM for the stretched subnet | Built-in per-cluster IPAM would hand out the same address in two clusters → silent L2 collisions |
| URL and `caBundle` in the CUDN, client certificate per cluster | Both travel with the network and are not secret; the credential has to differ per cluster, so it comes from a Secret instead |
| Cluster identity from the certificate CN | A header can be typed by anyone who can reach the plugin; a CN is verified against the client CA during the handshake |
| One clusterset name for peer discovery | The MCS name for a headless service. One lookup returns every peer, so no manifest is cluster-specific and a real implementation can replace the stand-in without touching the application |
| Each node advertises its stretched-subnet address | The pod's other address is per-cluster; a node advertising that one would appear to join and then be unreachable |

## 11. Open items

See [external-ipam-poc-open-questions.md](external-ipam-poc-open-questions.md)
for the full list — notably service-based discovery (blocked on upstream
PR #6794), certificate issuance (who signs the client certificates, and the
shared-CA impersonation trap), and the OCP deployment model.

One you will see on every run: each CockroachDB pod restarts once at
startup. The wrapper reads the pod's address from the
`k8s.ovn.org/pod-networks` annotation through the downward API **as an env
var**, which kubelet resolves once at container creation from its cached pod
object. When that cache predates OVN-K writing the annotation the value is
empty, the wrapper exits, and the restart re-resolves it correctly. Harmless
here, but it looks like a crash loop and would trip alerting on a real
cluster. The fix is a downwardAPI **volume**, which kubelet refreshes in
place, so the wrapper can poll a file instead of exiting.

## 12. Repository layout

```
plexus (this repo)                sibling repos (cloned next to plexus)
├── contrib/cockroachdb.sh       ├── ovn-kubernetes-ext-ipam (the fork)
├── contrib/plexus-kind-*.sh     └── atlas-ipam-dev (the IPAM server)
├── contrib/verify-*.sh           (both public on github.com/yboaron)
├── api/
├── internal/backend/ovnkubernetes/
├── helm/plexus/
├── output/                       generated, gitignored: kubeconfigs,
│                                 ipam-certs, ipam-data, ipam-lb
└── .github/workflows/demo-verification.yml
```

Everything the demo generates goes under `output/` — the three kubeconfigs in
`output/kubeconfigs/`, the IPAM CA and certificates in `output/ipam-certs/`.
Nothing is written to `$HOME` or `/tmp`, so `make kind-cleanup` and
`rm -rf output/` leave the machine as it was.
