package ovnkubernetes

import (
	"context"
	"fmt"
	"reflect"

	apierrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"

	rav1 "github.com/ovn-kubernetes/ovn-kubernetes/go-controller/pkg/crd/routeadvertisements/v1"
	crdtypes "github.com/ovn-kubernetes/ovn-kubernetes/go-controller/pkg/crd/types"

	v1beta1 "github.com/ovn-kubernetes/plexus/api/administrativenetworkdomain/v1beta1"
)

func raName(and *v1beta1.AdministrativeNetworkDomain) string {
	return and.Name
}

func (b *OVNKubernetesBackend) reconcileRouteAdvertisements(ctx context.Context, and *v1beta1.AdministrativeNetworkDomain, cl client.Client) error {
	hasEVPN := false
	subnets := and.Spec.Subnets
	for i := range subnets {
		if subnets[i].Type != v1beta1.SubnetTypeIsolated {
			hasEVPN = true
			break
		}
	}

	name := raName(and)

	if !hasEVPN {
		return b.deleteRouteAdvertisementsByName(ctx, name, cl)
	}

	existing := &rav1.RouteAdvertisements{}
	err := cl.Get(ctx, client.ObjectKey{Name: name}, existing)
	if apierrors.IsNotFound(err) {
		ra := b.buildRouteAdvertisements(and)
		b.log.Info("creating RouteAdvertisements", "name", name)
		if err := cl.Create(ctx, ra); err != nil {
			return fmt.Errorf("creating RouteAdvertisements %q: %w", name, err)
		}
		return nil
	}
	if err != nil {
		return fmt.Errorf("getting RouteAdvertisements %q: %w", name, err)
	}
	if !isPlexusRouteAdvertisements(existing.Labels) {
		return fmt.Errorf("RouteAdvertisements %q exists but is not managed by Plexus", name)
	}

	desired := b.buildRouteAdvertisements(and)
	needsUpdate := !reflect.DeepEqual(existing.Spec, desired.Spec)
	if existing.Labels == nil {
		existing.Labels = make(map[string]string)
	}
	for k, v := range desired.Labels {
		if existing.Labels[k] != v {
			existing.Labels[k] = v
			needsUpdate = true
		}
	}
	if !needsUpdate {
		return nil
	}

	existing.Spec = desired.Spec
	b.log.Info("updating RouteAdvertisements", "name", name)
	if err := cl.Update(ctx, existing); err != nil {
		return fmt.Errorf("updating RouteAdvertisements %q: %w", name, err)
	}

	return nil
}

func (b *OVNKubernetesBackend) buildRouteAdvertisements(and *v1beta1.AdministrativeNetworkDomain) *rav1.RouteAdvertisements {
	return &rav1.RouteAdvertisements{
		ObjectMeta: metav1.ObjectMeta{
			Name: raName(and),
			Labels: map[string]string{
				labelAppManagedBy:  managedByPlexus,
				labelNetworkDomain: and.Name,
			},
		},
		Spec: rav1.RouteAdvertisementsSpec{
			TargetVRF: "auto",
			NetworkSelectors: crdtypes.NetworkSelectors{
				{
					NetworkSelectionType: crdtypes.ClusterUserDefinedNetworks,
					ClusterUserDefinedNetworkSelector: &crdtypes.ClusterUserDefinedNetworkSelector{
						NetworkSelector: metav1.LabelSelector{
							MatchLabels: map[string]string{
								labelNetworkDomain: and.Name,
								labelAppManagedBy:  managedByPlexus,
							},
							MatchExpressions: []metav1.LabelSelectorRequirement{
								{
									Key:      labelSubnetType,
									Operator: metav1.LabelSelectorOpIn,
									Values:   []string{string(v1beta1.SubnetTypePublic), string(v1beta1.SubnetTypePrivate)},
								},
							},
						},
					},
				},
			},
			NodeSelector:             metav1.LabelSelector{},
			FRRConfigurationSelector: b.config.FRRConfigurationSelector,
			Advertisements:           []rav1.AdvertisementType{rav1.PodNetwork},
		},
	}
}

func (b *OVNKubernetesBackend) deleteRouteAdvertisements(ctx context.Context, and *v1beta1.AdministrativeNetworkDomain, cl client.Client) error {
	return b.deleteRouteAdvertisementsByName(ctx, raName(and), cl)
}

func (b *OVNKubernetesBackend) deleteRouteAdvertisementsByName(ctx context.Context, name string, cl client.Client) error {
	ra := &rav1.RouteAdvertisements{}
	err := cl.Get(ctx, client.ObjectKey{Name: name}, ra)
	if apierrors.IsNotFound(err) {
		return nil
	}
	if err != nil {
		return fmt.Errorf("getting RouteAdvertisements %q: %w", name, err)
	}
	if !isPlexusRouteAdvertisements(ra.Labels) {
		b.log.Info("skipping RouteAdvertisements deletion, not managed by Plexus", "name", name)
		return nil
	}

	if err := cl.Delete(ctx, ra, client.Preconditions{UID: &ra.UID}); err != nil && !apierrors.IsNotFound(err) {
		return fmt.Errorf("deleting RouteAdvertisements %q: %w", name, err)
	}
	return nil
}
