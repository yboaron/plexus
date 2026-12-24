# The External IPAM Demo

One AND (VPC), one subnet stretched across three kind clusters as an L2 EVPN
CUDN, every pod address from one external IPAM pool, CockroachDB surviving
node loss with zero data loss. The client uses one hostname and never knows
what happened.

## Topology

```
                    plexus-frr (iBGP route reflector, AS 64512)
                    │         │         │
              ┌─────┴──┐ ┌────┴────┐ ┌──┴──────┐
              │  HUB   │ │ SPOKE-1 │ │ SPOKE-2 │   ← kind clusters
              │ 10.50. │ │ 10.50.  │ │ 10.50.  │   ← stretched subnet
              │  0.3   │ │  0.4    │ │  0.5    │
              └────────┘ └─────────┘ └─────────┘
                   │          │          │
                   └──────────┼──────────┘
                              │
                    shared kind bridge (172.18.0.0/16)
                    = VXLAN underlay for the stretched L2

                    plexus-ipam (atlas) on the kind bridge
                    = one flat pool per network (10.50.0.0/16)
```

- **BGP control plane** rides per-cluster Docker networks (each node has
  exactly one session with the route reflector).
- **VXLAN data plane** rides the shared kind bridge; VTEP IPs = node IPs
  on that bridge. Pod MTU 1400 + VXLAN 50 ≤ underlay 1500.

## Components

| Component | Where | What it does |
|---|---|---|
| PKI (`/tmp/plexus-ipam-certs`) | Host | Throwaway CA: one server cert for the plugin, one client cert per cluster with `CN = <cluster>` |
| Plexus controller | Hub | Watches AND CRs, renders ns + CUDN + VTEP + RA on every cluster |
| OVN-K (fork) | Every cluster | CNI + EVPN + external IPAM client in cluster-manager |
| atlas-ipam | Container on kind bridge | The IPAM server (OKEP-6831): register/allocate/release/list |
| plexus-frr | Container on all cluster networks | Route reflector for EVPN Type-2/3 routes |
| CockroachDB | One pod per cluster, on the stretched subnet | The workload (RF=3, Raft quorum 2/3) |
| CoreDNS (patched) | Every cluster | `clusterset.local` zone: per-pod names + virtual service name |

## The AND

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

No `clusterSelector` → stretched to every cluster. `Private` = intra-domain
routing enabled, no external BGP export.

## How a cluster proves who it is (mTLS)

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

## How a pod gets an address (OKEP-6831)

```
Pod scheduled → cluster-manager sees CUDN with ipam.mode: External
  → POST /v1/networks/<network>/clusters/<cluster>/allocations
  → atlas returns a unique address from the shared flat pool
  → cluster-manager annotates the pod → CNI programs the datapath
```

Every cluster draws from the same pool — no CIDR partitioning, no collisions.

## How clients connect (single point of contact)

```
Client → cockroachdb.cockroach-vpc-db.svc.clusterset.local:26257  (ONE name)
  → DNS returns all Ready nodes' IPs (health-aware registration)
  → driver iterates A records, skips dead ones
  → writes never stop, even during a node failure
```

## How the plugin survives losing a replica (HA)

The plugin is **not stateless**. Its allocator keeps the free-address set in
memory, rebuilt by replaying the store at startup, and allocates under a
process-local lock. Two replicas serving at once would each hand out the
"next free" address from their own copy of that set. So running more than
one is a correctness problem before it is an availability one, and leader
election is what makes it safe rather than what makes it faster.

