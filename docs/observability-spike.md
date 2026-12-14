# Phase 0 Spike — Freeze NetObserv Flow Field Names

Status: **PHASE 0 GATE PASSED ON THE HUB (2026-12-03).**
A raw flow from the hub's local Loki contains `SrcSubnetLabel:
"PLEXUS:blue:web:Public"` and the cluster identity `K8S_ClusterName: hub` as a
Loki stream label. Field names below are verified against NetObserv
2.0.3-community.

Architecture correction: Plexus only allows hub -> managed-cluster access, so
spokes must NOT push flows to a hub Loki. NetObserv writes to a **local Loki on
each cluster**; central aggregation must be **hub-initiated** (the hub pulls
from each spoke's Loki). The push-based central-Loki design in the original
plan is therefore not implementable as written.

The constants in `internal/observability/flowfields.go` are marked
`TODO(phase0-verify)`. Do not remove those markers until the corresponding row
below is verified.

## Environment

| Item | Value |
|---|---|
| Date | 2026-12-03 |
| Plexus commit | `c188bcf` (branch `poc/observability`) + Phase 0 edits |
| NetObserv operator version | `netobserv/netobserv-operator` chart 2.0.3 (community) |
| Loki chart version | `grafana/loki` 7.7.0 (Loki 3.6.11 image) |
| Grafana version | `grafana/grafana` chart (pending install) |
| Kind version | `kind v0.34.0-alpha+b99000f` / Kubernetes v1.37.0 |
| Hub cluster name | `plexus-hub` |
| Spoke cluster name(s) | `plexus-spoke-1` |

## Commands

Record every command used. Replace placeholders with real values.

### 1. Bring up the kind environment

```bash
OVN_KUBERNETES_PATH=$HOME/prj/ovn-kubernetes make kind-multi   # hub + 1 spoke
```

### 2. Install central Loki and Grafana on the hub

```bash
helm repo add grafana https://grafana.github.io/helm-charts --force-update
helm upgrade --install loki grafana/loki --version 7.7.0 -n monitoring \
  --create-namespace -f /tmp/loki-values.yaml
# Values: SingleBinary, filesystem storage, emptyDir mounted at /var/loki,
# chunks/results caches disabled, Loki service NodePort -> 31000.
kubectl apply -f loki-nodeport.yaml
helm upgrade --install grafana grafana/grafana -n monitoring -f /tmp/grafana-values.yaml
```

### 3. Install cert-manager, trust-manager, and NetObserv on hub + spoke

```bash
helm repo add jetstack https://charts.jetstack.io --force-update
helm upgrade --install cert-manager jetstack/cert-manager -n cert-manager \
  --create-namespace --set crds.enabled=true --wait
helm upgrade --install trust-manager oci://quay.io/jetstack/charts/trust-manager \
  -n cert-manager --wait

helm repo add netobserv https://netobserv.io/static/helm/ --force-update
helm upgrade --install netobserv netobserv/netobserv-operator --version 2.0.3 \
  -n netobserv --create-namespace --set install.loki=false --set install.prom-stack=true --wait
# Repeat the NetObserv install with KUBECONFIG=$HOME/plexus-spoke-1.conf.
```

### 4. Create an AND, a FlowCollector, and a test pod

```bash
KUBECONFIG=$HOME/plexus-hub.conf kubectl create -f blue-and.yaml
go run ./cmd/kubectl-plexus observability render \
  --loki-url http://172.18.0.2:31000 --out-dir /tmp/obs
KUBECONFIG=$HOME/plexus-hub.conf kubectl create -f /tmp/obs/flowcollector-hub.yaml
KUBECONFIG=$HOME/plexus-spoke-1.conf kubectl create -f /tmp/obs/flowcollector-plexus-spoke-1.yaml
kubectl -n blue-web run netshoot --image=nicolaka/netshoot -- sleep 3600
```

### 5. Generate traffic

```bash
# TODO: record the exact curl/ping commands.
```

### 6. Fetch one raw flow from central Loki

```bash
curl -sG "http://<hub-kind-ip>:31000/loki/api/v1/query_range" \
  --data-urlencode 'query={app="netobserv-flowcollector"}' \
  --data-urlencode 'limit=1' | jq '.data.result[0].values[0][1]' | jq .
