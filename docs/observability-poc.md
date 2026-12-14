# Plexus × NetObserv Observability PoC — Quick Guide

This is the short operator guide for the PoC. The detailed design is in
[observability.md](observability.md) and the verified field contract is in
[observability-spike.md](observability-spike.md).

## 1. High-level blocks

```
DECLARED (control)                         OBSERVED (telemetry)
┌─────────────────────────┐                ┌──────────────────────────────┐
│ AND CRs + cluster       │                │ eBPF agent (every node)      │
│ inventory (Secrets)     │                │   ↓ flow records + enrichment│
└──────────┬──────────────┘                │ FLP (per cluster)            │
           ▼                               │   ↓                          │
┌─────────────────────────┐                │ local Loki (per cluster)     │
│ Plexus observability    │──FlowCollector►│   ↓ hub puller              │
│ render (library + CLI)  │  placement     │ hub Loki (central query)     │
│ - placements            │  dashboard     └──────────────┬───────────────┘
│ - FlowCollectors        │                               │
│ - placement.json        │                               │
│ - dashboard JSON        │               ┌───────────────▼───────────────┐
└───────┬─────────┬───────┘               │ Topology API                  │
        │         └──────────────────────►│ placement + VNIs + flows      │
        ▼                                 │ → SVG graph                   │
  Grafana dashboard ◄─────────────────────┴───────────────┬───────────────┘
  (Loki datasource, panels, live topology image)          │
        └──────────────────────────────────────────────────┘
```

| Block | Role |
|---|---|
| AND CRs + cluster inventory | Declared VPC/subnets and fleet membership |
| Plexus controller/OVN-K | Creates namespaces, CUDNs, RouteAdvertisements, VNIs |
| Observability render | Turns ANDs + inventory into per-cluster FlowCollectors, placement, dashboard |
| NetObserv operator/agent/FLP | Captures and enriches flows on every cluster |
| Local Loki + hub puller + hub Loki | Stores flows locally; hub pulls spoke flows (hub→spoke only) |
| Grafana | Fleet/per-AND traffic, heatmap, violations, ASN, console links |
| Topology API | Declared AND→cluster→subnet graph (CIDR + VNI) plus observed edges |
| Installer | Wires everything onto kind (`contrib/plexus-netobserv.sh`) |

The UI is the **join** of declared topology and observed traffic.

## 2. Activate the PoC

### Prerequisites

- Docker access (`sudo usermod -aG docker $USER`), `kind`, `helm`, `kubectl`,
  `go`, `python3`, `curl`, `jq`.
- An `ovn-kubernetes` checkout (`OVN_KUBERNETES_PATH`).
- Passwordless `sudo iptables` for the kind multi-cluster networking.
- If `~/.docker/buildx` is not writable, fix it
  (`sudo chown -R $USER:$USER ~/.docker`) or set
  `DOCKER_CONFIG=$HOME/.docker-plexus` for the build.

### One command from scratch

```bash
cd ~/prj/plexus
OVN_KUBERNETES_PATH=$HOME/prj/ovn-kubernetes \
  make kind-observability-recreate SPOKES=1
```

This deletes the Plexus kind clusters, recreates hub + 1 spoke with OVN-K/FRR,
then installs cert-manager/trust-manager, NetObserv, a local Loki on every
cluster, hub Loki/Grafana, the topology API, renders/applies the
FlowCollectors, provisions the dashboard, starts the hub puller, and creates a
demo `blue` AND with traffic. It verifies that a `PLEXUS:` flow reaches Loki.

To update an existing environment instead:

```bash
make kind-observability
```

Tear down:

```bash
make kind-observability-delete   # stack only
make kind-delete                 # kind clusters
```

### Create more ANDs (optional)

The installer creates `blue` if no AND exists. To see two ANDs, create
`green` and refresh (CIDRs must not overlap):

