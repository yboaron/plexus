package observability

import (
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"

	v1beta1 "github.com/ovn-kubernetes/plexus/api/administrativenetworkdomain/v1beta1"
)

func testCluster(name string, isHub bool, clusterLabels map[string]string) ClusterRef {
	return ClusterRef{Name: name, IsHub: isHub, Labels: clusterLabels}
}

func testSubnet(name, cidr, subnetType string) v1beta1.Subnet {
	return v1beta1.Subnet{
		Name:  name,
		CIDRs: []v1beta1.CIDR{v1beta1.CIDR(cidr)},
		Type:  v1beta1.SubnetType(subnetType),
	}
}

func testAND(name string, subnets ...v1beta1.Subnet) v1beta1.AdministrativeNetworkDomain {
	return v1beta1.AdministrativeNetworkDomain{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec:       v1beta1.AdministrativeNetworkDomainSpec{Subnets: subnets},
	}
}

func placementFor(placements []Placement, cluster string) Placement {
	for _, p := range placements {
		if p.Cluster.Name == cluster {
			return p
		}
	}
	Fail("no placement for cluster " + cluster)
	return Placement{}
}

func subnetNames(subnets []PlacedSubnet) []string {
	names := make([]string, len(subnets))
	for i, s := range subnets {
		names[i] = s.NetworkDomain + "/" + s.Subnet
	}
	return names
}