```
          ┌───────────────┐  HTTP check on /v1/status (200 = holds the lease)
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

A standby answers **503 to everything, including `/v1/status`**. That is
deliberate: it makes the health check leader-aware, so traffic only ever
reaches the live replica, and the 503 is then just the backstop covering the
gap between a leadership change and the check noticing. The OKEP contract
already requires clients to retry a 503 with `Retry-After`, so a failover
looks to cluster-manager like one slow patch.

The lease lives in the database, not in a Kubernetes `Lease`: the database
is already a hard dependency, so this adds none, and it keeps the plugin
deployable outside Kubernetes — which the OKEP treats it as.

This is the same shape the plugin takes on a real cluster:

| kind (here) | Kubernetes / OCP |
|---|---|
| `plexus-ipam-db` container | PostgreSQL StatefulSet (or a managed instance) |
| `plexus-ipam-{a,b}` containers | `Deployment`, `replicas: 2` |
| `plexus-ipam` (haproxy) | `Service` |
| haproxy check on `/v1/status` | `readinessProbe` on `/v1/status` |

The load balancer deliberately takes the name the single container uses, so
the server certificate, the URL handed to cluster-manager and the mTLS tests
are all unchanged — the same trick a `Service` plays, where the stable name
belongs to the service rather than to any one replica. haproxy runs in TCP
mode so the TLS session reaches the replica intact; terminating it at the
load balancer would discard the client certificate, which is the caller's
entire identity.

## How to run

```bash
make kind-external-ipam CLUSTERS=3 WORKERS=0   # ~25 min (bring up everything)
make kind-cockroachdb                           # ~5 min  (deploy DB, run tests)
make kind-restart-reconcile                     # ~3 min  (orphan release)
make kind-ipam-mtls                             # ~1 min  (identity enforcement)
```

The HA stack needs no clusters at all, so it stands alone and takes about
two minutes:

```bash
contrib/ipam-ha-standalone.sh    # build, bring up PG + 2 replicas + LB, verify
```

To run the whole demo *on* the HA stack instead of the single container,
swap the bring-up and add the failover check:

```bash
make kind-external-ipam-ha CLUSTERS=3 WORKERS=0
make kind-ipam-ha                               # ~1 min  (failover)
```

The environment uses mTLS by default; `--no-ipam-mtls` on
`contrib/plexus-kind-multi.sh` falls back to a plaintext plugin with
authentication disabled.

Or use CI: Actions → **Demo Verification** → Run workflow (same thing on a
fresh GitHub runner).

To explore the database UI:

```bash
contrib/cockroachdb.sh ui    # port-forwards :8080, prints a walkthrough
```

## What each test proves

**Environment gate** (`verify-external-ipam.sh`):
- AND Ready → the whole rendering chain worked on every cluster
- CUDN `ipam.mode=External` on all three clusters
- One pod per cluster gets a distinct address from the shared pool

**Demo gate** (`cockroachdb.sh verify`):
- DNS matrix: every pod resolves every peer's name → cross-cluster DNS works
- 3 live nodes in `node status` → one database cluster across three clusters
- Write via hub, read via both spokes → cross-cluster replication
- Workload rows climbing → continuous writes are running

**mTLS** (`verify-ipam-mtls.sh`) — identity is proven, not claimed:
- A valid client certificate is accepted → 200
- No client certificate → **refused at the handshake**
- A certificate with a real cluster's CN from an **untrusted CA** → refused
- A genuine certificate used against **another cluster's path** → 403
  (the handshake succeeds here; only the server-side identity check stops it)

**Restart reconcile** (`verify-restart-reconcile.sh`):
- Delete a pod while cluster-manager is scaled to zero → the allocation is
  orphaned (no event will ever release it)
- Restart cluster-manager → **the orphan is released**
- An untouched pod keeps the same address → **the reconcile is selective,
  not a wipe**

**HA failover** (`verify-ipam-ha.sh`) — one writer, and a takeover that
keeps its state:
- Exactly one replica answers 200; the other answers **503 with
  `Retry-After`** → single writer, and a refusal clients know to retry
- SIGKILL the leader (a crash cannot release a lease, so this is the slow
  expiry path) → the standby takes over within the lease TTL
- The dead leader's allocation is still there → **no data loss**
- A fresh allocation gets a **different** address → the new leader rebuilt
  its allocator from the store rather than starting from an empty one.
  This is the check that matters: a takeover that "works" on an empty
  allocator would hand the same address to two workloads, and nothing
  earlier in the test would notice
- The service address answers 200 with the original leader gone → callers
  never learn which replica is live

**Fail test** (`cockroachdb.sh fail-test`):
- Kill a node → write during the outage succeeds → **Raft quorum holds (2/3)**
- Dead node's IP drops from the virtual name → **DNS follows fleet health**
- Node rejoins → 3 live nodes again → **identity survives (PVC + DNS)**
- `pre-kill` + `during-outage` rows present → **zero data loss**
- Workload rows N → N+10+ → **writes never stopped; the client never knew**

## Design decisions (why, not just what)

| Decision | Why |
|---|---|
| External IPAM for the stretched subnet | Built-in per-cluster IPAM would hand out the same address in two clusters → silent L2 collisions |
| URL + caBundle per-CUDN, credentials per cluster | Both replicate with the network and are not secret; the client certificate must differ per cluster, so it comes from a Secret instead |
| Cluster identity from the certificate CN | A header can be typed by anyone who can reach the plugin; a CN is verified against the client CA during the handshake |
| Certificate reload without restart | Issuers rotate well before expiry, and restarting cluster-manager is what the orphan reconcile works to keep cheap |
| DNS names as node identity (`--advertise-addr`) | Node identity survives IP changes; `node status` shows DNS names |
| Virtual service name for clients | One hostname; driver-level connect-time failover; no client-side logic |
| Health-aware DNS registration | Dead node's IP must stop being served or clients keep hitting it |
| Single RR, iBGP, one session per node | iBGP split-horizon requires a reflector; control plane separated from data plane |
| Leader election for the IPAM plugin | Its allocator is in-memory, so a second writer hands out addresses the first already gave away — election is correctness, not availability |
| The lease in PostgreSQL, not a Kubernetes `Lease` | The database is already required, so this adds no dependency and no client-go, and the plugin stays deployable outside Kubernetes |
| A standby 503s `/v1/status` too | Makes an ordinary HTTP health check leader-aware, so a `Service`/LB routes only to the live replica |
| LB in TCP mode, not HTTP | Terminating TLS at the load balancer would discard the client certificate, which is the caller's whole identity |

## Open items

See [external-ipam-poc-open-questions.md](external-ipam-poc-open-questions.md)
for the full list — notably service-based discovery (blocked on upstream
PR #6794), certificate issuance (who signs the client certificates, and the
shared-CA impersonation trap), and the OCP deployment model.

## Repository layout

```
plexus (this repo)                sibling repos (cloned next to plexus)
├── contrib/cockroachdb.sh       ├── ovn-kubernetes-ext-ipam (the fork)
├── contrib/plexus-kind-*.sh     └── atlas-ipam-dev (the IPAM server)
├── api/                          (both public on github.com/yboaron)
├── internal/backend/ovnkubernetes/
├── helm/plexus/
└── .github/workflows/demo-verification.yml
```
