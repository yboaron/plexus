package ovnkubernetes

import (
	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	andv1beta1 "github.com/ovn-kubernetes/plexus/api/administrativenetworkdomain/v1beta1"
)

var _ = Describe("subnet.go", func() {
	Describe("namespaceName", func() {
		It("returns <and>-<subnet>", func() {
			Expect(namespaceName(testAND("prod"), testSubnet("web", "10.0.1.0/24", andv1beta1.SubnetTypePublic))).
				To(Equal("prod-web"))
		})
	})

	// The label set is identical for every subnet type apart from
	// labelSubnetType, so the table doubles as a guard: a new SubnetType
	// that needs different labels will have to touch this test.
	DescribeTable("desiredLabels sets plexus and primary-UDN labels",
		func(subnetType andv1beta1.SubnetType) {
			and := testAND("prod")
			subnet := testSubnet("web", "10.0.1.0/24", subnetType)
			Expect(desiredLabels(and, subnet)).To(Equal(map[string]string{
				labelNetworkDomain: "prod",
				labelSubnet:        "web",
				labelSubnetType:    string(subnetType),
				labelAppManagedBy:  "plexus",
				labelPrimaryUDN:    "",
			}))
		},
		Entry("Public", andv1beta1.SubnetTypePublic),
		Entry("Private", andv1beta1.SubnetTypePrivate),
		Entry("Isolated", andv1beta1.SubnetTypeIsolated),
		Entry("VPNOnly", andv1beta1.SubnetTypeVPNOnly),
	)

	Describe("nodeSelectorAnnotationValue", func() {
		It("returns empty when no AZ or node selector is set", func() {
			Expect(nodeSelectorAnnotationValue(testSubnet("web", "10.0.1.0/24", andv1beta1.SubnetTypePublic))).To(BeEmpty())
		})

		It("joins node-selector pairs in sorted key order", func() {
			subnet := testSubnet("web", "10.0.1.0/24", andv1beta1.SubnetTypePublic)
			subnet.AvailabilityZone = andv1beta1.AvailabilityZone{
				NodeSelector: map[string]string{
					"topology.kubernetes.io/zone": "rack-a",
					"node-role":                   "worker",
				},
			}
			Expect(nodeSelectorAnnotationValue(subnet)).To(Equal("node-role=worker,topology.kubernetes.io/zone=rack-a"))
		})
	})

	Describe("desiredAnnotations", func() {
		It("omits the node-selector annotation when unset", func() {
			Expect(desiredAnnotations(testSubnet("web", "10.0.1.0/24", andv1beta1.SubnetTypePublic))).To(BeEmpty())
		})

		It("sets the node-selector annotation when an AZ node selector is present", func() {
			subnet := testSubnet("web", "10.0.1.0/24", andv1beta1.SubnetTypePublic)
			subnet.AvailabilityZone = andv1beta1.AvailabilityZone{
				NodeSelector: map[string]string{"topology.kubernetes.io/zone": "rack-a"},
			}
			Expect(desiredAnnotations(subnet)).To(HaveKeyWithValue(annotationNodeSelector, "topology.kubernetes.io/zone=rack-a"))
		})
	})
})

var _ = DescribeTable("isPlexusSubnetResource",
	func(labels map[string]string, andName, subnetName string, want bool) {
		Expect(isPlexusSubnetResource(labels, andName, subnetName)).To(Equal(want))
	},
	Entry("matching identity labels with standard ownership",
		map[string]string{
			labelNetworkDomain: "prod",
			labelSubnet:        "web",
			labelAppManagedBy:  managedByPlexus,
		}, "prod", "web", true),
	Entry("identity labels without ownership",
		map[string]string{labelNetworkDomain: "prod", labelSubnet: "web"}, "prod", "web", false),
	Entry("conflicting ownership",
		map[string]string{
			labelNetworkDomain: "prod",
			labelSubnet:        "web",
			labelAppManagedBy:  "other",
		}, "prod", "web", false),
	Entry("domain mismatch",
		map[string]string{
			labelNetworkDomain: "prod",
			labelSubnet:        "web",
			labelAppManagedBy:  managedByPlexus,
		}, "other", "web", false),
	Entry("subnet mismatch",
		map[string]string{
			labelNetworkDomain: "prod",
			labelSubnet:        "web",
			labelAppManagedBy:  managedByPlexus,
		}, "prod", "db", false),
	Entry("cross-AND name collision",
		map[string]string{
			labelNetworkDomain: "p",
			labelSubnet:        "b-c",
			labelAppManagedBy:  managedByPlexus,
		}, "p-b", "c", false),
	Entry("partial identity can be repaired",
		map[string]string{
			labelNetworkDomain: "prod",
			labelAppManagedBy:  managedByPlexus,
		}, "prod", "web", true),
	Entry("partial subnet identity can be repaired",
		map[string]string{
			labelSubnet:       "web",
			labelAppManagedBy: managedByPlexus,
		}, "prod", "web", true),
	Entry("partial identity mismatch is rejected",
		map[string]string{
			labelNetworkDomain: "other",
			labelAppManagedBy:  managedByPlexus,
		}, "prod", "web", false),
	Entry("managed-by only is not ownership proof",
		map[string]string{labelAppManagedBy: managedByPlexus}, "prod", "web", false),
	Entry("no labels",
		nil, "prod", "web", false),
)

var _ = DescribeTable("isManagedByPlexus",
	func(labels map[string]string, want bool) {
		Expect(isManagedByPlexus(labels)).To(Equal(want))
	},
	Entry("nil", nil, false),
	Entry("standard", map[string]string{labelAppManagedBy: managedByPlexus}, true),
	Entry("standard other", map[string]string{labelAppManagedBy: "other"}, false),
	Entry("legacy label alone is not ownership", map[string]string{"plexus.io/managed-by": managedByPlexus}, false),
)
