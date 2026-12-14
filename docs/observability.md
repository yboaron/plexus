# Plexus Multi-cluster Network Observability

This document describes the Plexus × NetObserv PoC: hub-side, multi-cluster
flow visibility for AdministrativeNetworkDomains (ANDs). The authoritative
plan is [observability-poc-plan.md](observability-poc-plan.md).

The PoC answers three questions for an operator:

1. Which ANDs exist across the fleet, where are their subnets placed, and how
   much traffic do they carry?
2. For one AND (for example `blue`), what is the observed topology between its
   subnets, including cross-cluster edges, external egress, and policy
   violations?
3. How do I drill into a single cluster's NetObserv console for raw flows,
   pods, and drops?

## Architecture

```text
HUB (plexus-hub)                                  SPOKE (plexus-spoke-N)
┌───────────────────────────────┐                ┌──────────────────────────────┐
│ AND API + Plexus controller   │                │ ovnk: CUDN + RA + namespaces │
│                               │                │                              │
│ plexus observability render ──┼── manifests ──►│ NetObserv operator            │
│  reads AND + cluster Secrets  │                │   FlowCollector(name=cluster)│
│                               │                │   eBPF agent + FLP           │
│ local Loki + Grafana          │  hub-initiated │                              │
│ hub pulls each spoke's Loki ──┼── pull ────────┤ local Loki (ClusterIP)       │
└───────────────────────────────┘                └──────────────────────────────┘
```

- NetObserv enriches each flow with a CIDR-based subnet label
  `PLEXUS:<and>:<subnet>:<type>`. Plexus object labels are **not** present in
  flows; enrichment is by CIDR through
  `FlowCollector.processor.subnetLabels.customLabels`.
- `processor.multiClusterDeployment: true` plus `processor.clusterName` adds the
  cluster identity to each flow (stream label `K8S_ClusterName`).
- One `FlowCollector` named `cluster` is rendered per cluster from a Placement.
- **Plexus only permits hub -> managed-cluster access.** Spokes therefore write
  flows to a **local Loki** on their own cluster; they never push to the hub.
  Central visibility is hub-initiated: the hub pulls from each spoke's Loki
  (through the spoke kubeconfig) and aggregates into its local Loki for
  Grafana.

## Prerequisites

- A multi-cluster kind environment (`make kind-multi`).
- NetObserv operator installed on every cluster that hosts subnets. The hub
  hosts no-AZ subnets too, so install NetObserv there as well.
- cert-manager and trust-manager on each cluster (NetObserv dependency).
- A **local Loki** on every cluster that hosts subnets. The FlowCollector writes
  to its cluster-local Loki service (for example
  `http://loki.monitoring.svc.cluster.local:3100`).
- Grafana on the hub, with a hub-initiated aggregation/pull path from each
  spoke's Loki. Spokes do not need network access to the hub.
- Node label `topology.kubernetes.io/zone` on nodes when using
  `processor.addZone`.
- frr-k8s on each cluster when using `processor.bgpEnrichment`.

## One-command stack

`contrib/plexus-netobserv.sh` installs or updates the whole PoC on an existing
kind environment, or recreates the environment first:

```bash
# Install/update on existing kind clusters (hub + every discovered spoke)
make kind-observability

# Remove the observability stack, keeping the kind clusters
make kind-observability-delete

# Delete the Plexus kind clusters, recreate hub + N spokes, install everything
make kind-observability-recreate SPOKES=1
```

The script installs cert-manager/trust-manager, NetObserv, and a **local Loki**
on every cluster; Grafana on the hub; renders and applies the FlowCollectors;
adds the NetworkPolicy that lets FLP reach Loki; starts the hub-side pullers
(`contrib/netobserv/loki-pull.py`) that forward each spoke's local flows into
the hub Loki; starts the topology API (NodePort `30080`) used by the live
topology panel; and provisions the dashboard from a labelled ConfigMap (Grafana
sidecar, so no Grafana API credentials are needed). If no AND exists, it also creates a
demo `blue` AND and a traffic pod in each subnet namespace (`--skip-demo`
disables this). Grafana is at `http://<hub-ip>:30000` (default
`admin`/`admin`; set `GRAFANA_ADMIN_PASSWORD`), and the dashboard is imported
as UID `plexus-netobserv`. Prerequisites: Docker access, `kind`, `helm`, `kubectl`,
`go`, `python3`, `curl`, `jq`, the `ovn-kubernetes` checkout
(`OVN_KUBERNETES_PATH`), and passwordless `sudo iptables` for the kind
multi-cluster networking. Existing Helm releases are skipped (or recovered by
rollback if a previous upgrade failed); pass `--force-install` to upgrade them.

