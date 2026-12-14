package observability

import (
	"encoding/json"
	"os"
	"path/filepath"
	"strings"

	. "github.com/onsi/ginkgo/v2"
	. "github.com/onsi/gomega"
)

type dashboardVariable struct {
	Name       string `json:"name"`
	Type       string `json:"type"`
	Query      string `json:"query"`
	Regex      string `json:"regex"`
	AllValue   string `json:"allValue"`
	IncludeAll bool   `json:"includeAll"`
	Options    []struct {
		Text  string `json:"text"`
		Value string `json:"value"`
	} `json:"options"`
}

type dashboardTarget struct {
	Expr    string `json:"expr"`
	Instant bool   `json:"instant"`
	RefID   string `json:"refId"`
}

type dashboardPanel struct {
	Title           string            `json:"title"`
	Type            string            `json:"type"`
	Datasource      map[string]any    `json:"datasource"`
	Targets         []dashboardTarget `json:"targets"`
	FieldConfig     map[string]any    `json:"fieldConfig"`
	Options         map[string]any    `json:"options"`
	Transformations []map[string]any  `json:"transformations"`
}

type dashboard struct {
	SchemaVersion int              `json:"schemaVersion"`
	Title         string           `json:"title"`
	Panels        []dashboardPanel `json:"panels"`
	Templating    struct {
		List []dashboardVariable `json:"list"`
	} `json:"templating"`
}

func parseDashboard() dashboard {
	data := DashboardJSON()
	Expect(json.Valid(data)).To(BeTrue(), "embedded dashboard is not valid JSON")

	var d dashboard
	Expect(json.Unmarshal(data, &d)).To(Succeed())
	return d
}

func findVariable(d dashboard, name string) dashboardVariable {
	for _, v := range d.Templating.List {
		if v.Name == name {
			return v
		}
	}
	Fail("dashboard variable " + name + " not found")
	return dashboardVariable{}
}

func optionTexts(v dashboardVariable) []string {
	texts := make([]string, len(v.Options))
	for i, o := range v.Options {
		texts[i] = o.Text
	}
	return texts
}

func findPanel(d dashboard, title string) dashboardPanel {
	for _, p := range d.Panels {
		if p.Title == title {
			return p
		}
	}
	Fail("dashboard panel " + title + " not found")
	return dashboardPanel{}
}

func panelExprs(p dashboardPanel) string {
	var b strings.Builder
	for _, t := range p.Targets {
		b.WriteString(t.Expr)
		b.WriteString("\n")
	}
	return b.String()
}

