package observability

import (
	"os"
	"path/filepath"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/yaml"

	v1beta1 "github.com/ovn-kubernetes/plexus/api/administrativenetworkdomain/v1beta1"
)

func asMap(value any) map[string]any {
	m, ok := value.(map[string]any)
	Expect(ok).To(BeTrue(), "expected map[string]any, got %T", value)
	return m
}

func asSlice(value any) []any {
	s, ok := value.([]any)
	Expect(ok).To(BeTrue(), "expected []any, got %T", value)
	return s
}

func testPlacement() Placement {
	return Placement{
		Cluster: ClusterRef{Name: "plexus-spoke-1", Labels: map[string]string{"region": "east"}},
		LabelSubnets: []PlacedSubnet{
			{
				NetworkDomain: "green",
				Subnet:        "web",
				Type:          "Public",
				Namespace:     "green-web",
				CIDRs:         []string{"10.2.0.0/24"},
			},
			{
				NetworkDomain: "blue",
				Subnet:        "web",
				Type:          "Public",
				Namespace:     "blue-web",
				CIDRs:         []string{"10.1.0.0/24"},
			},
			{
				NetworkDomain: "blue",
				Subnet:        "app",
				Type:          "Private",
				Namespace:     "blue-app",
				CIDRs:         []string{"10.1.10.0/24", "fd00:1::/64"},
			},
		},
	}
}

var _ = Describe("RenderFlowCollector", func() {
	It("renders the documented FlowCollector fields", func() {
		obj, err := RenderFlowCollector(testPlacement(), RenderOptions{
			NetObservNamespace: "netobserv",
			LokiURL:            "http://loki.plexus-system.svc:3100",
			Sampling:           0,
		})
		Expect(err).NotTo(HaveOccurred())

		Expect(obj["apiVersion"]).To(Equal("flows.netobserv.io/v1beta2"))
		Expect(obj["kind"]).To(Equal("FlowCollector"))

		metadata := asMap(obj["metadata"])
		Expect(metadata["name"]).To(Equal("cluster"))
		annotations := asMap(metadata["annotations"])
		Expect(annotations).To(HaveKeyWithValue("plexus.io/rendered-by", "plexus"))
		Expect(annotations).To(HaveKeyWithValue("plexus.io/network-domain", "blue,green"))

		spec := asMap(obj["spec"])
		Expect(spec["namespace"]).To(Equal("netobserv"))

		processor := asMap(spec["processor"])
		Expect(asMap(processor["service"])["tlsType"]).To(Equal("Auto-mTLS"))
		Expect(processor["multiClusterDeployment"]).To(Equal(true))
		Expect(processor["clusterName"]).To(Equal("plexus-spoke-1"))
		Expect(processor["addZone"]).To(Equal(true))
		Expect(processor["bgpEnrichment"]).To(Equal(true))

		customLabels := asSlice(asMap(processor["subnetLabels"])["customLabels"])
		Expect(customLabels).To(HaveLen(3))
		// Sorted by label name: blue/app, blue/web, green/web.
		Expect(asMap(customLabels[0])["name"]).To(Equal("PLEXUS:blue:app:Private"))
		Expect(asSlice(asMap(customLabels[0])["cidrs"])).To(Equal([]any{"10.1.10.0/24", "fd00:1::/64"}))
		Expect(asMap(customLabels[1])["name"]).To(Equal("PLEXUS:blue:web:Public"))
		Expect(asSlice(asMap(customLabels[1])["cidrs"])).To(Equal([]any{"10.1.0.0/24"}))
		Expect(asMap(customLabels[2])["name"]).To(Equal("PLEXUS:green:web:Public"))

		agent := asMap(spec["agent"])
		ebpf := asMap(agent["ebpf"])
		Expect(asSlice(ebpf["features"])).To(Equal([]any{"UDNMapping", "SecondaryNetworks", "NetworkEvents"}))
		// Sampling zero must render the default of 1.
		Expect(ebpf["sampling"]).To(Equal(1))

		loki := asMap(spec["loki"])
		Expect(loki["mode"]).To(Equal("Manual"))
		manual := asMap(loki["manual"])
		Expect(manual["ingesterUrl"]).To(Equal("http://loki.plexus-system.svc:3100"))
		Expect(manual["querierUrl"]).To(Equal("http://loki.plexus-system.svc:3100"))
	})

	It("honors an explicit sampling value and keeps a deterministic feature order", func() {
		obj, err := RenderFlowCollector(testPlacement(), RenderOptions{
			NetObservNamespace: "netobserv",
			LokiURL:            "http://loki:3100",
			Sampling:           100,
		})
		Expect(err).NotTo(HaveOccurred())

		ebpf := asMap(asMap(asMap(obj["spec"])["agent"])["ebpf"])
		Expect(ebpf["sampling"]).To(Equal(100))
		Expect(asSlice(ebpf["features"])).To(Equal([]any{"UDNMapping", "SecondaryNetworks", "NetworkEvents"}))
	})

	It("sorts custom labels by name regardless of placement order", func() {
		p := testPlacement()
		p.LabelSubnets = []PlacedSubnet{
			p.LabelSubnets[2], // blue/app
			p.LabelSubnets[0], // green/web
			p.LabelSubnets[1], // blue/web
		}
		obj, err := RenderFlowCollector(p, RenderOptions{
			NetObservNamespace: "netobserv",
			LokiURL:            "http://loki:3100",
		})
		Expect(err).NotTo(HaveOccurred())

		customLabels := asSlice(asMap(asMap(asMap(obj["spec"])["processor"])["subnetLabels"])["customLabels"])
		names := make([]any, len(customLabels))
		for i, label := range customLabels {
			names[i] = asMap(label)["name"]
		}
		Expect(names).To(Equal([]any{
			"PLEXUS:blue:app:Private",
			"PLEXUS:blue:web:Public",
			"PLEXUS:green:web:Public",
		}))
	})

	It("labels placed subnets when LabelSubnets is unset", func() {
		p := Placement{
			Cluster: ClusterRef{Name: "hub", IsHub: true},
			Subnets: []PlacedSubnet{{
				NetworkDomain: "blue",
				Subnet:        "web",
				Type:          "Public",
				Namespace:     "blue-web",
				CIDRs:         []string{"10.1.0.0/24"},
			}},
		}
		obj, err := RenderFlowCollector(p, RenderOptions{
			NetObservNamespace: "netobserv",
			LokiURL:            "http://loki:3100",
		})
		Expect(err).NotTo(HaveOccurred())

		customLabels := asSlice(asMap(asMap(asMap(obj["spec"])["processor"])["subnetLabels"])["customLabels"])
		Expect(customLabels).To(HaveLen(1))
		Expect(asMap(customLabels[0])["name"]).To(Equal("PLEXUS:blue:web:Public"))
	})

	It("rejects an empty Loki URL", func() {
		_, err := RenderFlowCollector(testPlacement(), RenderOptions{NetObservNamespace: "netobserv"})
		Expect(err).To(MatchError(ContainSubstring("loki URL")))
	})
})

