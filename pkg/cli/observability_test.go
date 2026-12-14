package cli

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	"github.com/spf13/cobra"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/yaml"

	v1beta1 "github.com/ovn-kubernetes/plexus/api/administrativenetworkdomain/v1beta1"
	"github.com/ovn-kubernetes/plexus/internal/observability"
)

func testObsSubnet(name, cidr, subnetType string) v1beta1.Subnet {
	return v1beta1.Subnet{
		Name:  name,
		CIDRs: []v1beta1.CIDR{v1beta1.CIDR(cidr)},
		Type:  v1beta1.SubnetType(subnetType),
	}
}

func testObsClusterSecret(name, namespace, region string) *corev1.Secret {
	return &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name:      name,
			Namespace: namespace,
			Labels: map[string]string{
				"plexus.io/cluster": "true",
				"region":            region,
			},
		},
	}
}

func runObservabilityRender(clientFn ClientFactory, args ...string) (string, error) {
	cmd := newObservabilityCommand(clientFn)
	var buf bytes.Buffer
	cmd.SetOut(&buf)
	cmd.SetArgs(append([]string{"render"}, args...))
	err := cmd.Execute()
	return buf.String(), err
}

func readFlowCollector(path string) map[string]any {
	data, err := os.ReadFile(path)
	Expect(err).NotTo(HaveOccurred())
	var obj map[string]any
	Expect(yaml.Unmarshal(data, &obj)).To(Succeed())
	return obj
}

func flowCollectorClusterName(obj map[string]any) string {
	processor, ok := obj["spec"].(map[string]any)["processor"].(map[string]any)
	Expect(ok).To(BeTrue())
	return processor["clusterName"].(string)
}

var _ = Describe("root.go observability registration", func() {
	It("registers the observability command with a render subcommand", func() {
		cmd := NewRootCommand(fakeClientFn())
		var observabilityCmd *cobra.Command
		for _, c := range cmd.Commands() {
			if c.Name() == "observability" {
				observabilityCmd = c
			}
		}
		Expect(observabilityCmd).NotTo(BeNil(), "observability command is not registered")

		names := map[string]bool{}
		for _, c := range observabilityCmd.Commands() {
			names[c.Name()] = true
		}
		Expect(names).To(HaveKey("render"))
	})
})

