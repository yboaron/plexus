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

**One StatefulSet (`replicas: 1`) plus one headless Service per cluster**,
all in the stretched namespace, so there is exactly one database node per
Kubernetes cluster, each with a PVC for durable identity across restarts.

Per-cluster StatefulSets rather than one spanning object, because there is no
cross-cluster controller — the standard multi-cluster CockroachDB shape.

### Multi-cluster discovery (the tweak)

Each node must reach its peers in the *other* clusters. Three nodes only
become one database if each can find and talk to the other two.

#### What each node needs

CockroachDB asks for exactly two things at startup:

| flag | meaning |
|---|---|
| `--join` | where to look for the cluster. A list of peers; the node contacts them to find the rest. It does not have to be complete or all-alive — one reachable member is enough. |
| `--advertise-addr` | how peers should reach *me*. The node gossips this value out, and peers then dial exactly it. |

The second one is the one that matters here. A node that advertises an
address its peers cannot route to will appear to join and then be
unreachable. So the value must be meaningful **from the other clusters**, not
just inside its own.

And it must be stable. A pod that restarts may come back on a different
address, and the peers' view of it must not break — so both values are DNS
names, never literal IPs.

#### How we deliver it

**The peer list** is rendered into the StatefulSet when the manifest is
generated (`join_list()` in `contrib/cockroachdb.sh`), passed to the pod as a
`JOIN_LIST` environment variable and handed to `--join`. Every cluster gets
the same list of all three names. Each pod builds its *own* name from the
downward API (`POD_NAME`, `NAMESPACE`) and gives it to `--advertise-addr`.
Because these are names, the manifest is written once and never rewritten —
a pod restarting on a new address changes nothing in it.

**Making those names resolve** is the actual work, and the reason this
section exists. Cluster DNS stops at the cluster boundary: `plexus-hub`'s
CoreDNS knows nothing about pods in `plexus-spoke-1`. So we **give every
cluster the same extra `clusterset.local` zone**, listing every node.

Which address goes in? Each pod has two:

| cluster | pod | default-network IP | stretched-subnet IP |
|---|---|---|---|
| `plexus-hub` | `cockroachdb-plexus-hub-0` | 10.245.0.10 | **10.50.0.3** |
| `plexus-spoke-1` | `cockroachdb-plexus-spoke-1-0` | 10.246.0.8 | **10.50.0.4** |
| `plexus-spoke-2` | `cockroachdb-plexus-spoke-2-0` | 10.247.0.9 | **10.50.0.5** |

The default-network IP is private to its own cluster and is not routable from
the others. The `10.50.0.0/16` address — handed out by the external IPAM from
one pool shared by all three clusters, and carried between them by EVPN — is
the only one that satisfies "reachable from the other clusters". That is what
goes into DNS. (The headless Services contribute no address at all; they are
`clusterIP: None`.)

The identical block is appended to each cluster's CoreDNS `Corefile`:

```
clusterset.local:53 {
    hosts {
        10.50.0.3 cockroachdb-plexus-hub-0.cockroachdb-plexus-hub.cockroach-vpc-db.svc.clusterset.local
        10.50.0.3 cockroachdb.cockroach-vpc-db.svc.clusterset.local
        10.50.0.4 cockroachdb-plexus-spoke-1-0.cockroachdb-plexus-spoke-1.cockroach-vpc-db.svc.clusterset.local
        10.50.0.4 cockroachdb.cockroach-vpc-db.svc.clusterset.local
        10.50.0.5 cockroachdb-plexus-spoke-2-0.cockroachdb-plexus-spoke-2.cockroach-vpc-db.svc.clusterset.local
        10.50.0.5 cockroachdb.cockroach-vpc-db.svc.clusterset.local
    }
}
```

Each address is registered under two names:

- **its own name**, used by the peers — this is what `--join` and
  `--advertise-addr` refer to;
- **one shared name**, `cockroachdb.cockroach-vpc-db.svc.clusterset.local`,
  which therefore carries all three addresses. Clients get a single name to
  connect to and the driver iterates the A records, so it can skip an
  address that does not answer. The fail test goes further and re-registers
  the zone with the killed node left out, which is what a real discovery
  controller would do continuously from endpoint health.

One ordering problem is left: the records can only be written *after* the
pods have addresses, so at first boot a pod starts before its own name
resolves. A startup wrapper handles it — each pod waits until its own name
resolves to an address it actually owns before launching CockroachDB. The
same check covers a restart onto a new address.

> **Name shape.** The shared name follows the Multi-Cluster Services
> convention, `<svc>.<ns>.svc.clusterset.local`. The per-node name does not:
> MCS addresses an individual headless pod as
> `<pod>.<clusterid>.<svc>.<ns>.svc.clusterset.local`, whereas here the
> cluster is folded into the Service name instead.

> **This is a stand-in** for a multi-cluster service-discovery controller, and
> the one piece that is *not* production shape: on OCP the cluster DNS is
> operator-managed and manual edits are reverted. The
> `register_dns`/`unregister_dns` functions in `contrib/cockroachdb.sh` are
> the seam to replace — external DNS, a dedicated CoreDNS, or a future Plexus
> DNS controller. Everything else is distribution-agnostic. Upstream
> service-based discovery is blocked on PR #6794.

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