var _ = Describe("DerivePlacements", func() {
	It("places a subnet with no availability zone on every cluster including the hub", func() {
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("web", "10.1.0.0/24", "Public")),
		}
		clusters := []ClusterRef{
			testCluster("hub", true, nil),
			testCluster("spoke-1", false, map[string]string{"region": "east"}),
		}

		placements, err := DerivePlacements(ands, clusters, Options{CrossClusterLabels: true})
		Expect(err).NotTo(HaveOccurred())
		Expect(placements).To(HaveLen(2))

		hub := placementFor(placements, "hub")
		Expect(hub.Cluster.IsHub).To(BeTrue())
		Expect(subnetNames(hub.Subnets)).To(Equal([]string{"blue/web"}))
		Expect(hub.Subnets[0].Namespace).To(Equal("blue-web"))
		Expect(hub.Subnets[0].CIDRs).To(Equal([]string{"10.1.0.0/24"}))
		Expect(hub.Subnets[0].Type).To(Equal("Public"))

		spoke := placementFor(placements, "spoke-1")
		Expect(subnetNames(spoke.Subnets)).To(Equal([]string{"blue/web"}))
	})

	It("places a subnet only on clusters matching its availability zone selector", func() {
		subnet := testSubnet("app", "10.1.10.0/24", "Private")
		subnet.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "east"},
		}
		ands := []v1beta1.AdministrativeNetworkDomain{testAND("blue", subnet)}
		clusters := []ClusterRef{
			testCluster("hub", true, map[string]string{"region": "west"}),
			testCluster("spoke-east", false, map[string]string{"region": "east"}),
			testCluster("spoke-east-2", false, map[string]string{"region": "east"}),
		}

		placements, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).NotTo(HaveOccurred())
		Expect(placementFor(placements, "hub").Subnets).To(BeEmpty())
		Expect(subnetNames(placementFor(placements, "spoke-east").Subnets)).To(Equal([]string{"blue/app"}))
		Expect(subnetNames(placementFor(placements, "spoke-east-2").Subnets)).To(Equal([]string{"blue/app"}))
	})

	It("matches availability zone selectors expressed as matchExpressions", func() {
		subnet := testSubnet("app", "10.1.10.0/24", "Private")
		subnet.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchExpressions: []metav1.LabelSelectorRequirement{{
				Key:      "region",
				Operator: metav1.LabelSelectorOpIn,
				Values:   []string{"east"},
			}},
		}
		ands := []v1beta1.AdministrativeNetworkDomain{testAND("blue", subnet)}
		clusters := []ClusterRef{
			testCluster("hub", true, nil),
			testCluster("spoke-east", false, map[string]string{"region": "east"}),
		}

		placements, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).NotTo(HaveOccurred())
		Expect(placementFor(placements, "hub").Subnets).To(BeEmpty())
		Expect(placementFor(placements, "spoke-east").Subnets).To(HaveLen(1))
	})

	It("preserves the node selector verbatim", func() {
		subnet := testSubnet("app", "10.1.10.0/24", "Private")
		subnet.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "east"},
		}
		subnet.AvailabilityZone.NodeSelector = map[string]string{
			"topology.kubernetes.io/zone": "zone-a",
		}
		ands := []v1beta1.AdministrativeNetworkDomain{testAND("blue", subnet)}
		clusters := []ClusterRef{testCluster("spoke-east", false, map[string]string{"region": "east"})}

		placements, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).NotTo(HaveOccurred())
		placed := placementFor(placements, "spoke-east").Subnets[0]
		Expect(placed.NodeSelector).To(Equal(map[string]string{"topology.kubernetes.io/zone": "zone-a"}))
	})

	It("includes sibling subnets of a present AND when cross-cluster labels are enabled", func() {
		app := testSubnet("app", "10.1.10.0/24", "Private")
		app.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "east"},
		}
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("web", "10.1.0.0/24", "Public"), app),
			testAND("green", testSubnet("web", "10.2.0.0/24", "Public")),
			testAND("red", func() v1beta1.Subnet {
				s := testSubnet("web", "10.3.0.0/24", "Public")
				s.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
					MatchLabels: map[string]string{"region": "west"},
				}
				return s
			}()),
		}
		clusters := []ClusterRef{
			testCluster("hub", true, nil),
			testCluster("spoke-east", false, map[string]string{"region": "east"}),
		}

		placements, err := DerivePlacements(ands, clusters, Options{CrossClusterLabels: true})
		Expect(err).NotTo(HaveOccurred())

		hub := placementFor(placements, "hub")
		Expect(subnetNames(hub.Subnets)).To(Equal([]string{"blue/web", "green/web"}))
		Expect(subnetNames(hub.LabelSubnets)).To(Equal([]string{"blue/app", "blue/web", "green/web"}))

		spoke := placementFor(placements, "spoke-east")
		Expect(subnetNames(spoke.Subnets)).To(Equal([]string{"blue/app", "blue/web", "green/web"}))
		Expect(subnetNames(spoke.LabelSubnets)).To(Equal([]string{"blue/app", "blue/web", "green/web"}))
	})

	It("limits labels to placed subnets when cross-cluster labels are disabled", func() {
		app := testSubnet("app", "10.1.10.0/24", "Private")
		app.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "east"},
		}
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("web", "10.1.0.0/24", "Public"), app),
		}
		clusters := []ClusterRef{
			testCluster("hub", true, nil),
			testCluster("spoke-east", false, map[string]string{"region": "east"}),
		}

		placements, err := DerivePlacements(ands, clusters, Options{CrossClusterLabels: false})
		Expect(err).NotTo(HaveOccurred())

		hub := placementFor(placements, "hub")
		Expect(subnetNames(hub.Subnets)).To(Equal([]string{"blue/web"}))
		Expect(subnetNames(hub.LabelSubnets)).To(Equal([]string{"blue/web"}))
		Expect(hub.LabelSubnets).To(Equal(hub.Subnets))
	})

	It("sorts clusters by name and subnets by (and, subnet)", func() {
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("zeta", testSubnet("web", "10.9.0.0/24", "Public")),
			testAND("alpha",
				testSubnet("web", "10.3.0.0/24", "Public"),
				testSubnet("app", "10.2.0.0/24", "Private"),
			),
		}
		clusters := []ClusterRef{
			testCluster("spoke-b", false, nil),
			testCluster("hub", true, nil),
			testCluster("spoke-a", false, nil),
		}

		placements, err := DerivePlacements(ands, clusters, Options{CrossClusterLabels: true})
		Expect(err).NotTo(HaveOccurred())

		clusterNames := make([]string, len(placements))
		for i, p := range placements {
			clusterNames[i] = p.Cluster.Name
		}
		Expect(clusterNames).To(Equal([]string{"hub", "spoke-a", "spoke-b"}))
		Expect(subnetNames(placements[0].Subnets)).To(Equal([]string{"alpha/app", "alpha/web", "zeta/web"}))
		Expect(subnetNames(placements[0].LabelSubnets)).To(Equal([]string{"alpha/app", "alpha/web", "zeta/web"}))
	})

	It("defaults an empty subnet type to Private", func() {
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("app", "10.1.10.0/24", "")),
		}
		clusters := []ClusterRef{testCluster("hub", true, nil)}

		placements, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).NotTo(HaveOccurred())
		Expect(placements[0].Subnets[0].Type).To(Equal("Private"))
		Expect(SubnetLabel(placements[0].Subnets[0])).To(Equal("PLEXUS:blue:app:Private"))
	})
})