## Render the manifests

The render command reads ANDs and cluster Secrets from the hub kubeconfig and
writes one FlowCollector per cluster, `placement.json`, and the Grafana
dashboard.

```bash
plexus observability render \
  --loki-url http://loki.monitoring.svc.cluster.local:3100 \
  --inventory-namespace plexus-system \
  --netobserv-namespace netobserv \
  --out-dir ./out/observability
```

Flags:

| Flag | Default | Purpose |
|---|---|---|
| `--and` | all | AND names to render (repeatable) |
| `--inventory-namespace` | `plexus-system` | namespace holding cluster Secrets |
| `--netobserv-namespace` | `netobserv` | FlowCollector/operator namespace |
| `--loki-url` | (required) | **local** Loki base URL written into each cluster's FlowCollector |
| `--sampling` | `1` | eBPF sampling ratio (demo only) |
| `--cross-cluster-labels` | `true` | label sibling subnets of ANDs present on the cluster |
| `--hub-label` | none | `key=value` labels for the hub in AZ matching |
| `--out-dir` | `./out/observability` | output directory |

or with the Make target:

```bash
make observability-render LOKI_URL=http://<hub-ip>:31000
```

Apply each rendered manifest to its cluster:

```bash
KUBECONFIG=~/.kube/plexus-spoke-1.conf \
  kubectl apply -f out/observability/flowcollector-plexus-spoke-1.yaml
KUBECONFIG=~/.kube/plexus-hub.conf \
  kubectl apply -f out/observability/flowcollector-hub.yaml
```

Install the dashboard (its source of truth is
`contrib/netobserv/dashboard-plexus.json`):

```bash
kubectl --context kind-plexus-hub create configmap plexus-dashboard \
  --from-file=dashboard-plexus.json=contrib/netobserv/dashboard-plexus.json \
  -n monitoring --dry-run=client -o yaml \
  | kubectl --context kind-plexus-hub label --local -f - \
      grafana_dashboard=1 -o yaml \
  | kubectl --context kind-plexus-hub apply -f -
```

`make observability-dashboard` copies the source JSON into
`internal/observability/dashboard-plexus.json`; the embedded copy must stay
byte-for-byte identical (enforced by a unit test).

## Placement semantics

Placement mirrors the OVN-Kubernetes backend's `targetClusters`:

- Empty `availabilityZone.clusterSelector` places the subnet on **all**
  clusters, including the hub.
- A non-empty selector matches `metadata.labels` on the cluster's inventory
  Secret (or `--hub-label` for the hub).
- `availabilityZone.nodeSelector` is preserved in `placement.json`.
- `--cross-cluster-labels=true` renders labels for every subnet of any AND that
  has at least one subnet on the cluster, so peers on other clusters can resolve
  the label. Set it to `false` for strict per-placement labeling.

The render command rejects unparseable or non-masked CIDRs, duplicate
`(and, subnet)` entries, and overlapping CIDRs on the same cluster. Overlap is
checked both for the subnets placed on the cluster and for the subnets
rendered as `customLabels`; with `--cross-cluster-labels=true` the latter
includes sibling subnets of the AND, so two subnets of one AND pinned to
different clusters may not share a CIDR.

## View levels

The dashboard (`uid: plexus-netobserv`) has three levels.

### 1. Fleet landing (`and = All`)

The Fleet Overview panel is a table of AdministrativeNetworkDomains, one row
per AND. The AND name is derived from each subnet's
`PLEXUS:<and>:<subnet>:<type>` label with a LogQL `label_format` template
(`regexReplaceAll`), so the table works without a second data source. Columns:

- **AND**, **Subnets** (distinct reporting subnet labels), **Clusters**
  (distinct reporting cluster names).
- **Flows**, **Bytes**, **External bytes** (`DstASN!=""`).
- **Health**: isolated-source or cross-AND violations in the window, mapped to
  `Healthy` (0 or no violations) or `Degraded` (one or more).

The panel remains a summary, not a global graph.

### 2. Per-AND VPC view (primary deliverable)

Select an AND in the `and` variable. Panels then show only that AND's subnets:

- AND Summary: egress and ingress bytes, packets, and flows
  (`SrcSubnetLabel` and `DstSubnetLabel`), plus external egress bytes
  (`DstASN!=""`).