## 8. How the IPAM service survives losing a replica (HA)

The plugin is on the critical path for every pod start, so it cannot be a
single point of failure. It is also **not stateless**: its allocator keeps
the free-address set in memory, rebuilt by replaying the store at startup,
and allocates under a process-local lock. Two replicas serving at once would
each hand out the "next free" address from their own copy. So running more
than one is a **correctness** problem before it is an availability one, and
leader election is what makes it safe rather than what makes it faster.

```
          ┌───────────────┐  health check on /readyz (200 = holds the lease)
client →  │ load balancer │──────────────┬──────────────────┐
          └───────────────┘              ▼                  ▼
            (plexus-ipam)        plexus-ipam-a        plexus-ipam-b
                                 LEADER: serves       STANDBY: 503 + Retry-After
                                        │                   │
                                        └─────────┬─────────┘
                                                  ▼
                                          plexus-ipam-db
                                   allocations + the leader lease
```

A standby answers **503 with `Retry-After`** to every API route. The OKEP
contract already requires clients to retry that, so a failover looks to
cluster-manager like one slow request rather than an error.

The lease lives in the database, not in a Kubernetes `Lease`: the database is
already a hard dependency, so this adds none, and it keeps the plugin
deployable outside Kubernetes — which the OKEP treats it as.

This is the same shape the plugin takes on a real cluster:

| kind (here) | Kubernetes / OCP |
|---|---|
| `plexus-ipam-db` container | PostgreSQL StatefulSet (or a managed instance) |
| `plexus-ipam-{a,b}` containers | `Deployment`, `replicas: 2` |
| `plexus-ipam` (haproxy) | `Service` |
| haproxy check on `/readyz` | leader routing falls to the client's 503 retry |

Two things that only showed up by deploying it, and are worth knowing before
the OCP move:

- **Probes cannot use the API port.** Under mTLS, kubelet has no client
  certificate, so an `httpGet` probe fails the handshake for the leader
  exactly as for a standby — every replica NotReady, Service with no
  endpoints. Hence a separate plaintext health port serving `/livez` and
  `/readyz`.
- **Readiness must not be gated on leadership under a Deployment.** Only one
  replica would ever be Ready, so `availableReplicas` sticks at 1 of 2 and
  `kubectl rollout status` never completes — and a rolling update deadlocks,
  because the old leader cannot be terminated until the new pod is Ready
  while the new pod cannot lead until the old one releases. So on Kubernetes
  both replicas are endpoints and the retriable 503 does the routing; the
  kind load balancer can be leader-aware because an external LB has no such
  constraint.

The load balancer deliberately takes the name the single container uses, so
the server certificate, the URL handed to cluster-manager and the mTLS tests
are all unchanged — the same trick a `Service` plays, where the stable name
belongs to the service rather than to any one replica. haproxy runs in TCP
mode so the TLS session reaches the replica intact; terminating it at the
load balancer would discard the client certificate, which is the caller's
entire identity.

## 9. What we test, and what should happen

**Environment gate** (`verify-external-ipam.sh`) — *did the network come up?*
- AND Ready → the whole rendering chain worked on every cluster
- CUDN `ipam.mode=External` on all three clusters
- One pod per cluster gets a **distinct** address from the shared pool

**Demo gate** (`cockroachdb.sh verify`) — *is it really one database?*
- DNS matrix: every pod resolves every peer's name → cross-cluster DNS works
- 3 live nodes in `node status` → one database cluster across three clusters
- Write via hub, read via both spokes → cross-cluster replication
- Workload rows climbing → continuous writes are running

**Fail test** (`cockroachdb.sh fail-test`) — *the headline claim.*
- Kill a node → a write **during the outage succeeds** → Raft quorum holds (2/3)
- Dead node's IP drops from the virtual name → DNS follows fleet health
- Node rejoins → 3 live nodes again → identity survives (PVC + DNS)
- `pre-kill` and `during-outage` rows both present → **zero data loss**
- Workload rows N → N+10+ → writes never stopped; the client never knew

**mTLS** (`verify-ipam-mtls.sh`) — *identity is proven, not claimed.*
- A valid client certificate is accepted → 200
- No client certificate → **refused at the handshake**
- A certificate with a real cluster's CN from an **untrusted CA** → refused
- A genuine certificate used against **another cluster's path** → 403
  (the handshake succeeds here; only the server-side identity check stops it)

**Restart reconcile** (`verify-restart-reconcile.sh`) — *no leaked addresses.*
- Delete a pod while cluster-manager is scaled to zero → the allocation is
  orphaned (no event will ever release it)
- Restart cluster-manager → **the orphan is released**
- An untouched pod keeps the same address → the reconcile is **selective,
  not a wipe**

**IPAM HA** (`verify-ipam-ha.sh`) — *one writer, and a takeover that keeps
its state.*
- Exactly one replica answers 200; the other answers **503 with
  `Retry-After`** → single writer, and a refusal clients know to retry
