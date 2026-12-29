# External IPAM PoC — Open Questions and Design Comments

**Status:** Living document · **Date:** 2026-12-21
**Scope:** The stretched-L2-CUDN external IPAM demo (see
[cockroachdb-vpc-poc-plan.md](cockroachdb-vpc-poc-plan.md) for the plan).
Companion to [external-ipam-poc.md](external-ipam-poc.md) (runbook).

Questions here are things we know we must answer before the OCP phase or
before contributing upstream. Each carries context, a proposed direction,
and where it should be resolved.

**Scope boundary.** These are cross-cutting: answering them needs OVN-K,
Plexus or the OKEP to move, not just the IPAM server. Gaps that the
server can close on its own live in
[atlas-ipam-dev `docs/open-issues.md`](https://github.com/yboaron/atlas-ipam-dev/blob/feat/okep-6831-server/docs/open-issues.md)
— today: no cluster allowlist behind the client CA, no schema
versioning, no metrics, and no way to reclaim a decommissioned cluster's
addresses.

---

## Settled for the PoC (context for readers)

- Stretched L2 CUDN across hub + one spoke; IPv4 first; one external IPAM
  instance with a flat pool per network; pool keyed by network name,
  registration per `(network, cluster)`.
- Wire contract: the pinned OKEP-6831 OpenAPI; OVN-K is the client,
  atlas-ipam-dev the server. Neither side modifies the contract.
- URL lives per-CUDN (rendered by Plexus from `PlexusControllerConfig`);
  cluster identity lives per cluster-manager (`--cluster-name`).
- IPAM mode selection is platform-level: `externalIPAM` set in the
  PlexusControllerConfig → all CUDNs use `ipam.mode: External`.

## Open questions

### 1. IPAM mode selection: global vs per-AND/subnet, and the validation gap

**Q:** Who chooses the IPAM mode, at what granularity?
**Context:** Today a single platform flag. A subnet stretched across
clusters *requires* external IPAM (built-in per-cluster allocators would
hand out duplicate addresses silently) — but nothing enforces it.
**Direction:** Keep the platform flag; add a validation rule in Plexus:
placement resolves to >1 cluster while `externalIPAM` is unset → reject
or condition-error the AND. Defer per-AND/per-subnet choice until the
OKEP's `ExternalIPAMBackend` CRD (backend *reference*, not URL/boolean).
The long-term model in OKEP-6557 is external IPAM for all AND subnets.
**Resolve in:** plexus API + OKEP-6557 follow-up.

### 2. Production endpoint (URL) flow

**Q:** How does Plexus learn the atlas URL in production?
**Context:** PoC derives a container IP at deploy time. Production needs a
stable, node-routable, host-resolvable DNS name (cluster-manager is
hostNetwork; `*.svc.cluster.local` does not resolve) via Gateway API /
LB / NodePort+VIP, reachable from every cluster sharing the pool.
**Direction:** plexus-operator deploys atlas as a component and writes the
URL into `PlexusControllerConfig` automatically; admin never types a URL.
URL is effectively immutable per CUDN (OKEP non-goal) — so choose the DNS
name once and load-balance behind it.
**Resolve in:** plexus-operator design; OCP-phase installer.

### 3. Wire `{network}` identifier

**Q:** Which exact name goes on the wire?
**Context:** The contract requires an RFC 1123 label; OVN-K's internal
CUDN network name is `cluster_udn_<name>` (underscores). Our fix
sanitizes deterministically (`cluster-udn-x`). Both clusters must derive
the same value or pools split.
**Direction:** Comment on PR #6832 to bless one canonical mapping in the
OKEP so independent implementations agree.
**Resolve in:** OKEP-6831 review comment.

### 4. `--cluster-name` semantics

**Q:** Feature-scoped flag or generic cluster identity?
**Context:** Conceptually generic (any "call an external service as this
cluster" feature needs it; the mTLS cert CN must match it). Currently
documented as External-IPAM-specific; config location is already generic
(`[ClusterManager]`).
**Direction:** Keep placement generic, requirement feature-gated; reword
the OKEP Configuration section ("cluster identity presented to external
services; currently required by External IPAM"). Populate from the
platform's identity source (fleet manager / OCP infrastructureName).
**Resolve in:** OKEP-6831 review comment; plexus/ovnk deployment tooling.

### 5. Restart reconcile (orphan release) — RESOLVED

**Q:** How are allocations of pods deleted while cluster-manager was down
released?
**Answer:** `ReleaseOrphans` now runs from `networkClusterController.Start`,
after the pod and IPAMClaim informers have synced, and repeats every 10
minutes. The live set is built from two halves —
`PodAllocator.LiveAllocationOwners` (reusing the same NAD mapping
`reconcile()` uses) and `IPAMClaimReconciler.LiveAllocationOwners` (the
reservations that outlive their pods). Both fail closed: any error
abandons the pass rather than narrowing it, because releasing against an
incomplete set would take addresses from running pods.
**Verified by:** `contrib/verify-restart-reconcile.sh`, which reproduces
the exact leak window (delete a pod with cluster-manager scaled to zero)
and asserts both that the orphan is released and that an untouched pod
keeps its address.

### 6. IPAMClaim / `owner` semantics for External networks

**Q:** Persistent IPs and cross-cluster live migration on stretched subnets?
**Context:** `NewAllocator` currently *rejects* `lifecycle: Persistent`.
Main flow uses `ipamclaim/<uid>` owners; the contract's `owner` is the
claim reference `namespace/name` — the mapping rule needs writing down.
Server already implements owner-references + co-hold.
**Direction:** Send the claim reference as `owner` on allocate; relax the
rejection; add e2e with KubeVirt migration as stretch goal.
**Resolve in:** ovnk branch + OKEP-6831 clarification.

### 7. mTLS on both sides — RESOLVED

**Q:** Security model before any real deployment.
**Answer:** atlas gained `-auth=mtls`, which takes the caller's identity
from the client certificate's Common Name and serves TLS itself with
`RequireAndVerifyClientCert` against `-tls-client-ca` (the CA is required,
not optional: without it any self-signed CN would be believed). OVN-K
presents the key pair from `--external-ipam-cert-dir`, and refuses to start
a network whose certificate CN disagrees with `--cluster-name` rather than
403 on every allocation. Both sides re-read the files on change, so an
issuer can rotate without a restart; a failed reload keeps the last good
certificate, because issuers write cert and key non-atomically.
**Verified by:** `contrib/verify-ipam-mtls.sh` — a valid certificate is
accepted, no certificate and an untrusted-CA certificate bearing a real
cluster's CN are both refused at the handshake, and a genuine certificate
used against another cluster's path gets 403.
**Still deployment-specific:** who issues the certificates on OCP, and
how the CN is sourced (see question 4).

The issuance model is not a detail. A CA shared with the clusters it
issues for defeats the isolation: any cluster holding the key can mint a
certificate bearing another cluster's CN, and the plugin — which verifies
the chain and reads the CN — will accept it. Per-cluster CAs that the
plugin all trusts have the same hole. So the client CA must stay somewhere
the clusters cannot reach, and each cluster must receive only its own leaf.

For Plexus that falls out naturally: the controller already runs on the hub
holding credentials for every spoke, so the hub can issue centrally (via
cert-manager) and mirror each leaf Secret into its spoke, renewals
included. The kind PKI is built the same way deliberately — one CA on the
host, one leaf per cluster — so it rehearses the OCP model rather than
shortcutting it.

**Follow-ups worth doing before OCP:** an identity allowlist on atlas
(`-auth-mtls-allowed-clusters`), so a mis-issued certificate from a trusted
CA still fails; and, longer term, moving the identity to a SAN URI, since
X.509 name constraints apply to SANs and not to the Common Name. Raised
upstream as comment 7 on PR #6832.

### 8. atlas HA and storage — RESOLVED

**Q:** Production topology for the IPAM service itself.
**Context:** PoC was a single replica + SQLite. The KEP describes the target
as "2+ **stateless** replicas", and that word turned out to be the thing to
correct: the service is not stateless. Its allocator holds the free-address
set in memory, rebuilt by replaying the store at startup, and allocates
under a process-local lock. Two replicas serving concurrently would each
hand out the next free address from their own copy. The unique
`(network, ip)` constraint would reject the second write, but the loser's
in-memory state is then wrong. So **leader election is a correctness
requirement, not an availability feature** — worth saying explicitly in the
OKEP, since "stateless replicas" invites an implementation that is not safe.

**Resolution:** PostgreSQL store behind the existing `Store` interface, plus
a lease row in that same database electing one active replica.
- A shared `dialect` layer keeps SQLite and PostgreSQL one implementation,
  so a fix cannot land in only one.
- The lease is a DB row rather than a Kubernetes `Lease`: the database is
  already a hard dependency so this adds none, it avoids client-go, and it
  keeps the plugin deployable outside Kubernetes as the OKEP assumes.
- A replica that cannot renew **steps down** rather than retrying. Serving
  writes while unable to prove it holds the lease is the one outcome that
  breaks the single-writer guarantee.
- A new leader builds a **fresh** allocator. `Service.rebuild()` is not
  idempotent — replaying the store onto an allocator that already holds
  those addresses fails — and this is the path a replica that led before
  takes on re-acquiring.
- A standby answers 503 + `Retry-After` to everything including
  `/v1/status`, which makes an ordinary health check leader-aware, so a
  `Service` routes only to the live replica.

**Verified:** `contrib/verify-ipam-ha.sh` against PostgreSQL + two replicas
+ a load balancer; `contrib/ipam-ha-standalone.sh` runs it without a
cluster. Failover after SIGKILL completes within the lease TTL with no lost
allocations, and the new leader's allocator is rebuilt (it does not re-hand
out an address already in use).

**Worth noting on the way:** concurrent `CREATE TABLE IF NOT EXISTS` from
two replicas starting together is **not** safe in PostgreSQL — the
existence check and the catalogue insert are separate steps, so the loser
dies on a duplicate key in `pg_type_typname_nsp_index`. This is exactly
what a `Deployment` rollout does, and it crash-looped a replica until a
schema advisory lock was added. Any other service adopting the "each
replica applies the schema at startup" pattern has the same bug.

**Still open:** etcd instead of PostgreSQL if the KEP settles on a dedicated
quorum; DR (PostgreSQL backups vs etcd snapshots).
**Resolve in:** atlas-ipam-dev repo.

### 9. Orphan reclamation for decommissioned clusters

**Q:** What cleans allocations of a cluster that never comes back?
**Context:** OKEP leaves it TBD (background sweep after grace vs admin
force-wipe). Restart reconcile only covers clusters that return.
**Direction:** Admin force-release API first (deterministic), background
sweeper later if needed.
**Resolve in:** atlas-ipam-dev + OKEP comment.

### 10. Registration / pool operations API

**Q:** How does an operator see which clusters registered a pool?
**Context:** No such read exists; `/v1/status` shows only per-pool
aggregates. Debugging multi-cluster registration today requires per-cluster
list calls.
**Direction:** Add an admin-scope listing (may need a separate
authorization class vs workload APIs).
**Resolve in:** atlas-ipam-dev; possibly OKEP comment.

### 11. IPAM health visibility

**Q:** How does a user see that allocation is broken?
**Context:** A failed plugin surfaces only as pods stuck in
ContainerCreating (cost us real debugging time). CUDN conditions cover
NAD/EVPN/RA but not IPAM.
**Direction:** `IPAMReady`-style CUDN condition + pod events + Prometheus
metrics on both sides.
**Resolve in:** ovnk branch + atlas.

### 12. OCP deployment model

**Q:** How does the whole stack install on real clusters?
**Context:** CNO manages OVN-K on OCP; EVPN/RA/External IPAM availability
via CNO is unverified. Plexus needs an operator/OLM installer; atlas may
run as a component managed by plexus-operator.
**Direction:** Investigate CNO vs custom OVN-K build early (biggest
deployment risk); plexus-operator owns CRDs+controller+atlas component.
**Resolve in:** OCP-phase planning (clusters expected ~6-10 weeks out).

### 13. IPv6 / dual-stack pools

**Q:** Stretched dual-stack subnet support.
**Context:** PoC is IPv4-only; the atlas data model is dual-stack-ready;
OVN-K side needs IPv6 EVPN validation (Type-2 routes, ND suppression).
**Resolve in:** ovnk branch + atlas tests.

### 14. Cross-cluster DNS on OCP

**Q:** How is the clusterset zone served on real OCP clusters?
**Context:** kind/vanilla clusters: the script patches the coredns
ConfigMap directly (works, auto-reloaded). OCP's DNS is operator-managed
and manual ConfigMap edits are reverted. Verified from Submariner
Lighthouse's ServiceDiscovery controller (submariner-operator), OCP has
two operator-sanctioned mechanisms:
1. `coredns-custom` ConfigMap in `openshift-dns` — keys named
   `<name>.server` containing arbitrary CoreDNS server blocks are merged
   into the live Corefile; can hold hosts records directly.
2. `dns.operator.openshift.io` DNS CR (`default`) `spec.servers` with
   `forwardPlugin.upstreams` — declarative forwarding of a zone to a
   resolver we run (Lighthouse's default OCP path; it deploys
   lighthouse-coredns and forwards `clusterset.local` to it).
**Direction:** our record set is small and mostly static → mechanism 1
(`plexus.server` key with the same hosts block), no extra resolver
component needed. `register_dns`/`unregister_dns` in
`contrib/cockroachdb.sh` are the seam. Longer term, a plexus-side
controller registering stretched-subnet workloads (the "Lighthouse for
stretched CUDNs" role) is a product opportunity; upstream OKEP-6641
(CoreDNS plugin for UDNs) is the intra-cluster complement.
**Why not just adopt Lighthouse/MCS and be done:** it would need no new
DNS component — Lighthouse can run in service-discovery-only mode (a
`ServiceDiscovery` CR, no gateway, since EVPN is already the data plane),
and the demo's Service, StatefulSet and clusterset name are already the
shape it expects, so the swap would be adding a `ServiceExport` and
deleting `register_dns`/`unregister_dns`. The blocker is upstream of
Lighthouse: for headless services it copies Kubernetes' own
EndpointSlices one-to-one, and those carry `status.podIP` — the
default-network address, which does not cross the cluster boundary. The
stretched-subnet address exists only in the `k8s.ovn.org/pod-networks`
annotation. So OVN-K has to surface the primary-UDN address into the
EndpointSlice before any MCS implementation can serve a usable record.
Submariner's own precedent for substituting an address is Globalnet,
which writes a per-pod global IP into the exported EndpointSlice; our
case is simpler, since the address is real and needs no NAT. This is a
sharper statement of "blocked on PR #6794": one change, in one
component, that unblocks every MCS implementation rather than just
Lighthouse.
**Resolve in:** plexus OCP-phase installer; possible upstream comment on
OKEP-6641 (PR #6642) and on PR #6794.

### 15. Deferred demo scope (not forgotten)

- L3 CUDNs within one AND (inter-subnet route leaking) — needs the OVN-K
  wildcard route-target export fix (`*:N` is import-only in FRR) and the
  OKEP-6557 RA/FRRConfiguration reconciliation.
- IPv6 workloads; CockroachDB UI-oriented demo tests; continuous-write
  client workload with multi-host failover.