```bash
export KUBECONFIG=$HOME/plexus-hub.conf
cat <<'EOF' | kubectl apply -f -
apiVersion: plexus.io/v1beta1
kind: AdministrativeNetworkDomain
metadata:
  name: green
spec:
  subnets:
    - {name: web, cidrs: ["10.2.0.0/24"], type: Public}
    - {name: app, cidrs: ["10.2.10.0/24"], type: Private}
    - {name: db,  cidrs: ["10.2.20.0/24"], type: Isolated}
EOF
kubectl wait --for=condition=Ready and/green --timeout=5m
make kind-observability   # refresh placement/VNIs/labels + demo traffic
```

## 3. Open the Grafana UI

Get the hub IP:

```bash
HUB_IP=$(docker inspect plexus-hub-control-plane \
  --format '{{(index .NetworkSettings.Networks "kind").IPAddress}}')
echo "Grafana: http://${HUB_IP}:30000"
```

Open `http://${HUB_IP}:30000` (login `admin` / `admin`, or the
`GRAFANA_ADMIN_PASSWORD` you passed), then **Dashboards → Plexus —
Multi-cluster Network Observability** (UID `plexus-netobserv`).

If the browser cannot reach the kind bridge:

```bash
KUBECONFIG=$HOME/plexus-hub.conf kubectl -n monitoring port-forward svc/grafana 3000:3000
# open http://localhost:3000
```

Set `and=All` (or `blue`/`green`), `cluster=All`, `window=15m`.

| Panel | Expected |
|---|---|
| Fleet Overview | one row per AND: subnets, clusters, flows, bytes |
| AND Summary | egress/ingress bytes/packets/flows, external egress |
| Subnet Traffic and Top Talkers | per-subnet series |
| Connectivity Heatmap | observed src→dst edges |
| Topology (AND to subnets) | table: AND, Subnet, Type, Cluster, Flows |
| Network Topology (live) | graph: AND → cluster → subnet with CIDR + VNI; observed edges |
| Policy Violations | usually empty; cross-AND/Isolated edges would show |
| External Egress by ASN | BGP-known destinations (see caveat) |
| Per-Cluster NetObserv Consoles | per-cluster links |

### Reading the live topology graph

A subnet node has three lines:

```text
green:app:Private
10.2.10.0/24
VNI 4103 / IP-VRF 4104
```

- **CIDR** — from `placement.json` (declared).
- **VNI** — the MAC-VRF VNI (`spec.network.evpn.macVRF.vni`): the EVPN L2
  segment for the subnet.
- **IP-VRF** — the IP-VRF VNI (`spec.network.evpn.ipVRF.vni`): the L3 VRF
  used for routing between subnets in the AND. `Public`/`Private` have one;
  `Isolated` has only the MAC-VRF VNI (e.g. `VNI 4105`).
- `routeTarget` is a BGP extended community, not a VNI, and is not shown.
- Dashed edges are declared containment: `AND → cluster → subnet`.
- Solid edge labels are **flow-record counts** in the selected `window`, not
  packets, bytes, or connections. The query groups by
  `(SrcSubnetLabel, DstSubnetLabel)` and does **not** group by
  `K8S_ClusterName`, so the number is summed across clusters; hub+spoke
  double counting is possible.
- A self-loop is intra-subnet traffic. In this demo the loops are OVN-K UDN
  health probes: node `ovn-k8s-mp5` (e.g. `10.2.10.2`) → pod
  (e.g. `10.2.10.3`), ICMP every ~15s; 60 per cluster × 2 clusters ≈ 120 in
  15 minutes. The external `curl` demo traffic has no Plexus destination
  label, so it does not appear as an edge.
- Cross-subnet `Private` edges (e.g. `app → web`) are absent until CNC
  (`ClusterNetworkConnect`) routing exists.

## 4. Verify from the CLI

```bash
export KUBECONFIG=$HOME/plexus-hub.conf
kubectl get and
kubectl get flowcollector cluster -o yaml

# topology API
curl -s "http://${HUB_IP}:30080/nodes?and=All" | jq
curl -s "http://${HUB_IP}:30080/topology.svg?and=All" -o /tmp/topology.svg

# offline graph export
make observability-topology AND=All \
  OBSERVABILITY_LOKI_URL=http://${HUB_IP}:31000
# out/observability/topology.svg / .dot
```