var _ = Describe("FlowCollector golden files", func() {
	fixture := func() ([]Placement, RenderOptions) {
		app := testSubnet("app", "10.1.10.0/24", "Private")
		app.AvailabilityZone.ClusterSelector = metav1.LabelSelector{
			MatchLabels: map[string]string{"region": "east"},
		}
		app.AvailabilityZone.NodeSelector = map[string]string{
			"topology.kubernetes.io/zone": "zone-a",
		}
		ands := []v1beta1.AdministrativeNetworkDomain{
			testAND("blue", testSubnet("web", "10.1.0.0/24", "Public"), app),
			testAND("green", testSubnet("web", "10.2.0.0/24", "Public")),
		}
		clusters := []ClusterRef{
			testCluster("hub", true, nil),
			testCluster("plexus-spoke-1", false, map[string]string{"region": "east"}),
		}

		placements, err := DerivePlacements(ands, clusters, Options{CrossClusterLabels: true})
		Expect(err).NotTo(HaveOccurred())
		return placements, RenderOptions{
			NetObservNamespace: "netobserv",
			LokiURL:            "http://loki.plexus-system.svc:3100",
			Sampling:           1,
		}
	}

	It("matches the hub and spoke golden manifests", func() {
		placements, opts := fixture()
		golden := map[string]string{
			"hub":            "flowcollector-hub.yaml",
			"plexus-spoke-1": "flowcollector-plexus-spoke-1.yaml",
		}

		for cluster, filename := range golden {
			p := placementFor(placements, cluster)
			obj, err := RenderFlowCollector(p, opts)
			Expect(err).NotTo(HaveOccurred())

			data, err := yaml.Marshal(obj)
			Expect(err).NotTo(HaveOccurred())

			path := filepath.Join("testdata", filename)
			if os.Getenv("UPDATE_GOLDEN") == "1" {
				Expect(os.WriteFile(path, data, 0o644)).To(Succeed())
			}

			expected, err := os.ReadFile(path)
			Expect(err).NotTo(HaveOccurred(), "golden file %s is missing; run UPDATE_GOLDEN=1 go test ./internal/observability", path)
			Expect(string(data)).To(Equal(string(expected)), "golden file %s is stale; run UPDATE_GOLDEN=1 go test ./internal/observability", path)
		}
	})
})
