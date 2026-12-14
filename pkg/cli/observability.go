package cli

import (
	"context"
	"encoding/json"
	"fmt"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/spf13/cobra"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/yaml"

	v1beta1 "github.com/ovn-kubernetes/plexus/api/administrativenetworkdomain/v1beta1"
	"github.com/ovn-kubernetes/plexus/internal/observability"
)

const (
	defaultInventoryNamespace  = "plexus-system"
	defaultNetObservNamespace  = "netobserv"
	defaultObservabilityOutDir = "./out/observability"
)

func newObservabilityCommand(clientFn ClientFactory) *cobra.Command {
	cmd := &cobra.Command{
		Use:   "observability",
		Short: "Render NetObserv observability manifests",
		Long: `Render per-cluster NetObserv FlowCollectors and a Grafana dashboard
from the AdministrativeNetworkDomains and the Plexus cluster inventory.`,
	}

	cmd.AddCommand(newObservabilityRenderCommand(clientFn))
	return cmd
}

func newObservabilityRenderCommand(clientFn ClientFactory) *cobra.Command {
	var (
		andNames           []string
		inventoryNamespace string
		netobservNamespace string
		lokiURL            string
		sampling           int
		crossClusterLabels bool
		hubLabels          []string
		outDir             string
	)

	cmd := &cobra.Command{
		Use:   "render",
		Short: "Render FlowCollector, placement, and dashboard artifacts",
		Long: `Read AdministrativeNetworkDomains and cluster Secrets from the hub,
derive per-cluster subnet placement, and write one FlowCollector manifest per
cluster plus placement.json and grafana-dashboard.json.

The output directory is created if it does not exist.`,
		Args:         cobra.NoArgs,
		SilenceUsage: true,
		RunE: func(cmd *cobra.Command, _ []string) error {
			if strings.TrimSpace(lokiURL) == "" {
				return fmt.Errorf("--loki-url is required")
			}

			parsedHubLabels, err := parseKeyValuePairs(hubLabels)
			if err != nil {
				return err
			}

			c, err := clientFn()
			if err != nil {
				return err
			}

			ctx := cmd.Context()
			ands, err := loadObservabilityANDs(ctx, c, andNames)
			if err != nil {
				return err
			}

			clusters, err := observability.LoadClusterInventory(ctx, c, inventoryNamespace, parsedHubLabels)
			if err != nil {
				return err
			}

			placements, err := observability.DerivePlacements(ands, clusters, observability.Options{
				CrossClusterLabels: crossClusterLabels,
			})
			if err != nil {
				return err
			}

			if err := os.MkdirAll(outDir, 0o755); err != nil {
				return fmt.Errorf("creating output directory %q: %w", outDir, err)
			}

			renderOpts := observability.RenderOptions{
				NetObservNamespace: netobservNamespace,
				LokiURL:            lokiURL,
				Sampling:           sampling,
			}
			for _, placement := range placements {
				flowCollector, err := observability.RenderFlowCollector(placement, renderOpts)
				if err != nil {
					return fmt.Errorf("rendering FlowCollector for cluster %q: %w", placement.Cluster.Name, err)
				}
				data, err := yaml.Marshal(flowCollector)
				if err != nil {
					return fmt.Errorf("marshaling FlowCollector for cluster %q: %w", placement.Cluster.Name, err)
				}
				path := filepath.Join(outDir, flowCollectorFilename(placement.Cluster.Name))
				if err := writeFileAtomic(path, data, 0o644); err != nil {
					return err
				}
			}

			placementData, err := json.MarshalIndent(placements, "", "  ")
			if err != nil {
				return fmt.Errorf("marshaling placement.json: %w", err)
			}
			placementData = append(placementData, '\n')
			if err := writeFileAtomic(filepath.Join(outDir, "placement.json"), placementData, 0o644); err != nil {
				return err
			}

			if err := writeFileAtomic(filepath.Join(outDir, "grafana-dashboard.json"),
				observability.DashboardJSON(), 0o644); err != nil {
				return err
			}

			_, err = fmt.Fprintf(cmd.OutOrStdout(),
				"rendered %d cluster placement(s) to %s\n", len(placements), outDir)
			return err
		},
	}

	cmd.Flags().StringArrayVar(&andNames, "and", nil, "AND names to render (default: all)")
	cmd.Flags().StringVar(&inventoryNamespace, "inventory-namespace", defaultInventoryNamespace,
		"namespace holding cluster Secrets")
	cmd.Flags().StringVar(&netobservNamespace, "netobserv-namespace", defaultNetObservNamespace,
		"FlowCollector/operator namespace")
	cmd.Flags().StringVar(&lokiURL, "loki-url", "", "central Loki base URL (required)")
	cmd.Flags().IntVar(&sampling, "sampling", 1, "eBPF sampling ratio")
	cmd.Flags().BoolVar(&crossClusterLabels, "cross-cluster-labels", true,
		"include sibling subnets of ANDs present on the cluster")
	cmd.Flags().StringArrayVar(&hubLabels, "hub-label", nil,
		"key=value labels for the hub in AZ matching (optional)")
	cmd.Flags().StringVar(&outDir, "out-dir", defaultObservabilityOutDir, "output directory")

	return cmd
}