A quick Loki check (Grafana Explore or curl):

```logql
sum by (K8S_ClusterName, SrcSubnetLabel) (
  count_over_time({app="netobserv-flowcollector"} | json
    | SrcSubnetLabel=~"PLEXUS:.*" [15m]))
```

## 5. PoC scope and known limitations

**Included**

- Per-cluster placement derivation mirroring the OVN-K backend semantics.
- `plexus observability render` (FlowCollectors, placement, dashboard JSON).
- CIDR-based `PLEXUS:<and>:<subnet>:<type>` enrichment (colon separator, since
  NetObserv rejects `/` in custom label names).
- NetObserv on hub and spokes, local Loki per cluster, hub-initiated puller,
  central hub Loki.
- Grafana dashboard (fleet, per-AND, traffic, heatmap, topology table, live
  topology image, violations, ASN, console links).
- Live topology API: AND → cluster → subnet, CIDRs, MAC-VRF/IP-VRF VNIs, and
  observed edges.
- One-command install/update/recreate; demo AND (`blue`) and optional
  `green`; FlowCollector/dashboard provisioning via sidecar.
- VNI allocator restart fix (reserve existing CUDN VNIs before allocating).

**Not included / known limitations**

- **CNC / cross-subnet routing**: no `ClusterNetworkConnect`; cross-subnet
  `Private` traffic (and its edges) is not routable. Same-subnet
  cross-cluster flows work.
- **No controller integration (Phase 5b)**: rendering is out-of-band; re-run
  `make kind-observability` after changing ANDs. The FlowCollector is a
  singleton and `customLabels` is an atomic list, so the PoC owns the whole
  object.
- **No 3-AND automated demo/verification** yet (blue + optional green is what
  the installer creates); no NetObserv console exposure; no per-tenant RBAC.
- **Counters are flow-record sums**: `Egress` is source-subnet, `Ingress` is
  destination-subnet; `flows` counts log records, and bytes/packets are
  summed from those records. They are not request/connection counts.
- **DNS and probes dominate packet counts**; external responses can make
  ingress differ from egress.
- **External egress caveat**: in kind, `DstASN` can mark internal UDN
  destinations with the lab ASN, so the ASN panel is “BGP-known egress”, not
  strictly internet egress.
- **Same CIDRs on every cluster** can yield duplicate UDN IPs; use
  `K8S_ClusterName` to disambiguate.
- **Environment workarounds**: the controller is scheduled on the hub
  control-plane because the hub worker could not reach the spoke API in this
  kind network; the VNI restart fix is in this PoC branch and should be
  proposed upstream separately.

## 6. Troubleshooting

- **`go: cannot find GOROOT`** — this host has a broken `GOROOT`; run
  `export GOROOT=/usr/lib/golang` or prefix Go/make commands with
  `env -u GOROOT`.
- **Docker buildx permission** — see prerequisites (`chown` or
  `DOCKER_CONFIG`).
- **No flows / empty panels** — check `kubectl get and` is Ready, the
  FlowCollector is applied on each cluster, the demo traffic pods exist
  (`kubectl get pods -A -l plexus.io/demo=true`), and the hub puller log
  (`out/netobserv/aggregator-plexus-spoke-1.log`).
- **Topology image blank** — check the `topology-api` pod and that the browser
  can reach `http://<hub-ip>:30080/topology.svg`.
- **Spoke API unreachable from the controller** — the controller is scheduled
  on the hub control-plane via the chart's `nodeSelector`/`tolerations`.
- **VNI collision after a controller restart** — fixed by rebuilding VNI state
  from all CUDNs before allocating; if a bad CUDN exists, delete and let the
  controller recreate it.
- **No cross-subnet `Private` edges** — CNC/ClusterNetworkConnect is not
  implemented; same-subnet cross-cluster flows work.
- **External ASN** — in kind, `DstASN` can mark internal UDN destinations with
  the lab ASN; true internet egress needs a `DstSubnetLabel!~"PLEXUS:.*"`
  filter.