- Subnet Traffic and Top Talkers: per-subnet timeseries and the top talkers by
  bytes.
- Connectivity Heatmap: `SrcSubnetLabel × DstSubnetLabel` edges with a
  declared-vs-observed classification.
- Topology (AND to subnets): a table of AND, subnet, type, cluster, and flow
  counts derived from the `PLEXUS:` labels.
- Network Topology (live): a Grafana text panel that renders an `<img>` from
  the hub topology API (`topology-api`, NodePort `30080`). The API serves a
  three-layer SVG: **AND → cluster → subnet**. The AND node connects to every
  cluster that hosts one of its subnets (declared placement from
  `placement.json`), each cluster connects to its subnets, and subnet nodes
  show CIDRs plus EVPN VNIs (MAC-VRF, and IP-VRF for Public/Private) read from
  the Plexus CUDNs. Observed subnet-to-subnet flows are solid edges; declared
  nodes appear even before traffic. The image URL carries the dashboard's `and` and
  `window` variables, so selecting an AND filters the graph. The panel is
  provisioned with the hub IP substituted for the `http://TOPOLOGY_API`
  placeholder.
- Topology graph export: the same three-layer graph is available offline as
  DOT/SVG via `make observability-topology`. Grafana's `nodeGraph` panel is
  not used because it does not consume Loki's label-shaped frames reliably.

After creating or removing ANDs, re-run `make kind-observability` (or
`make observability-render`) so `placement.json`, `vnis.json`, and the
FlowCollector CIDR labels are refreshed; the topology API reads the mounted
placement and VNI files. The VNI file is generated from the Plexus-owned
CUDNs (`spec.network.evpn.macVRF.vni` / `ipVRF.vni`).
- Policy Violations: three queries — a source-side `Isolated` subnet with
  edges to another subnet, cross-AND edges whose destination is outside the
  selected AND, and destination-side `Isolated` subnets reached from another
  subnet.
- External Egress by ASN: egress grouped by `DstASN`.
- Per-Cluster NetObserv Consoles: one row per reporting cluster with a data
  link to that cluster's NetObserv console.

The declared state is embedded in the label type: `.../Isolated`,
`.../Private`, `.../Public`, `.../VPNOnly`. The Connectivity Heatmap emits all
four `classification` series:

- `allowed/observed`: intra-AND edge from a non-isolated subnet.
- `denied/observed`: cross-AND edge, or an edge from an `Isolated` subnet
  (violation).
- `allowed/unobserved`: a reporting `Private`/`Public`/`VPNOnly` source subnet
  with no observed inter-subnet edge in the window.
- `denied/unobserved`: a reporting `Isolated` source subnet with no observed
  inter-subnet edge (the expected, non-violating case).

The unobserved states are computed with a LogQL `unless` set difference between
all reporting source subnets of that class and the source subnets that produced
an inter-subnet edge. LogQL has no cross product, so they are surfaced per
source subnet rather than per `src × dst` cell; a fully cell-level overlay
would need to join the declared placement graph as an additional data source.
The important signal — declared subnets whose permissions are never exercised
— is preserved.

### 3. Drill-down

The Per-Cluster NetObserv Consoles panel links to each cluster's NetObserv
console for raw flows, pods, and drops. Replace the `:9000/netobserv` URL in the
dashboard JSON with the real console endpoint for your environment.

## Queries

The dashboard uses LogQL against the central Loki. The `and`, `cluster`, and
`window` variables drive filtering. The `cluster` variable uses `query_result`
(not `label_values`) so discovery works whether `K8S_ClusterName` is a Loki stream
label or only a JSON field parsed by `| json`.

```logql
sum by (SrcSubnetLabel, DstSubnetLabel) (
  count_over_time({app="netobserv-flowcollector"} | json
    | SrcSubnetLabel=~"PLEXUS:(${and:regex}):.*"
    | DstSubnetLabel=~"PLEXUS:.*" [$window])
)
```

External egress with ASN:

```logql
sum by (DstASN) (
  sum_over_time({app="netobserv-flowcollector"} | json
    | SrcSubnetLabel=~"PLEXUS:(${and:regex}):.*"
    | DstASN!="" | unwrap Bytes [$window])
)
```

Isolated-subnet violations:

```logql
sum by (SrcSubnetLabel, DstSubnetLabel) (
  count_over_time({app="netobserv-flowcollector"} | json
    | SrcSubnetLabel=~"PLEXUS:(${and:regex}):.*:Isolated"
    | DstSubnetLabel=~"PLEXUS:.*"
    | SrcSubnetLabel != DstSubnetLabel [$window])
)
```

Derive the AND name from the subnet label for the fleet table:

```logql
sum by (domain) (
  count_over_time({app="netobserv-flowcollector"} | json
    | SrcSubnetLabel=~"PLEXUS:.*"
    | label_format domain="{{ regexReplaceAll `PLEXUS:([^:]+):.*` .SrcSubnetLabel `$1` }}"
    [$window])
)
```

Declared-but-unobserved allowed subnets (`unless` subtracts observed edge
sources):

```logql
sum by (SrcSubnetLabel, classification) (
  count_over_time({app="netobserv-flowcollector"} | json
    | SrcSubnetLabel=~"PLEXUS:(${and:regex}):.*:(Private|Public|VPNOnly)"
    | label_format classification="allowed/unobserved" [$window])
)
unless
sum by (SrcSubnetLabel, classification) (
  count_over_time({app="netobserv-flowcollector"} | json
    | SrcSubnetLabel=~"PLEXUS:(${and:regex}):.*:(Private|Public|VPNOnly)"
    | DstSubnetLabel=~"PLEXUS:.*"
    | SrcSubnetLabel != DstSubnetLabel
    | label_format classification="allowed/unobserved" [$window])
)
```

The flow JSON field names are constants in
`internal/observability/flowfields.go`. They were verified against NetObserv
2.0.3-community on a live hub + spoke; see
[observability-spike.md](observability-spike.md). Note that the cluster
identity, namespaces, and `FlowDirection` are Loki **stream labels**, not JSON
fields, and the subnet label is `PLEXUS:<and>:<subnet>:<type>` (NetObserv
rejects `/` in `customLabels[].name`).

## Validate the UI

Open Grafana on the hub:

- Browser on the host: `http://172.18.0.2:30000` (the recreated hub's
  kind-bridge IP may differ; check
  `docker inspect plexus-hub-control-plane --format '{{(index .NetworkSettings.Networks "kind").IPAddress}}'`).
- Remote/SSH: `KUBECONFIG=$HOME/plexus-hub.conf kubectl -n monitoring port-forward svc/grafana 3000:3000`,
  then open `http://localhost:3000`.

Log in as `admin` / the `GRAFANA_ADMIN_PASSWORD` (default `admin`), then open
**Dashboards -> Plexus — Multi-cluster Network Observability** (UID
`plexus-netobserv`).

Set `and=blue`, `cluster=All`, `window=15m`, and check:

| Panel | Expected |
|---|---|
| Fleet Overview | One `blue` row, 3 subnets, 2 clusters, non-zero flows/bytes |
| AND Summary | Ingress/egress bytes, packets, flows, external egress |
| Subnet Traffic and Top Talkers | Time series for `web`, `app`, `db` |
| Connectivity Heatmap | Observed src/dst edges (see the heatmap caveat below) |
| Topology (AND to subnets) | Table: AND, Subnet, Type, Cluster, Flows (one row per subnet per cluster) |
| Network Topology (live) | Live graph image: AND → cluster → subnet layers, subnet CIDRs and EVPN VNIs, observed flows; follows the `and` variable |
| Policy Violations | Usually empty; an `Isolated` or cross-AND edge would appear here |
| External Egress by ASN | External rows; `DstASN` may be empty when the peer ASN is unknown |
| Per-Cluster NetObserv Consoles | Links to `hub` / `plexus-spoke-1` (console exposure is not automated) |

### Reading the live topology graph

- A subnet node shows its **CIDR**, `VNI <n>` = MAC-VRF
  (`spec.network.evpn.macVRF.vni`), and `IP-VRF <n>` = IP-VRF
  (`spec.network.evpn.ipVRF.vni`). `Isolated` subnets have only a MAC-VRF VNI.
  `routeTarget` is a BGP extended community, not a VNI, and is not shown.
- Dashed edges are declared containment (`AND → cluster → subnet`). Solid
  edge labels are **flow-record counts** in the selected window, grouped by
  `(SrcSubnetLabel, DstSubnetLabel)`; the topology query does not group by
  `K8S_ClusterName`, so counts are summed across clusters and can double
  count.
