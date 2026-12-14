package observability

import (
	"fmt"
	"net"
	"sort"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/labels"

	v1beta1 "github.com/ovn-kubernetes/plexus/api/administrativenetworkdomain/v1beta1"
)

// ClusterRef is the minimal cluster identity needed to derive placements.
// It mirrors the relevant fields of multicluster.ClusterInfo without tying
// the observability package to the inventory implementation.
type ClusterRef struct {
	// Name is the unique cluster name (the kubeconfig Secret name for spokes,
	// or "hub" for the management cluster).
	Name string

	// IsHub is true for the management cluster.
	IsHub bool

	// Labels are matched by a subnet's availabilityZone.clusterSelector.
	Labels map[string]string
}

// PlacedSubnet describes a subnet as it is exposed on a cluster.
type PlacedSubnet struct {
	// NetworkDomain is the owning AdministrativeNetworkDomain name.
	NetworkDomain string

	// Subnet is the subnet name within the network domain.
	Subnet string

	// Type is the subnet connectivity class: Public, Private, Isolated, or
	// VPNOnly. Empty input types default to Private.
	Type string

	// Namespace is the deterministic "<and>-<subnet>" workload namespace.
	Namespace string

	// CIDRs are the CIDR strings declared by the subnet.
	CIDRs []string

	// NodeSelector is the subnet's availabilityZone.nodeSelector, preserved
	// verbatim.
	NodeSelector map[string]string
}

// Placement is the derived observability view of a single cluster.
type Placement struct {
	// Cluster identifies the cluster this placement belongs to.
	Cluster ClusterRef

	// Subnets are the subnets physically placed on this cluster.
	Subnets []PlacedSubnet

	// LabelSubnets are the subnets whose CIDRs are rendered as
	// FlowCollector subnet labels on this cluster.
	LabelSubnets []PlacedSubnet
}

// Options controls placement derivation.
type Options struct {
	// CrossClusterLabels includes every subnet of any network domain that has
	// at least one subnet placed on the cluster. This lets peers on other
	// clusters resolve the subnet label.
	CrossClusterLabels bool
}