- SIGKILL the leader (a crash cannot release a lease, so this is the slow
  expiry path) → the standby takes over within the lease TTL
- The dead leader's allocation is still there → **no data loss**
- A fresh allocation gets a **different** address → the new leader rebuilt
  its allocator from the store rather than starting empty. This is the check
  that matters: a takeover that "works" on an empty allocator would hand the
  same address to two workloads, and nothing earlier would notice
- The service address answers 200 with the original leader gone

## 10. How to run

```bash
make kind-external-ipam CLUSTERS=3 WORKERS=0   # ~25 min
```
Builds the images and brings up everything: three kind clusters on their own
Docker networks, the FRR route reflector, the IPAM service, OVN-K with EVPN
on every cluster, the Plexus controller on the hub, and the `cockroach-vpc`
AND. Ends by running the environment gate.

```bash
make kind-cockroachdb                          # ~5 min
```
Deploys the StatefulSets and headless Services, patches CoreDNS with the
`clusterset.local` records, bootstraps the database, then runs **verify** and
**fail-test** — so this one command covers claims 3 and 4 from §1.

```bash
make kind-restart-reconcile                    # ~3 min
```
Orphans an allocation by deleting a pod while cluster-manager is down, then
restarts it and asserts the orphan is released while a bystander's address is
untouched.

```bash
make kind-ipam-mtls                            # ~1 min
```
Proves the plugin authenticates callers by certificate: forged, absent and
cross-cluster credentials all fail.

```bash
contrib/ipam-ha-standalone.sh                  # ~2 min
```
The IPAM HA stack needs no clusters at all. Builds the image, brings up
PostgreSQL + two replicas + the load balancer, runs the failover test, and
tears it down. The quickest way to see the HA behaviour.

To run the **whole demo on the HA stack** instead of the single container:

```bash
make kind-external-ipam-ha CLUSTERS=3 WORKERS=0  # same bring-up, HA plugin
make kind-ipam-ha                                # ~1 min, failover test
```

Other useful commands:

```bash
contrib/cockroachdb.sh ui          # port-forward the DB console, print a walkthrough
make kind-external-ipam-delete     # tear down all clusters and containers
```

The environment uses mTLS by default; `--no-ipam-mtls` on
`contrib/plexus-kind-multi.sh` falls back to a plaintext plugin with
authentication disabled.

Or use CI: Actions → **Demo Verification** → Run workflow. Same thing on a
fresh GitHub runner, which doubles as a reproducibility proof.

## 11. Design decisions (why, not just what)

| Decision | Why |
|---|---|
| External IPAM for the stretched subnet | Built-in per-cluster IPAM would hand out the same address in two clusters → silent L2 collisions |
| URL + caBundle per-CUDN, credentials per cluster | Both replicate with the network and are not secret; the client certificate must differ per cluster, so it comes from a Secret instead |
| Cluster identity from the certificate CN | A header can be typed by anyone who can reach the plugin; a CN is verified against the client CA during the handshake |
| Certificate reload without restart | Issuers rotate well before expiry, and restarting cluster-manager is what the orphan reconcile works to keep cheap |
| Leader election for the IPAM plugin | Its allocator is in-memory, so a second writer hands out addresses the first already gave away — election is correctness, not availability |
| The lease in PostgreSQL, not a Kubernetes `Lease` | The database is already required, so this adds no dependency and no client-go, and the plugin stays deployable outside Kubernetes |
| Probes on a separate plaintext port | kubelet has no client certificate, so an mTLS probe fails for the leader too, leaving the Service with no endpoints |
| Readiness on `/livez`, not leadership | Leader-gated readiness stalls a Deployment's rollout and deadlocks rolling updates |
| LB in TCP mode, not HTTP | Terminating TLS at the load balancer would discard the client certificate, which is the caller's whole identity |
| DNS names as node identity (`--advertise-addr`) | Node identity survives IP changes; `node status` shows DNS names |
| Virtual service name for clients | One hostname; driver-level connect-time failover; no client-side logic |
| Health-aware DNS registration | A dead node's IP must stop being served or clients keep hitting it |
| Single RR, iBGP, one session per node | iBGP split-horizon requires a reflector; control plane separated from data plane |
| Separate Docker network per cluster | Clusters must be real L3 peers, not neighbours on one bridge, or the BGP topology proves nothing |

## 12. Open items

See [external-ipam-poc-open-questions.md](external-ipam-poc-open-questions.md)
for the full list — notably service-based discovery (blocked on upstream
PR #6794), certificate issuance (who signs the client certificates, and the
shared-CA impersonation trap), and the OCP deployment model.

## 13. Repository layout

```
plexus (this repo)                sibling repos (cloned next to plexus)
├── contrib/cockroachdb.sh       ├── ovn-kubernetes-ext-ipam (the fork)
├── contrib/plexus-kind-*.sh     └── atlas-ipam-dev (the IPAM server)
├── contrib/verify-*.sh           (both public on github.com/yboaron)
├── api/
├── internal/backend/ovnkubernetes/
├── helm/plexus/
└── .github/workflows/demo-verification.yml
```
