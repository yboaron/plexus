package observability

import (
	"context"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"

	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/runtime"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
)

func testInventoryClient(objects ...client.Object) client.Client {
	scheme := runtime.NewScheme()
	Expect(corev1.AddToScheme(scheme)).To(Succeed())
	return fake.NewClientBuilder().WithScheme(scheme).WithObjects(objects...).Build()
}

func testClusterSecret(name, namespace string, labels map[string]string) *corev1.Secret {
	return &corev1.Secret{
		ObjectMeta: metav1.ObjectMeta{
			Name:      name,
			Namespace: namespace,
			Labels:    labels,
		},
	}
}

var _ = Describe("LoadClusterInventory", func() {
	It("lists labeled Secrets and appends the hub", func() {
		c := testInventoryClient(
			testClusterSecret("spoke-1", "plexus-system", map[string]string{
				"plexus.io/cluster": "true",
				"region":            "east",
			}),
			testClusterSecret("not-a-cluster", "plexus-system", map[string]string{
				"region": "west",
			}),
		)

		clusters, err := LoadClusterInventory(context.Background(), c, "plexus-system",
			map[string]string{"region": "hub"})
		Expect(err).NotTo(HaveOccurred())
		Expect(clusters).To(HaveLen(2))
		Expect(clusters[0].Name).To(Equal("hub"))
		Expect(clusters[0].IsHub).To(BeTrue())
		Expect(clusters[0].Labels).To(Equal(map[string]string{"region": "hub"}))
		Expect(clusters[1].Name).To(Equal("spoke-1"))
		Expect(clusters[1].IsHub).To(BeFalse())
		// The inventory label is not cluster metadata.
		Expect(clusters[1].Labels).To(Equal(map[string]string{"region": "east"}))
	})

	It("scopes discovery to the requested namespace", func() {
		c := testInventoryClient(
			testClusterSecret("spoke-in", "plexus-system", map[string]string{"plexus.io/cluster": "true"}),
			testClusterSecret("spoke-out", "other", map[string]string{"plexus.io/cluster": "true"}),
		)

		clusters, err := LoadClusterInventory(context.Background(), c, "plexus-system", nil)
		Expect(err).NotTo(HaveOccurred())
		names := []string{clusters[0].Name, clusters[1].Name}
		Expect(names).To(Equal([]string{"hub", "spoke-in"}))
	})

	It("does not let a Secret named hub replace the hub", func() {
		c := testInventoryClient(
			testClusterSecret("hub", "plexus-system", map[string]string{
				"plexus.io/cluster": "true",
				"region":            "spoofed",
			}),
		)

		clusters, err := LoadClusterInventory(context.Background(), c, "plexus-system",
			map[string]string{"region": "real"})
		Expect(err).NotTo(HaveOccurred())
		Expect(clusters).To(HaveLen(1))
		Expect(clusters[0].IsHub).To(BeTrue())
		Expect(clusters[0].Labels).To(Equal(map[string]string{"region": "real"}))
	})

	It("returns an error when listing Secrets fails", func() {
		// An empty scheme cannot list corev1.Secrets.
		c := fake.NewClientBuilder().WithScheme(runtime.NewScheme()).Build()
		_, err := LoadClusterInventory(context.Background(), c, "plexus-system", nil)
		Expect(err).To(MatchError(ContainSubstring("listing cluster secrets")))
	})
})