// DerivePlacements returns one Placement per cluster, sorted by cluster name.
//
// Subnets within a placement are sorted by (network domain, subnet). The
// result is deterministic and safe to render or serialize.
func DerivePlacements(ands []v1beta1.AdministrativeNetworkDomain, clusters []ClusterRef, opts Options) ([]Placement, error) {
	sortedClusters := append([]ClusterRef(nil), clusters...)
	sort.SliceStable(sortedClusters, func(i, j int) bool {
		return sortedClusters[i].Name < sortedClusters[j].Name
	})

	seenClusters := make(map[string]struct{}, len(sortedClusters))
	for _, c := range sortedClusters {
		if c.Name == "" {
			return nil, fmt.Errorf("cluster name must not be empty")
		}
		if _, ok := seenClusters[c.Name]; ok {
			return nil, fmt.Errorf("duplicate cluster name %q", c.Name)
		}
		seenClusters[c.Name] = struct{}{}
	}

	// Validate network domains up front. Duplicate domain names would produce
	// duplicate (and, subnet) entries on every matching cluster.
	seenDomains := make(map[string]struct{}, len(ands))
	for i := range ands {
		and := &ands[i]
		if and.Name == "" {
			return nil, fmt.Errorf("network domain name must not be empty")
		}
		if _, ok := seenDomains[and.Name]; ok {
			return nil, fmt.Errorf("duplicate network domain %q", and.Name)
		}
		seenDomains[and.Name] = struct{}{}

		seenSubnets := make(map[string]struct{}, len(and.Spec.Subnets))
		for j := range and.Spec.Subnets {
			subnet := &and.Spec.Subnets[j]
			if subnet.Name == "" {
				return nil, fmt.Errorf("network domain %q has a subnet with an empty name", and.Name)
			}
			if _, ok := seenSubnets[subnet.Name]; ok {
				return nil, fmt.Errorf("duplicate subnet %q in network domain %q", subnet.Name, and.Name)
			}
			seenSubnets[subnet.Name] = struct{}{}
			if err := validateCIDRs(subnet.CIDRs); err != nil {
				return nil, fmt.Errorf("network domain %q subnet %q: %w", and.Name, subnet.Name, err)
			}
		}
	}

	placements := make([]Placement, len(sortedClusters))
	for i := range sortedClusters {
		placements[i] = Placement{Cluster: sortedClusters[i]}
	}
	index := make(map[string]int, len(sortedClusters))
	for i, c := range sortedClusters {
		index[c.Name] = i
	}

	for i := range ands {
		and := &ands[i]
		for j := range and.Spec.Subnets {
			subnet := &and.Spec.Subnets[j]
			targets, err := targetClusters(subnet, sortedClusters)
			if err != nil {
				return nil, fmt.Errorf("network domain %q subnet %q: %w", and.Name, subnet.Name, err)
			}
			for _, cluster := range targets {
				p := &placements[index[cluster.Name]]
				p.Subnets = append(p.Subnets, placedSubnet(and.Name, subnet))
			}
		}
	}

	for i := range placements {
		p := &placements[i]
		sortPlacedSubnets(p.Subnets)
		if err := validatePlacement(p); err != nil {
			return nil, err
		}

		if opts.CrossClusterLabels {
			domainsOnCluster := make(map[string]struct{}, len(p.Subnets))
			for _, s := range p.Subnets {
				domainsOnCluster[s.NetworkDomain] = struct{}{}
			}
			for i := range ands {
				and := &ands[i]
				if _, ok := domainsOnCluster[and.Name]; !ok {
					continue
				}
				for j := range and.Spec.Subnets {
					p.LabelSubnets = append(p.LabelSubnets, placedSubnet(and.Name, &and.Spec.Subnets[j]))
				}
			}
			sortPlacedSubnets(p.LabelSubnets)
		} else {
			p.LabelSubnets = append([]PlacedSubnet(nil), p.Subnets...)
		}

		// LabelSubnets is what the rendered FlowCollector actually contains, so
		// validate it even though it can include sibling subnets that are not
		// placed on this cluster. Otherwise two subnets of the same AND pinned
		// to different clusters could share a CIDR and still both appear in
		// processor.subnetLabels.customLabels, making the CIDR-to-label mapping
		// ambiguous.
		if err := validateRenderedLabels(p); err != nil {
			return nil, err
		}
	}

	return placements, nil
}

// SubnetLabel returns the NetObserv subnet label for a placed subnet:
// "PLEXUS:<and>:<subnet>:<type>".
func SubnetLabel(s PlacedSubnet) string {
	return fmt.Sprintf("PLEXUS:%s:%s:%s", s.NetworkDomain, s.Subnet, s.Type)
}

// targetClusters mirrors the OVN-Kubernetes backend's targetClusters
// semantics: an empty cluster selector means every cluster (including the
// hub), while a non-empty selector is matched against ClusterRef.Labels.
func targetClusters(subnet *v1beta1.Subnet, clusters []ClusterRef) ([]ClusterRef, error) {
	selector := subnet.AvailabilityZone.ClusterSelector
	if len(selector.MatchLabels) == 0 && len(selector.MatchExpressions) == 0 {
		return clusters, nil
	}

	sel, err := metav1.LabelSelectorAsSelector(&selector)
	if err != nil {
		return nil, fmt.Errorf("parsing cluster selector: %w", err)
	}

	matched := make([]ClusterRef, 0, len(clusters))
	for _, cluster := range clusters {
		if sel.Matches(labels.Set(cluster.Labels)) {
			matched = append(matched, cluster)
		}
	}
	return matched, nil
}

func placedSubnet(domain string, subnet *v1beta1.Subnet) PlacedSubnet {
	subnetType := string(subnet.Type)
	if subnetType == "" {
		subnetType = string(v1beta1.SubnetTypePrivate)
	}

	cidrs := make([]string, len(subnet.CIDRs))
	for i, cidr := range subnet.CIDRs {
		cidrs[i] = string(cidr)
	}

	var nodeSelector map[string]string
	if len(subnet.AvailabilityZone.NodeSelector) > 0 {
		nodeSelector = make(map[string]string, len(subnet.AvailabilityZone.NodeSelector))
		for k, v := range subnet.AvailabilityZone.NodeSelector {
			nodeSelector[k] = v
		}
	}

	return PlacedSubnet{
		NetworkDomain: domain,
		Subnet:        subnet.Name,
		Type:          subnetType,
		Namespace:     fmt.Sprintf("%s-%s", domain, subnet.Name),
		CIDRs:         cidrs,
		NodeSelector:  nodeSelector,
	}
}