var _ = Describe("observability render command", func() {
	It("renders two clusters and writes parseable artifacts", func() {
		dir := GinkgoT().TempDir()
		and := testAND("blue",
			testObsSubnet("web", "10.1.0.0/24", "Public"),
			testObsSubnet("app", "10.1.10.0/24", "Private"),
		)
		clientFn := fakeClientFn(and,
			testObsClusterSecret("spoke-1", "plexus-system", "east"),
		)

		out, err := runObservabilityRender(clientFn,
			"--loki-url", "http://loki.example:31000",
			"--out-dir", dir)
		Expect(err).NotTo(HaveOccurred())
		Expect(out).To(ContainSubstring(dir))

		hub := readFlowCollector(filepath.Join(dir, "flowcollector-hub.yaml"))
		Expect(hub["apiVersion"]).To(Equal("flows.netobserv.io/v1beta2"))
		Expect(hub["kind"]).To(Equal("FlowCollector"))
		Expect(hub["metadata"].(map[string]any)["name"]).To(Equal("cluster"))
		Expect(flowCollectorClusterName(hub)).To(Equal("hub"))

		spoke := readFlowCollector(filepath.Join(dir, "flowcollector-spoke-1.yaml"))
		Expect(flowCollectorClusterName(spoke)).To(Equal("spoke-1"))

		for _, filename := range []string{
			"flowcollector-hub.yaml",
			"flowcollector-spoke-1.yaml",
			"placement.json",
			"grafana-dashboard.json",
		} {
			info, err := os.Stat(filepath.Join(dir, filename))
			Expect(err).NotTo(HaveOccurred(), filename)
			Expect(info.Mode().Perm()).To(Equal(os.FileMode(0o644)), filename)
		}

		placementData, err := os.ReadFile(filepath.Join(dir, "placement.json"))
		Expect(err).NotTo(HaveOccurred())
		var placements []observability.Placement
		Expect(json.Unmarshal(placementData, &placements)).To(Succeed())
		Expect(placements).To(HaveLen(2))
		Expect(placements[0].Cluster.Name).To(Equal("hub"))
		Expect(placements[1].Cluster.Name).To(Equal("spoke-1"))
		for _, placement := range placements {
			Expect(placement.Subnets).To(HaveLen(2))
		}

		dashboard, err := os.ReadFile(filepath.Join(dir, "grafana-dashboard.json"))
		Expect(err).NotTo(HaveOccurred())
		Expect(json.Valid(dashboard)).To(BeTrue())
		Expect(dashboard).To(Equal(observability.DashboardJSON()))
	})

	It("filters to the requested ANDs", func() {
		dir := GinkgoT().TempDir()
		blue := testAND("blue", testObsSubnet("web", "10.1.0.0/24", "Public"))
		green := testAND("green", testObsSubnet("web", "10.2.0.0/24", "Public"))
		clientFn := fakeClientFn(blue, green,
			testObsClusterSecret("spoke-1", "plexus-system", "east"),
		)

		_, err := runObservabilityRender(clientFn,
			"--loki-url", "http://loki.example:31000",
			"--and", "blue",
			"--out-dir", dir)
		Expect(err).NotTo(HaveOccurred())

		hub := readFlowCollector(filepath.Join(dir, "flowcollector-hub.yaml"))
		annotations := hub["metadata"].(map[string]any)["annotations"].(map[string]any)
		Expect(annotations["plexus.io/network-domain"]).To(Equal("blue"))

		placementData, err := os.ReadFile(filepath.Join(dir, "placement.json"))
		Expect(err).NotTo(HaveOccurred())
		var placements []observability.Placement
		Expect(json.Unmarshal(placementData, &placements)).To(Succeed())
		for _, placement := range placements {
			for _, subnet := range placement.LabelSubnets {
				Expect(subnet.NetworkDomain).To(Equal("blue"))
			}
		}
	})

	It("returns an error for a missing AND", func() {
		and := testAND("blue", testObsSubnet("web", "10.1.0.0/24", "Public"))
		_, err := runObservabilityRender(fakeClientFn(and),
			"--loki-url", "http://loki.example:31000",
			"--and", "missing",
			"--out-dir", GinkgoT().TempDir())
		Expect(err).To(MatchError(ContainSubstring(`AND "missing" not found`)))
	})

	It("returns an error when there are no ANDs", func() {
		_, err := runObservabilityRender(fakeClientFn(),
			"--loki-url", "http://loki.example:31000",
			"--out-dir", GinkgoT().TempDir())
		Expect(err).To(MatchError(ContainSubstring("no AdministrativeNetworkDomains")))
	})

	It("returns an error for an empty Loki URL without touching the client", func() {
		_, err := runObservabilityRender(errClientFn("should not be called"),
			"--out-dir", GinkgoT().TempDir())
		Expect(err).To(MatchError(ContainSubstring("--loki-url is required")))
	})

	It("returns an error for overlapping CIDRs", func() {
		and := testAND("blue",
			testObsSubnet("web", "10.1.0.0/24", "Public"),
			testObsSubnet("app", "10.1.0.128/25", "Private"),
		)
		_, err := runObservabilityRender(fakeClientFn(and),
			"--loki-url", "http://loki.example:31000",
			"--out-dir", GinkgoT().TempDir())
		Expect(err).To(MatchError(ContainSubstring("overlapping CIDRs")))
	})

	It("is deterministic across two runs", func() {
		newClient := func() ClientFactory {
			and := testAND("blue",
				testObsSubnet("web", "10.1.0.0/24", "Public"),
				testObsSubnet("app", "10.1.10.0/24", "Private"),
			)
			return fakeClientFn(and, testObsClusterSecret("spoke-1", "plexus-system", "east"))
		}

		first := GinkgoT().TempDir()
		second := GinkgoT().TempDir()
		_, err := runObservabilityRender(newClient(),
			"--loki-url", "http://loki.example:31000", "--out-dir", first)
		Expect(err).NotTo(HaveOccurred())
		_, err = runObservabilityRender(newClient(),
			"--loki-url", "http://loki.example:31000", "--out-dir", second)
		Expect(err).NotTo(HaveOccurred())

		for _, filename := range []string{
			"flowcollector-hub.yaml",
			"flowcollector-spoke-1.yaml",
			"placement.json",
			"grafana-dashboard.json",
		} {
			a, err := os.ReadFile(filepath.Join(first, filename))
			Expect(err).NotTo(HaveOccurred())
			b, err := os.ReadFile(filepath.Join(second, filename))
			Expect(err).NotTo(HaveOccurred())
			Expect(a).To(Equal(b), "%s differs between runs", filename)
		}
	})
})