- A self-loop is intra-subnet traffic. In this demo the loops are OVN-K UDN
  health probes: the node's `ovn-k8s-mp5` address (`10.x.x.2`) → the pod's UDN
  address (`10.x.x.3`), ICMP roughly every 15s, i.e. ~60 records per cluster
  per 15 minutes. The external `curl` demo traffic has no Plexus destination
  label, so it is not drawn as an edge.

If a panel is empty:

- Confirm the traffic pods are running:
  `kubectl get pods -A -l plexus.io/demo=true` on both clusters.
- Confirm the dashboard datasource is `loki` and the query returns data in
  **Explore**:
  `sum by (K8S_ClusterName, SrcSubnetLabel) (count_over_time({app="netobserv-flowcollector"} | json | SrcSubnetLabel=~"PLEXUS:.*" [15m]))`.
- For spoke data, check the hub puller:
  `tail out/netobserv/aggregator-plexus-spoke-1.log` and the hub stream labels
  (`K8S_ClusterName` should include `plexus-spoke-1`).
- The heatmap is currently an edge-over-time view rather than a strict
  `src x dst` matrix. The live topology panel is an image served by the hub
  topology API (NodePort `30080`), not a native Grafana graph; if the image is
  blank, check the `topology-api` pod and that the browser can reach the hub
  IP on `30080`. The text panel requires
  `grafana.ini.security.disable_sanitize_html=true` (set by the installer) to
  render the `<img>`. Cross-subnet edges only appear once that traffic is
  routable (CNC). Report the panel name and a screenshot if anything renders
  poorly.

## Limitations

- **Singleton FlowCollector and atomic `customLabels`.** The `FlowCollector` is
  named `cluster` and `processor.subnetLabels.customLabels` is an atomic list.
  The PoC owns the whole object on dedicated kind clusters. A durable solution
  needs a Plexus-owned profile plus an adapter, or an upstream
  `+listType=map`/`+listMapKey=name` change.
- **No per-tenant RBAC.** Flow data is cluster-wide and central; this is an
  admin/operator view. Per-tenant isolation needs Loki multi-tenancy or
  per-tenant datasources.
- **Double counting.** Cross-cluster flows may be observed once on each cluster.
  Deduplicate by flow ID/time where possible; otherwise expect double counts.
  NetObserv 2.0.3 has no `FlowID` field, so use `TimeFlowStartMs`/
  `TimeFlowEndMs` plus the address tuple.
- **No native multi-cluster NetObserv UI.** The PoC assembles the view from a
  hub Loki that receives hub-local flows plus hub-pulled spoke flows. The
  puller is PoC glue: it runs on the hub host, uses port-forwards to spoke
  Lokis, and is not highly available. Prometheus federation is out of scope.
- **Intra-domain routing needs CNC.** The OVN-Kubernetes backend does not
  implement `ClusterNetworkConnect`, so cross-subnet connectivity inside an AND
  (for example `app` to `web`) is not routable. Same-subnet cross-cluster
  traffic (for example `app` to `app`) works over EVPN. The dashboard will show
  no cross-subnet edges until CNC lands.
- **AZ-pinned subnets.** Use `--cross-cluster-labels=true` (the default) so
  remote peers resolve labels.
- **Hub cost.** No-AZ subnets are placed on the hub too, so NetObserv runs
  there. Pin subnets with `availabilityZone.clusterSelector` if hub resources
  are tight.
- **Sampling.** `--sampling 1` is a demo setting and does not scale.
- **Counters are flow-record sums.** `Egress` is source-subnet traffic,
  `Ingress` is destination-subnet traffic; `flows` counts flow records, and
  bytes/packets are summed from those records. They are not request or
  connection counts. DNS lookups and health probes can dominate packet counts.
- **External ASN in kind is ambiguous.** `DstASN` can mark internal UDN
  destinations with the lab ASN, so the "External Egress by ASN" panel is
  really "BGP-known egress". For true internet egress use a
  `DstSubnetLabel!~"PLEXUS:.*"` filter.
- **Live graph edge labels are cluster-summed.** The topology API groups only
  by subnet labels, not `K8S_ClusterName`, so an edge count is the sum over
  clusters. Per-cluster edges would require grouping by the cluster label.
- **VNI restart recovery and controller placement.** The PoC branch contains a
  fix that reserves all existing CUDN VNIs before allocating; a pre-existing
  CUDN created with a conflicting VNI must be deleted and recreated. The
  controller runs on the hub control-plane because the hub worker could not
  reach the spoke API in this kind network.
