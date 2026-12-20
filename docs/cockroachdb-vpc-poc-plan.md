# Plexus PoC — Deliveries, Phases, and Repo Work

**Status:** Draft · **Date:** 2026-12-16
**OVN-K branch:** `poc/external-ipam`, worktree
`/home/yboaron/prj/ovn-kubernetes-ext-ipam`, based on upstream `master`
commit `4d60d98cd` (2026-12-17).
**Goal:** CockroachDB on one Plexus AND whose **L2 CUDN is stretched across
two Kind clusters**, IPv4 first, then IPv6.

**Terms**
- **Stretched L2 CUDN:** one L2 EVPN CUDN (same name/CIDR/VNI) on every
  cluster; MAC-VRF switching; external IPAM gives unique IPs from one flat
  pool.
- **L3 CUDN:** a per-cluster CUDN with an IP-VRF; multiple L3 CUDNs in one
  AND leak routes to each other. (Plexus renders these as L2 EVPN subnets
  with an IP-VRF today.)

---

## Deliveries and phases

| Phase | Target delivery | OVN-Kubernetes (private branch) | Plexus | External IPAM service |
|---|---|---|---|---|
| **P0** | Two Kind clusters (hub + one spoke), IPv4 EVPN baseline, simple CUDN | None; enable EVPN, RouteAdvertisements, local gateway, frr-k8s | Kind bootstrap, external FRR RR, storage class, image preload, sample AND | None |
| **P1** | **External IPAM for primary L2 CUDN** (hard feature) | `ipam.mode: External` + `externalIPAM` API and CEL (primary L2 CUDN only); cluster-manager HTTP allocator (register/allocate/release/list); pod annotation, release, restart reconcile; feature gate + per-cluster identity | `PlexusControllerConfig` external-IPAM fields; render `layer2.ipam` into the CUDN; build against the private OVN-K branch; IPAM readiness in status | New simple HTTP service implementing the OKEP-6831 API: flat IPv4 pool per network, allocate/release/list, persistence, idempotency |
| **P2** | Stretched L2 CUDN IPv4 end-to-end | Validate EVPN Type-2/3 with external-IPAM CUDNs; fix gaps found | One IPv4 subnet with no `clusterSelector`; same CUDN/VNI on both clusters; per-cluster status | Serve the demo allocations |
| **P3** | CockroachDB IPv4 across clusters | None | StatefulSets per cluster, join-list ConfigMap script, PVCs, failure test | None |
| **P4** | Stretched L2 CUDN IPv6/dual-stack | Validate IPv6 Type-2, ND suppression, IP-VRF `advertise ipv6 unicast`; fix gaps | Dual-stack subnet; validation | IPv6 pool support |
| **P5** (later) | L3 CUDN in the same AND; scale to 3 clusters; OCP | Wildcard export route-target fix; RA/FRR reconciliation | Multi-subnet `clusterSelector` + shared RT; 3-cluster and OCP deployment | Per-network pools as needed |

---

## Key investment: External IPAM

This is the largest new feature and the critical path. Neither half exists
today — OKEP-6831 is documentation only.

1. **OVN-K client side (private branch).** Implement the OKEP-6831 contract:
   `ipam.mode: External` on primary L2 CUDNs, `externalIPAM` connection
   fields, cluster-manager calls to register/allocate/release/list,
   pod annotation, and restart reconciliation.
2. **External IPAM server side (simple module).** A small HTTP service
   implementing the same API: one flat pool per network, unique IPv4/IPv6
   allocation, persistence, idempotent operations. Proposed as a new repo
   under the user's GitHub account (working name `external-ipam`), no mTLS
   in Kind. Reuse `metal-stack/go-ipam` (MIT) for prefix/IP allocation and
   etcd/Postgres storage, and wrap it with the OKEP HTTP API.

There is no off-the-shelf implementation of the OKEP API. NetBox, phpIPAM,
Infoblox, or BlueCat can be used later behind a thin adapter, but the OVN-K
client work is identical. CNI IPAM plugins and DHCP do not fit the primary
L2 CUDN flow.

Reference projects for the server design: `metal-stack/go-ipam` (allocator
engine), Cluster API IPAM providers (`IPAddressClaim`/pool semantics),
Metal3 `ip-address-manager` (`IPClaim`/`IPAddress`), KubeVirt
`ipam-extensions` (IPAMClaim lifecycle), Whereabouts and PizzIPAM (pool and
concurrency ideas), NetBox/phpIPAM (REST model and adapter targets).

---

## Repo summary

- **ovnk (private branch):** External IPAM mode/client; IPv6 EVPN validation;
  later the wildcard export route-target fix for L3 CUDNs.
- **plexus:** CUDN/IPAM rendering and config; Kind environment; CockroachDB
  demo manifests; AND status for placements/IPAM.
- **external IPAM module:** new simple service (Plexus repo or separate).
- **contrib/kind:** 2-cluster bootstrap, external FRR RR, storage,
  CockroachDB image.

---

## Risks / decisions

- Cross-repo build: Plexus imports OVN-K CRD types, so it must build against
  the private branch (`replace`/workspace).
- IP collisions before P1: use pinned test IPs for the P0/P2 datapath spike,
  or do P1 first.
- CockroachDB peer discovery across clusters: ConfigMap join list populated
  by a hub script.
- IPv6 VTEP/underlay is out of scope; the PoC keeps an IPv4 underlay.
- Decide whether the reference IPAM service lives in the Plexus repo or a
  separate repository.
