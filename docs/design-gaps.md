# Plexus Design Gaps

Parked items in **Plexus core** — the AND API and how workloads attach to
it. Deliberately not being fixed now; recorded so they are not rediscovered
later.

These are distinct from
[external-ipam-poc-open-questions.md](external-ipam-poc-open-questions.md),
which tracks questions about the external IPAM PoC and OKEP-6831.

Context: the Plexus OKEP is
[OKEP-6557](https://github.com/ovn-kubernetes/ovn-kubernetes/issues/6557).
It is an idea tracker, and it specifies the **network** side — subnets,
routing, policies, IPAM, AZ pinning, hub/spoke. It says nothing about how a
*workload* attaches to a subnet. The word "namespace" does not appear in
it. Both gaps below sit in that unspecified area, so neither is a deviation
from the OKEP; they are things the OKEP never defined.

---

## Gap 1 — The workload attachment contract is a convention, not an API

**What happens today.** For each subnet, on each selected cluster, Plexus
creates a namespace named `<and>-<subnet>` (`subnet.go:33`) labelled:

```yaml
plexus.io/network-domain: <and>
plexus.io/subnet: <subnet>
plexus.io/subnet-type: <type>
app.kubernetes.io/managed-by: plexus
k8s.ovn.org/primary-user-defined-network: ""
```

The matching CUDN selects that namespace, and a workload is on the subnet
because it is deployed into it. Namespace membership *is* network
membership — that part is forced, not chosen: for a primary UDN, OVN-K
attaches at namespace granularity and there is no pod-level selector.

**The gap.** Nothing tells the user where to deploy.

- `AdministrativeNetworkDomainStatus` contains only `Conditions`
  (`administrativenetworkdomain_types.go:163`). No per-subnet status, no
  namespace, no per-cluster placement.
- `plexus describe` prints subnets, CIDRs, types, AZs and conditions. The
  string "namespace" does not appear in `pkg/cli/describe.go`.
- So the user either knows the `<and>-<subnet>` convention or discovers it
  with `kubectl get ns -l plexus.io/network-domain=<and>`.

This matters because the product split is "Plexus owns the network, you own
the workload". If that is the contract, the handoff point should be
explicit rather than implied by a naming rule.

**Second-order consequence: the user cannot bring their own namespace.**
Plexus creates and owns the namespace and refuses to adopt one it does not
own — `namespace %q exists but is not managed by Plexus` (`subnet.go:105`).
A team with an existing `payments-prod` namespace cannot put it on a
NetworkDomain; they must move workloads into `<and>-<subnet>`. Upstream
CUDN semantics are the opposite: a CUDN *selects* namespaces that already
exist.

Note also that the 1:1 subnet↔namespace mapping is a Plexus decision, not
an OVN-K constraint. A CUDN may select any number of namespaces; Plexus
renders a selector that matches exactly one.

**Possible directions, smallest first**

1. **Report the namespace in status.** Add per-subnet status to the AND:
   the namespace name and which clusters it is ready on. Turns the
   convention into a contract and lets `plexus describe` say "deploy here".
   The reconciler already knows the answer.
2. **Let the user supply namespaces.** A `namespaces` list or
   `namespaceSelector` per subnet, with Plexus validating and adding the
   `k8s.ovn.org/primary-user-defined-network` opt-in label rather than
   creating the namespace. Matches upstream CUDN semantics and removes the
   "cannot use my existing namespace" limitation.

---

## Gap 2 — A workload cannot be dual-homed onto two subnets of one AND

**The question.** Given an AND with subnets `netA` and `netB`, can a
workload attach to both?

**Today: no.** Three facts each foreclose it independently:

1. Plexus renders every subnet as `Role: NetworkRolePrimary`
   (`cudn.go:76`), hardcoded.
2. A namespace may hold at most one **primary** UDN (OVN-K enforces this in
   `PrimaryNetAttachDefNotExist`, `clustermanager/userdefinednetwork/nad.go:46`).
3. Each subnet gets its own namespace, and a pod lives in exactly one
   namespace.

**Important scope limit: this is not a connectivity gap.** All non-Isolated
subnets in an AND share an EVPN route target (`cudn.go:27-38`), so FRR
leaks Type-2 host routes across ipVRFs via symmetric IRB and the subnets
are already L3-reachable from each other. A workload on `netA` can reach
`netB` today.

What is missing is **dual-homing**: a pod with an interface on each subnet.
That is wanted for a narrower set of cases — L2 adjacency to both, traffic
separation across distinct NICs, or appliance-style workloads bridging two
subnets — not for ordinary east-west traffic.

**What it would take**

1. Decouple subnet from namespace (Gap 1, direction 2) — a subnet must be
   attachable to a namespace it does not own.
2. Expose role in the AND API, e.g. `subnet.role: Primary|Secondary`, with
   validation that any namespace ends up with exactly one primary. The
   working shape is **one primary + N secondary**, with secondary
   attachments requested through the usual
   `k8s.v1.cni.cncf.io/networks` annotation.
3. **Upstream dependency if both subnets must be stretched.** External IPAM
   is primary-Layer2-only — the CUDN API states `External` is "Only
   supported for Primary Layer2 ClusterUserDefinedNetworks". A secondary
   attachment would therefore fall back to per-cluster IPAM, which on a
   stretched L2 subnet is exactly the address-collision problem the
   external IPAM work exists to prevent. So dual-homing onto two
   *stretched* subnets is blocked at the OVN-K layer, not just in Plexus.

Point 3 is worth raising on OKEP-6831 while it is still open, if
dual-homed workloads on stretched subnets is a use case worth supporting.
