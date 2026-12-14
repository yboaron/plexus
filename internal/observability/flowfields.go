package observability

// NetObserv flow field names used by the Grafana dashboard LogQL queries.
//
// Verified against NetObserv 2.0.3-community on a kind hub + spoke environment
// on 2026-12-03. Fields annotated "stream label" are part of the Loki stream
// label set; the others are JSON fields extracted with `| json`.
const (
	// FieldSrcSubnetLabel is the source subnet label derived from the
	// FlowCollector subnetLabels.customLabels entry. JSON field.
	FieldSrcSubnetLabel = "SrcSubnetLabel"

	// FieldDstSubnetLabel is the destination subnet label derived from the
	// FlowCollector subnetLabels.customLabels entry. JSON field.
	FieldDstSubnetLabel = "DstSubnetLabel"

	// FieldClusterName is the cluster identity added by
	// processor.multiClusterDeployment/clusterName. It is a Loki stream label
	// named K8S_ClusterName, not the JSON field "ClusterName".
	FieldClusterName = "K8S_ClusterName"

	// FieldSrcASN is the source autonomous system number enriched by BGP.
	// JSON field, present when BGP enrichment knows the ASN.
	FieldSrcASN = "SrcASN"

	// FieldDstASN is the destination autonomous system number enriched by BGP.
	// JSON field; it can be absent when the peer's ASN is unknown.
	FieldDstASN = "DstASN"

	// FieldBytes is the byte count for a flow. JSON field; unwrap-able.
	FieldBytes = "Bytes"

	// FieldPackets is the packet count for a flow. JSON field; unwrap-able.
	FieldPackets = "Packets"

	// FieldFlowDirection is a Loki stream label. The flow JSON carries an
	// IfDirections []int array instead of this field.
	FieldFlowDirection = "FlowDirection"

	// FieldSrcNamespace is the source workload namespace. Loki stream label.
	FieldSrcNamespace = "SrcK8S_Namespace"

	// FieldDstNamespace is the destination workload namespace. Loki stream label.
	FieldDstNamespace = "DstK8S_Namespace"

	// FieldSrcOwnerType is the source owner kind (Pod, Service, ...). JSON field.
	FieldSrcOwnerType = "SrcK8S_OwnerType"

	// FieldSrcOwnerName is the source owner name. JSON field.
	FieldSrcOwnerName = "SrcK8S_OwnerName"

	// FieldDstOwnerType is the destination owner kind. JSON field.
	FieldDstOwnerType = "DstK8S_OwnerType"

	// FieldDstOwnerName is the destination owner name. JSON field.
	FieldDstOwnerName = "DstK8S_OwnerName"

	// FieldSrcAddr is the source IP address. JSON field.
	FieldSrcAddr = "SrcAddr"

	// FieldDstAddr is the destination IP address. JSON field.
	FieldDstAddr = "DstAddr"

	// FieldFlowID is not present in NetObserv 2.0.3 flow JSON. Use the
	// timestamps below plus the address tuple for cross-cluster de-duplication.
	FieldFlowID = "FlowID"

	// FieldTimeFlowStartMs is the flow start timestamp in milliseconds.
	FieldTimeFlowStartMs = "TimeFlowStartMs"

	// FieldTimeFlowEndMs is the flow end timestamp in milliseconds.
	FieldTimeFlowEndMs = "TimeFlowEndMs"
)