var _ = Describe("Grafana dashboard", func() {
	It("is valid Grafana v11 JSON with a title and schema version", func() {
		d := parseDashboard()
		Expect(d.Title).NotTo(BeEmpty())
		Expect(d.SchemaVersion).To(BeNumerically(">=", 39))
	})

	It("declares the and, cluster, and window variables", func() {
		d := parseDashboard()

		andVar := findVariable(d, "and")
		Expect(andVar.Type).To(Equal("custom"))
		Expect(optionTexts(andVar)).To(ConsistOf("All", "blue", "green", "red"))
		Expect(andVar.AllValue).To(Equal(".*"))

		clusterVar := findVariable(d, "cluster")
		Expect(clusterVar.IncludeAll).To(BeTrue())
		Expect(clusterVar.AllValue).To(Equal(".*"))
		Expect(clusterVar.Query).To(HavePrefix("query_result("),
			"cluster discovery must not assume ClusterName is a Loki stream label")
		Expect(clusterVar.Regex).NotTo(BeEmpty())

		windowVar := findVariable(d, "window")
		Expect(optionTexts(windowVar)).To(ConsistOf("5m", "15m", "1h"))
	})

	It("applies the cluster variable to every panel", func() {
		d := parseDashboard()
		for _, p := range d.Panels {
			if p.Type == "text" {
				continue
			}
			Expect(panelExprs(p)).To(ContainSubstring("${cluster:regex}"),
				"panel %q ignores the cluster variable", p.Title)
		}
	})

	It("contains the nine required panels", func() {
		d := parseDashboard()
		Expect(d.Panels).To(HaveLen(9))

		titles := make(map[string]bool, len(d.Panels))
		for _, p := range d.Panels {
			titles[p.Title] = true
		}
		for _, required := range []string{
			"Fleet Overview",
			"AND Summary",
			"Subnet Traffic and Top Talkers",
			"Connectivity Heatmap",
			"Topology (AND to subnets)",
			"Network Topology (live)",
			"Policy Violations",
			"External Egress by ASN",
			"Per-Cluster NetObserv Consoles",
		} {
			Expect(titles).To(HaveKey(required), "missing dashboard panel %q", required)
		}
	})

	It("gives every panel a datasource and at least one target", func() {
		d := parseDashboard()
		for _, p := range d.Panels {
			if p.Type == "text" {
				content, _ := p.Options["content"].(string)
				Expect(content).NotTo(BeEmpty(), "panel %q has no content", p.Title)
				continue
			}
			Expect(p.Datasource).NotTo(BeEmpty(), "panel %q has no datasource", p.Title)
			Expect(p.Datasource).To(HaveKeyWithValue("type", "loki"), "panel %q must use Loki", p.Title)
			Expect(p.Targets).NotTo(BeEmpty(), "panel %q has no targets", p.Title)
			for _, target := range p.Targets {
				Expect(target.Expr).NotTo(BeEmpty(), "panel %q has an empty target expression", p.Title)
			}
		}
	})

	It("uses flowfields.go constants and the AND/window variables in queries", func() {
		d := parseDashboard()
		var exprs string
		for _, p := range d.Panels {
			for _, target := range p.Targets {
				exprs += target.Expr + "\n"
			}
		}

		Expect(exprs).To(ContainSubstring(FieldSrcSubnetLabel))
		Expect(exprs).To(ContainSubstring(FieldDstSubnetLabel))
		Expect(exprs).To(ContainSubstring(FieldClusterName))
		Expect(exprs).To(ContainSubstring(FieldDstASN))
		Expect(exprs).To(ContainSubstring(FieldBytes))
		Expect(exprs).To(ContainSubstring(FieldPackets))
		Expect(exprs).To(ContainSubstring("${and:regex}"))
		Expect(exprs).To(ContainSubstring("$window"))
	})

	It("rolls the fleet overview up to one row per AND", func() {
		p := findPanel(parseDashboard(), "Fleet Overview")
		exprs := panelExprs(p)
		Expect(exprs).To(ContainSubstring("label_format domain="), "AND must be derived from the subnet label")
		Expect(exprs).To(ContainSubstring("sum by (domain)"), "traffic must be aggregated per AND")
		Expect(exprs).To(ContainSubstring("count by (domain)"), "subnet/cluster counts must be per AND")
		Expect(exprs).To(ContainSubstring("sum by (domain, SrcSubnetLabel)"), "subnet count must count distinct subnets")
		Expect(exprs).To(ContainSubstring("sum by (domain, K8S_ClusterName)"), "cluster count must count distinct clusters")
		Expect(exprs).To(ContainSubstring("unwrap Bytes"))
		Expect(exprs).To(ContainSubstring(`DstASN!=""`))
		Expect(p.Transformations).NotTo(BeEmpty(), "multiple per-AND queries must be joined into one table")
	})

	It("reports ingress and egress plus external egress in the AND summary", func() {
		exprs := panelExprs(findPanel(parseDashboard(), "AND Summary"))
		Expect(exprs).To(ContainSubstring("SrcSubnetLabel"), "egress must be source-side")
		Expect(exprs).To(ContainSubstring("DstSubnetLabel"), "ingress must be destination-side")
		Expect(exprs).To(ContainSubstring("unwrap Bytes"))
		Expect(exprs).To(ContainSubstring("unwrap Packets"))
		Expect(exprs).To(ContainSubstring(`DstASN!=""`), "external egress must be reported")
	})

	It("flags cross-AND and destination-side isolated violations", func() {
		exprs := panelExprs(findPanel(parseDashboard(), "Policy Violations"))
		Expect(exprs).To(ContainSubstring(`DstSubnetLabel!~"PLEXUS:(${and:regex}):.*"`),
			"violations must include cross-AND edges")
		Expect(exprs).To(ContainSubstring(`DstSubnetLabel=~"PLEXUS:(${and:regex}):.*:Isolated"`),
			"violations must include destination-side isolated edges")
		Expect(exprs).To(ContainSubstring("SrcSubnetLabel != DstSubnetLabel"))
	})

	It("classifies all four declared/observed edge states", func() {
		exprs := panelExprs(findPanel(parseDashboard(), "Connectivity Heatmap"))
		Expect(exprs).To(ContainSubstring("allowed/observed"))
		Expect(exprs).To(ContainSubstring("denied/observed"))
		Expect(exprs).To(ContainSubstring("allowed/unobserved"))
		Expect(exprs).To(ContainSubstring("denied/unobserved"))
		Expect(exprs).To(ContainSubstring("classification"))
		Expect(exprs).To(ContainSubstring("unless"),
			"unobserved states require subtracting observed sources from declared sources")
	})

	It("shows the AND to subnet topology as a table", func() {
		p := findPanel(parseDashboard(), "Topology (AND to subnets)")
		Expect(p.Type).To(Equal("table"))
		Expect(p.Targets).To(HaveLen(1))
		Expect(p.Targets[0].Instant).To(BeTrue(),
			"the topology query must be instant so the table receives one row per subnet")
		Expect(p.Targets[0].Expr).To(ContainSubstring("label_format domain="))
		Expect(p.Targets[0].Expr).To(ContainSubstring("sum by (domain, subnet, type, K8S_ClusterName)"))
		Expect(p.Targets[0].Expr).To(ContainSubstring(FieldSrcSubnetLabel))
		Expect(p.Targets[0].Expr).To(ContainSubstring("${cluster:regex}"))

		var organize map[string]any
		for _, t := range p.Transformations {
			if t["id"] == "organize" {
				organize = t
			}
		}
		Expect(organize).NotTo(BeNil(),
			"the topology table needs readable column names")

		opts, ok := organize["options"].(map[string]any)
		Expect(ok).To(BeTrue())
		rename, ok := opts["renameByName"].(map[string]any)
		Expect(ok).To(BeTrue())
		Expect(rename).To(HaveKeyWithValue("domain", "AND"))
		Expect(rename).To(HaveKeyWithValue("subnet", "Subnet"))
		Expect(rename).To(HaveKeyWithValue("type", "Type"))
		Expect(rename).To(HaveKeyWithValue("K8S_ClusterName", "Cluster"))
		Expect(rename).To(HaveKeyWithValue("Value #A", "Flows"))
	})

	It("shows the live topology image", func() {
		p := findPanel(parseDashboard(), "Network Topology (live)")
		Expect(p.Type).To(Equal("text"))
		content, ok := p.Options["content"].(string)
		Expect(ok).To(BeTrue())
		Expect(content).To(ContainSubstring("TOPOLOGY_API"))
		Expect(content).To(ContainSubstring("topology.svg"))
		Expect(content).To(ContainSubstring("and=${and}"),
			"the graph must follow the AND variable")
	})

	It("labels the AND summary stats", func() {
		p := findPanel(parseDashboard(), "AND Summary")
		var organize map[string]any
		for _, t := range p.Transformations {
			if t["id"] == "organize" {
				organize = t
			}
		}
		Expect(organize).NotTo(BeNil())
		opts, ok := organize["options"].(map[string]any)
		Expect(ok).To(BeTrue())
		rename, ok := opts["renameByName"].(map[string]any)
		Expect(ok).To(BeTrue())
		Expect(rename).To(HaveKeyWithValue("Value #A", "Egress bytes"))
		Expect(rename).To(HaveKeyWithValue("Value #G", "External egress bytes"))
	})

	It("keeps the embedded copy byte-for-byte identical to contrib/netobserv", func() {
		contribPath := filepath.Join("..", "..", "contrib", "netobserv", "dashboard-plexus.json")
		contrib, err := os.ReadFile(contribPath)
		Expect(err).NotTo(HaveOccurred())
		Expect(DashboardJSON()).To(Equal(contrib),
			"internal/observability/dashboard-plexus.json is stale; run make observability-dashboard")
	})
})