func sortPlacedSubnets(subnets []PlacedSubnet) {
	sort.SliceStable(subnets, func(i, j int) bool {
		if subnets[i].NetworkDomain != subnets[j].NetworkDomain {
			return subnets[i].NetworkDomain < subnets[j].NetworkDomain
		}
		return subnets[i].Subnet < subnets[j].Subnet
	})
}

func validateCIDRs(cidrs []v1beta1.CIDR) error {
	for _, cidr := range cidrs {
		ip, network, err := net.ParseCIDR(string(cidr))
		if err != nil {
			return fmt.Errorf("invalid CIDR %q: %w", cidr, err)
		}
		if !ip.Equal(network.IP) {
			return fmt.Errorf("CIDR %q is not a masked network; use %q", cidr, network.String())
		}
	}
	return nil
}

func validatePlacement(p *Placement) error {
	seen := make(map[string]struct{}, len(p.Subnets))
	for _, s := range p.Subnets {
		key := s.NetworkDomain + "/" + s.Subnet
		if _, ok := seen[key]; ok {
			return fmt.Errorf("duplicate subnet %q in network domain %q on cluster %q",
				s.Subnet, s.NetworkDomain, p.Cluster.Name)
		}
		seen[key] = struct{}{}
	}
	return validateNoOverlappingCIDRs(p.Cluster.Name, p.Subnets, "placed subnets")
}

// validateRenderedLabels checks the set of subnets that is actually written to
// the FlowCollector as subnet labels. With CrossClusterLabels this set includes
// sibling subnets that are not placed on the cluster, so it must be validated
// independently of the placed subnet set.
func validateRenderedLabels(p *Placement) error {
	seen := make(map[string]struct{}, len(p.LabelSubnets))
	for _, s := range p.LabelSubnets {
		key := s.NetworkDomain + "/" + s.Subnet
		if _, ok := seen[key]; ok {
			return fmt.Errorf("duplicate subnet %q in network domain %q in rendered labels on cluster %q",
				s.Subnet, s.NetworkDomain, p.Cluster.Name)
		}
		seen[key] = struct{}{}
	}
	return validateNoOverlappingCIDRs(p.Cluster.Name, p.LabelSubnets, "subnet labels")
}

type placedNetwork struct {
	subnet PlacedSubnet
	net    *net.IPNet
}

func validateNoOverlappingCIDRs(cluster string, subnets []PlacedSubnet, scope string) error {
	networks := make([]placedNetwork, 0, len(subnets))
	for _, s := range subnets {
		for _, cidr := range s.CIDRs {
			_, network, err := net.ParseCIDR(cidr)
			if err != nil {
				return fmt.Errorf("network domain %q subnet %q on cluster %q: invalid CIDR %q: %w",
					s.NetworkDomain, s.Subnet, cluster, cidr, err)
			}
			networks = append(networks, placedNetwork{subnet: s, net: network})
		}
	}

	for i := 0; i < len(networks); i++ {
		for j := i + 1; j < len(networks); j++ {
			if !cidrsOverlap(networks[i].net, networks[j].net) {
				continue
			}
			return fmt.Errorf("overlapping CIDRs on cluster %q in %s between %s/%s (%s) and %s/%s (%s)",
				cluster, scope,
				networks[i].subnet.NetworkDomain, networks[i].subnet.Subnet, networks[i].net.String(),
				networks[j].subnet.NetworkDomain, networks[j].subnet.Subnet, networks[j].net.String())
		}
	}

	return nil
}

func cidrsOverlap(a, b *net.IPNet) bool {
	return a.Contains(b.IP) || b.Contains(a.IP)
}
