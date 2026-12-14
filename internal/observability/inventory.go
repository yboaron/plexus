package observability

import (
	"context"
	"fmt"
	"sort"

	corev1 "k8s.io/api/core/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

const (
	// clusterInventoryLabel marks Secrets that describe a spoke cluster.
	clusterInventoryLabel = "plexus.io/cluster"

	// hubClusterName is the well-known name of the management cluster.
	hubClusterName = "hub"
)

// LoadClusterInventory lists Secrets labeled plexus.io/cluster=true in the
// given namespace, converts each into a ClusterRef, and appends the hub.
//
// The inventory label itself is not cluster metadata; it is stripped from the
// returned labels, matching multicluster.SecretInventory behavior. A Secret
// named "hub" is ignored because the hub is always present. An empty namespace
// lists across all namespaces.
func LoadClusterInventory(ctx context.Context, c client.Client, namespace string, hubLabels map[string]string) ([]ClusterRef, error) {
	var secrets corev1.SecretList
	listOpts := []client.ListOption{
		client.MatchingLabels{clusterInventoryLabel: "true"},
	}
	if namespace != "" {
		listOpts = append(listOpts, client.InNamespace(namespace))
	}
	if err := c.List(ctx, &secrets, listOpts...); err != nil {
		return nil, fmt.Errorf("listing cluster secrets in namespace %q: %w", namespace, err)
	}

	clusters := make([]ClusterRef, 0, len(secrets.Items)+1)
	clusters = append(clusters, ClusterRef{
		Name:   hubClusterName,
		IsHub:  true,
		Labels: copyLabels(hubLabels),
	})

	for i := range secrets.Items {
		secret := &secrets.Items[i]
		if secret.Name == hubClusterName {
			continue
		}
		clusters = append(clusters, ClusterRef{
			Name:   secret.Name,
			Labels: secretClusterLabels(secret.Labels),
		})
	}

	sort.SliceStable(clusters, func(i, j int) bool {
		return clusters[i].Name < clusters[j].Name
	})

	return clusters, nil
}

func secretClusterLabels(labels map[string]string) map[string]string {
	result := make(map[string]string, len(labels))
	for k, v := range labels {
		if k == clusterInventoryLabel {
			continue
		}
		result[k] = v
	}
	return result
}

func copyLabels(labels map[string]string) map[string]string {
	if labels == nil {
		return nil
	}
	result := make(map[string]string, len(labels))
	for k, v := range labels {
		result[k] = v
	}
	return result
}
