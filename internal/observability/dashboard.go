package observability

import _ "embed"

// dashboardJSON is the Grafana dashboard embedded at build time. The
// source of truth is contrib/netobserv/dashboard-plexus.json; keep
// internal/observability/dashboard-plexus.json byte-for-byte identical
// (make observability-dashboard).
//
//go:embed dashboard-plexus.json
var dashboardJSON []byte

// DashboardJSON returns the embedded Grafana dashboard JSON. The returned
// slice is a copy and may be modified by the caller.
func DashboardJSON() []byte {
	out := make([]byte, len(dashboardJSON))
	copy(out, dashboardJSON)
	return out
}
