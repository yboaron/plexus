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

## How to run

```bash
make kind-external-ipam CLUSTERS=3 WORKERS=0   # ~25 min (bring up everything)
make kind-cockroachdb                           # ~5 min  (deploy DB, run tests)
make kind-restart-reconcile                     # ~3 min  (orphan release)
```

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

**Restart reconcile** (`verify-restart-reconcile.sh`):
- Delete a pod while cluster-manager is scaled to zero → the allocation is
  orphaned (no event will ever release it)
- Restart cluster-manager → **the orphan is released**
- An untouched pod keeps the same address → **the reconcile is selective,
  not a wipe**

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
| URL per-CUDN, identity per cluster | URL replicates with the network; `--cluster-name` must differ; credentials never in the CUDN |
| DNS names as node identity (`--advertise-addr`) | Node identity survives IP changes; `node status` shows DNS names |
| Virtual service name for clients | One hostname; driver-level connect-time failover; no client-side logic |
| Health-aware DNS registration | Dead node's IP must stop being served or clients keep hitting it |
| Single RR, iBGP, one session per node | iBGP split-horizon requires a reflector; control plane separated from data plane |

## Open items

See [external-ipam-poc-open-questions.md](external-ipam-poc-open-questions.md)
for the full list — notably service-based discovery (blocked on upstream
PR #6794), mTLS, atlas HA, and the OCP deployment model.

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
