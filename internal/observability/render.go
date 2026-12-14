package observability

import (
	"fmt"
	"sort"
	"strings"
)

const (
	// flowCollectorAPIVersion is the NetObserv FlowCollector API version used
	// by the PoC.
	flowCollectorAPIVersion = "flows.netobserv.io/v1beta2"

	// flowCollectorName is the singleton FlowCollector name in NetObserv.
	flowCollectorName = "cluster"

	// annotationRenderedBy identifies manifests produced by Plexus.
	annotationRenderedBy = "plexus.io/rendered-by"

	// annotationNetworkDomain lists the network domains covered by a rendered
	// FlowCollector.
	annotationNetworkDomain = "plexus.io/network-domain"

	// managedByPlexus is the value of the rendered-by annotation.
	managedByPlexus = "plexus"

	// defaultSampling is the eBPF sampling ratio used when none is supplied.
	defaultSampling = 1
)

// RenderOptions controls FlowCollector rendering.
type RenderOptions struct {
	// NetObservNamespace is the namespace where the NetObserv operator and
	// FlowCollector live.
	NetObservNamespace string

	// LokiURL is the central Loki base URL used for both ingestion and
	// queries.
	LokiURL string

	// Sampling is the eBPF sampling ratio. Zero or negative defaults to 1.
	Sampling int
}

// RenderFlowCollector returns a FlowCollector object as an unstructured map.
//
// The returned map is deterministic: label subnets are sorted by their
// rendered label, and features use the fixed order required by the PoC.
func RenderFlowCollector(p Placement, opts RenderOptions) (map[string]any, error) {
	lokiURL := strings.TrimSpace(opts.LokiURL)
	if lokiURL == "" {
		return nil, fmt.Errorf("loki URL is required")
	}

	sampling := opts.Sampling
	if sampling <= 0 {
		sampling = defaultSampling
	}

	labelSubnets := p.LabelSubnets
	if labelSubnets == nil {
		// DerivePlacements always populates LabelSubnets, but a caller may
		// build a Placement by hand. Treat an unset label set as "label every
		// subnet placed here".
		labelSubnets = p.Subnets
	}
	labelSubnets = append([]PlacedSubnet(nil), labelSubnets...)
	sort.SliceStable(labelSubnets, func(i, j int) bool {
		return SubnetLabel(labelSubnets[i]) < SubnetLabel(labelSubnets[j])
	})

	customLabels := make([]any, 0, len(labelSubnets))
	for _, subnet := range labelSubnets {
		cidrs := make([]any, len(subnet.CIDRs))
		for i, cidr := range subnet.CIDRs {
			cidrs[i] = cidr
		}
		customLabels = append(customLabels, map[string]any{
			"cidrs": cidrs,
			"name":  SubnetLabel(subnet),
		})
	}

	domains := make([]string, 0, len(labelSubnets))
	seenDomains := make(map[string]struct{}, len(labelSubnets))
	for _, subnet := range labelSubnets {
		if _, ok := seenDomains[subnet.NetworkDomain]; ok {
			continue
		}
		seenDomains[subnet.NetworkDomain] = struct{}{}
		domains = append(domains, subnet.NetworkDomain)
	}
	sort.Strings(domains)

	obj := map[string]any{
		"apiVersion": flowCollectorAPIVersion,
		"kind":       "FlowCollector",
		"metadata": map[string]any{
			"name": flowCollectorName,
			"annotations": map[string]any{
				annotationRenderedBy:    managedByPlexus,
				annotationNetworkDomain: strings.Join(domains, ","),
			},
		},
		"spec": map[string]any{
			"namespace": opts.NetObservNamespace,
			"processor": map[string]any{
				"service": map[string]any{
					"tlsType": "Auto-mTLS",
				},
				"multiClusterDeployment": true,
				"clusterName":            p.Cluster.Name,
				"addZone":                true,
				"bgpEnrichment":          true,
				"subnetLabels": map[string]any{
					"customLabels": customLabels,
				},
			},
			"agent": map[string]any{
				"ebpf": map[string]any{
					"features": []any{"UDNMapping", "SecondaryNetworks", "NetworkEvents"},
					"sampling": sampling,
				},
			},
			"loki": map[string]any{
				"mode": "Manual",
				"manual": map[string]any{
					"ingesterUrl": lokiURL,
					"querierUrl":  lokiURL,
				},
			},
		},
	}

	return obj, nil
}