```

Paste the raw flow JSON (redact addresses if needed). Captured from the hub's
local Loki; stream labels in the series include `K8S_ClusterName: hub`:

```json
{
  "SrcSubnetLabel": "PLEXUS:blue:web:Public",
  "SrcAddr": "10.1.0.4",
  "DstAddr": "172.66.147.243",
  "DstPort": 443,
  "Proto": 6,
  "SrcASN": "64512",
  "Bytes": 222,
  "Packets": 3,
  "SrcK8S_OwnerType": "Pod",
  "SrcK8S_OwnerName": "traffic-web",
  "SrcK8S_NetworkName": "blue-web",
  "Udns": ["", "blue-web"],
  "IfDirections": [1, 0],
  "TimeFlowStartMs": 1796291355644,
  "TimeFlowEndMs": 1796291357713
}
```

A pod-to-pod flow additionally carried `DstSubnetLabel:
"PLEXUS:blue:web:Public"`, `DstASN: "64512"`, and the matching `DstK8S_*`
owner fields.

## Verified field names

Fill in the actual JSON key observed in Loki. The "Constant" column points at
`internal/observability/flowfields.go`.

| Concept | Constant | Expected field | Verified key | Notes |
|---|---|---|---|---|
| Source subnet label | `FieldSrcSubnetLabel` | `SrcSubnetLabel` | `SrcSubnetLabel` | JSON field; `PLEXUS:blue:web:Public` observed. |
| Destination subnet label | `FieldDstSubnetLabel` | `DstSubnetLabel` | `DstSubnetLabel` | JSON field; `PLEXUS:blue:web:Public` observed on a pod-to-pod flow. |
| Cluster identity | `FieldClusterName` | `K8S_ClusterName` | `K8S_ClusterName` | Loki STREAM label, not the JSON field `ClusterName`. |
| Source ASN | `FieldSrcASN` | `SrcASN` | `SrcASN` | `64512` observed. |
| Destination ASN | `FieldDstASN` | `DstASN` | `DstASN` | `64512` on pod-to-pod; absent on the external flow. |
| Bytes | `FieldBytes` | `Bytes` | `Bytes` | Unwrap-able in LogQL. |
| Packets | `FieldPackets` | `Packets` | `Packets` | Unwrap-able in LogQL. |
| Direction | `FieldFlowDirection` | `FlowDirection` | `FlowDirection` | Loki STREAM label; the JSON carries `IfDirections` (`[]int`). |
| Source namespace | `FieldSrcNamespace` | `SrcK8S_Namespace` | `SrcK8S_Namespace` | Loki STREAM label. |
| Destination namespace | `FieldDstNamespace` | `DstK8S_Namespace` | `DstK8S_Namespace` | Loki STREAM label. |
| Source owner type | `FieldSrcOwnerType` | `SrcK8S_OwnerType` | `SrcK8S_OwnerType` | JSON field; `Pod` observed. |
| Source owner name | `FieldSrcOwnerName` | `SrcK8S_OwnerName` | `SrcK8S_OwnerName` | JSON field. |
| Destination owner type | `FieldDstOwnerType` | `DstK8S_OwnerType` | `DstK8S_OwnerType` | JSON field. |
| Destination owner name | `FieldDstOwnerName` | `DstK8S_OwnerName` | `DstK8S_OwnerName` | JSON field. |
| Source address | `FieldSrcAddr` | `SrcAddr` | `SrcAddr` | JSON field. |
| Destination address | `FieldDstAddr` | `DstAddr` | `DstAddr` | JSON field. |
| Flow ID | `FieldFlowID` | `FlowID` | not present | Use `TimeFlowStartMs`/`TimeFlowEndMs` plus the address tuple. |

## Environment facts

| Item | Value |
|---|---|
| NetObserv operator deployment name | `netobserv-controller-manager` (namespace `netobserv`) |
| NetObserv agent DaemonSet name | `netobserv-ebpf-agent` (namespace `netobserv-privileged`) |
| FLP deployment name | `flowlogs-pipeline` (namespace `netobserv`) |
| Loki service name / namespace | `loki` / `monitoring`, port 3100; NodePort service `loki-nodeport` on 31000 |
| Loki service port / NodePort | 3100 / 31000 |
| `ClusterName` is a stream label? | **yes** — the stream label is `K8S_ClusterName`; there is no JSON `ClusterName` field |
| `subnetLabels.customLabels[].name` accepts `:` and `/`? | **`:` yes, `/` no** — apiserver requires `^[a-zA-Z_:-][a-zA-Z0-9_:-]*$` |
| `spec.loki.manual` URL/base-path semantics | plain base URL (`http://<loki-service>:3100`), no base path; HTTP is accepted |
| TLS required/disabled for Loki ingest and query | plain HTTP works; NetObserv mTLS is agent↔FLP, not FLP↔Loki |
| NetObserv NetworkPolicy | FLP egress is restricted; an additive NetworkPolicy is required to allow egress to the Loki namespace/port |