func loadObservabilityANDs(ctx context.Context, c client.Client, names []string) ([]v1beta1.AdministrativeNetworkDomain, error) {
	var list v1beta1.AdministrativeNetworkDomainList
	if err := c.List(ctx, &list); err != nil {
		return nil, fmt.Errorf("listing AdministrativeNetworkDomains: %w", err)
	}

	selected := list.Items
	if len(names) > 0 {
		byName := make(map[string]v1beta1.AdministrativeNetworkDomain, len(list.Items))
		for _, and := range list.Items {
			byName[and.Name] = and
		}

		seen := make(map[string]struct{}, len(names))
		selected = make([]v1beta1.AdministrativeNetworkDomain, 0, len(names))
		for _, name := range names {
			if _, ok := seen[name]; ok {
				continue
			}
			and, ok := byName[name]
			if !ok {
				return nil, fmt.Errorf("AND %q not found", name)
			}
			seen[name] = struct{}{}
			selected = append(selected, and)
		}
	}

	if len(selected) == 0 {
		return nil, fmt.Errorf("no AdministrativeNetworkDomains found; create an AND first")
	}

	sort.SliceStable(selected, func(i, j int) bool {
		return selected[i].Name < selected[j].Name
	})
	return selected, nil
}

func flowCollectorFilename(cluster string) string {
	return "flowcollector-" + sanitizeClusterName(cluster) + ".yaml"
}

func sanitizeClusterName(name string) string {
	var b strings.Builder
	for _, r := range name {
		switch {
		case r >= 'a' && r <= 'z',
			r >= 'A' && r <= 'Z',
			r >= '0' && r <= '9',
			r == '-', r == '.', r == '_':
			b.WriteRune(r)
		default:
			b.WriteRune('-')
		}
	}
	if b.Len() == 0 {
		return "cluster"
	}
	return b.String()
}

// writeFileAtomic writes data to path via a temporary file in the same
// directory followed by a rename, so readers never observe partial content.
func writeFileAtomic(path string, data []byte, perm os.FileMode) error {
	dir := filepath.Dir(path)
	tmp, err := os.CreateTemp(dir, "."+filepath.Base(path)+".tmp-*")
	if err != nil {
		return fmt.Errorf("creating temporary file for %q: %w", path, err)
	}
	tmpName := tmp.Name()
	defer func() { _ = os.Remove(tmpName) }()

	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("writing %q: %w", path, err)
	}
	if err := tmp.Chmod(perm); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("setting permissions on %q: %w", path, err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("closing %q: %w", path, err)
	}
	if err := os.Rename(tmpName, path); err != nil {
		return fmt.Errorf("renaming temporary file to %q: %w", path, err)
	}
	return nil
}