var _ = Describe("DerivePlacements validation", func() {
	clusters := []ClusterRef{testCluster("hub", true, nil)}

	It("rejects unparseable CIDRs", func() {
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("web", "not-a-cidr", "Public")),
		}
		_, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).To(MatchError(ContainSubstring("invalid CIDR")))
	})

	It("rejects CIDRs that are not masked networks", func() {
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("web", "10.1.0.5/24", "Public")),
		}
		_, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).To(MatchError(ContainSubstring("masked network")))
	})

	It("rejects overlapping CIDRs on the same cluster", func() {
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue",
				testSubnet("web", "10.1.0.0/24", "Public"),
				testSubnet("app", "10.1.0.128/25", "Private"),
			),
		}
		_, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).To(MatchError(ContainSubstring("overlapping CIDRs")))
	})

	It("allows overlapping CIDRs on different clusters when cross-cluster labels are disabled", func() {
		web := testSubnet("web", "10.1.0.0/24", "Public")
		web.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "east"},
		}
		app := testSubnet("app", "10.1.0.0/24", "Private")
		app.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "west"},
		}
		ands := []v1beta1.AdministrativeNetworkDomain{testAND("blue", web, app)}
		manyClusters := []ClusterRef{
			testCluster("east", false, map[string]string{"region": "east"}),
			testCluster("west", false, map[string]string{"region": "west"}),
		}

		placements, err := DerivePlacements(ands, manyClusters, Options{CrossClusterLabels: false})
		Expect(err).NotTo(HaveOccurred())
		Expect(placementFor(placements, "east").Subnets).To(HaveLen(1))
		Expect(placementFor(placements, "west").Subnets).To(HaveLen(1))
	})

	It("rejects overlapping CIDRs among rendered cross-cluster labels", func() {
		web := testSubnet("web", "10.1.0.0/24", "Public")
		web.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "east"},
		}
		app := testSubnet("app", "10.1.0.0/24", "Private")
		app.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "west"},
		}
		ands := []v1beta1.AdministrativeNetworkDomain{testAND("blue", web, app)}
		manyClusters := []ClusterRef{
			testCluster("east", false, map[string]string{"region": "east"}),
			testCluster("west", false, map[string]string{"region": "west"}),
		}

		// Both subnets belong to blue, which is present on each cluster, so
		// CrossClusterLabels renders the same CIDR twice on every cluster under
		// two different names.
		_, err := DerivePlacements(ands, manyClusters, Options{CrossClusterLabels: true})
		Expect(err).To(MatchError(ContainSubstring("overlapping CIDRs")))
	})

	It("rejects duplicate (and, subnet) entries on a cluster", func() {
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("web", "10.1.0.0/24", "Public")),
			testAND("blue", testSubnet("web", "10.1.0.0/24", "Public")),
		}
		_, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).To(MatchError(ContainSubstring("duplicate")))
	})

	It("rejects duplicate cluster names", func() {
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("web", "10.1.0.0/24", "Public")),
		}
		_, err := DerivePlacements(ands, []ClusterRef{
			testCluster("hub", true, nil),
			testCluster("hub", true, nil),
		}, Options{})
		Expect(err).To(MatchError(ContainSubstring("duplicate cluster name")))
	})

	It("rejects an invalid cluster selector", func() {
		subnet := testSubnet("web", "10.1.0.0/24", "Public")
		subnet.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchExpressions: []metav1.LabelSelectorRequirement{{
				Key:      "region",
				Operator: "Bogus",
			}},
		}
		ands := []v1beta1.AdministrativeNetworkDomain{testAND("blue", subnet)}
		_, err := DerivePlacements(ands, clusters, Options{})
		Expect(err).To(MatchError(ContainSubstring("cluster selector")))
	})
})

var _ = Describe("SubnetLabel", func() {
	It("formats PLEXUS:<and>:<subnet>:<type>", func() {
		Expect(SubnetLabel(PlacedSubnet{
			NetworkDomain: "blue",
			Subnet:        "web",
			Type:          "Public",
		})).To(Equal("PLEXUS:blue:web:Public"))
	})
})