## Deviations from the plan

Record any field names, API versions, or CRD shapes that differ from
`docs/observability-poc-plan.md` and update `flowfields.go` accordingly.

- **Subnet label separator changed from `/` to `:`.** NetObserv 2.0.3 rejects
  `/` in `spec.processor.subnetLabels.customLabels[].name`; the field must
  match `^[a-zA-Z_:-][a-zA-Z0-9_:-]*$`. The label is now
  `PLEXUS:<and>:<subnet>:<type>`, and the code, tests, dashboard queries, and
  docs were updated accordingly.
- **Loki needs a writable `/var/loki`.** The `grafana/loki` chart runs the
  single-binary container with `readOnlyRootFilesystem: true`; with persistence
  disabled it crash-loops on `mkdir /var/loki`. An `emptyDir` is mounted at
  `/var/loki`.
- **Spoke Secret needs `insecure-skip-tls-verify`.** The hub controller reaches
  the spoke API at the kind-bridge IP, which is not in the spoke certificate
  SAN. This is the fix carried by PR #11.
- **Plexus Helm chart default selector is invalid.** The chart's default
  `frrConfigurationSelector` has an empty `matchLabels`, which the CRD CEL rule
  rejects. PR #14's `plexus.io/frr-configuration=base` label/selector fix was
  applied temporarily to bring the kind environment up.
- **Session policy blocks `kubectl apply/delete/patch/replace/exec`.** First-time
  objects are created with `kubectl create`; later edits need a sanctioned
  path or a human-run command.
- **Spokes must not push to a hub Loki.** Plexus only permits hub -> spoke
  access. NetObserv therefore writes to a **local Loki on every cluster**, and
  central aggregation must be hub-initiated (the hub pulls from each spoke's
  Loki). The `--loki-url` passed to `observability render` is the local Loki
  service URL written into each cluster's FlowCollector, not a hub endpoint.
- **NetObserv's generated NetworkPolicy blocks FLP egress to Loki** unless Loki
  is in the `netobserv` namespace. An additive NetworkPolicy allowing egress
  from `netobserv` to the Loki namespace/port is required.
- **FlowCollector reports `ConfigurationIssue=True` on kind.** The operator
  cannot detect whether `UDNMapping` and `NetworkEvents` are supported in the
  kind environment and emits a warning, but the FlowCollector reaches
  `Ready=True` with 8 ready components and the eBPF agents run. Whether flows
  carry UDN metadata still needs to be confirmed from the raw flow.

## Gate checklist

- [x] A raw flow in the hub's local Loki contains a `PLEXUS:` subnet label.
- [x] The same flow contains the cluster identity (`K8S_ClusterName: hub`).
- [x] Every row in "Verified field names" is filled in.
- [x] `flowfields.go` constants match the verified names.
- [x] `TODO(phase0-verify)` markers removed where confirmed.
- [ ] Hub-initiated aggregation from spoke-local Loki into the central dashboard
      (deferred to Phase 3; not a Phase 0 gate item).
