#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Export or serve the PLEXUS topology.

Modes:
  - default: query the hub Loki and write DOT + optional SVG files.
  - --serve: run a small HTTP API used by the Grafana "Network Topology"
    panel. It serves /topology.svg, /nodes, /edges, and /healthz. The `and`
    and `window` query parameters filter the graph.

Graph layers:
  AND:<name>  --dashed-->  CLUSTER:<cluster>  --dashed-->  subnet node
  subnet node --solid-->  subnet node            (observed flows)

The AND -> cluster -> subnet layer comes from the renderer's placement.json,
so declared placement is visible even before traffic exists. Subnet nodes
carry their CIDRs from the same file.
"""

import argparse
import json
import math
import os
import re
import shutil
import subprocess
import sys
import urllib.parse
import urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


def instant_query(base_url, expr):
    params = urllib.parse.urlencode({"query": expr})
    url = f"{base_url.rstrip('/')}/loki/api/v1/query?{params}"
    with urllib.request.urlopen(url, timeout=30) as resp:
        payload = json.loads(resp.read())
    return payload.get("data", {}).get("result", [])


def quote(value):
    return '"' + value.replace("\\", "\\\\").replace('"', '\\"') + '"'


def load_placement(path):
    """Read placement.json and return the physically placed subnet entries."""
    if not path or not os.path.exists(path):
        return []
    try:
        with open(path) as placement:
            clusters = json.load(placement)
    except Exception as exc:
        print(f"warning: reading {path}: {exc}", file=sys.stderr)
        return []

    entries = []
    for cluster in clusters or []:
        cluster_name = (cluster.get("Cluster") or {}).get("Name")
        if not cluster_name:
            continue
        for subnet in cluster.get("Subnets") or []:
            domain = subnet.get("NetworkDomain")
            name = subnet.get("Subnet")
            subnet_type = subnet.get("Type") or "Private"
            cidrs = subnet.get("CIDRs") or []
            if not domain or not name:
                continue
            entries.append(
                {
                    "cluster": cluster_name,
                    "domain": domain,
                    "label": f"PLEXUS:{domain}:{name}:{subnet_type}",
                    "cidrs": cidrs,
                }
            )
    return entries


def load_vnis(path):
    """Map PLEXUS labels to EVPN VNIs read from the Plexus CUDNs."""
    if not path or not os.path.exists(path):
        return {}
    try:
        with open(path) as vnis_file:
            items = json.load(vnis_file)
    except Exception as exc:
        print(f"warning: reading {path}: {exc}", file=sys.stderr)
        return {}

    vnis = {}
    for item in items or []:
        domain = item.get("domain")
        subnet = item.get("subnet")
        subnet_type = item.get("type")
        if not domain or not subnet or not subnet_type:
            continue
        vnis[f"PLEXUS:{domain}:{subnet}:{subnet_type}"] = {
            "mac": item.get("mac"),
            "ip": item.get("ip"),
        }
    return vnis


def vni_text(node, vnis):
    info = vnis.get(node)
    if not info:
        return ""
    parts = []
    if info.get("mac"):
        parts.append(f"VNI {info['mac']}")
    if info.get("ip"):
        parts.append(f"IP-VRF {info['ip']}")
    return " / ".join(parts)


def normalize_and(value):
    if value in ("", "All", "$__all", "${and}"):
        return ".*"
    return value


def matches_and(domain, pattern):
    if pattern in ("", ".*"):
        return True
    try:
        return re.search(pattern, domain) is not None
    except re.error:
        return domain == pattern


def declared_layers(placement, and_filter):
    node_kinds = {}
    cidrs = {}
    containment = []
    seen_edges = set()

    for entry in placement:
        domain = entry["domain"]
        if not matches_and(domain, and_filter):
            continue
        and_node = f"AND:{domain}"
        cluster_node = f"CLUSTER:{entry['cluster']}"
        subnet_node = entry["label"]
        node_kinds[and_node] = "AND"
        node_kinds[cluster_node] = "CLUSTER"
        node_kinds[subnet_node] = "subnet"
        cidrs[subnet_node] = entry["cidrs"]
        for edge in ((and_node, cluster_node), (cluster_node, subnet_node)):
            if edge in seen_edges:
                continue
            seen_edges.add(edge)
            containment.append((edge[0], edge[1], "", "contains"))

    return node_kinds, cidrs, containment


def collect(loki_url, and_filter, window, placement):
    node_kinds, cidrs, containment = declared_layers(placement, and_filter)

    source_filter = (
        f'{{app="netobserv-flowcollector"}} | json '
        f'| SrcSubnetLabel=~"PLEXUS:({and_filter}):.*"'
    )
    nodes_expr = (
        f"sum by (SrcSubnetLabel) "
        f"(count_over_time({source_filter} [{window}]))"
    )
    edges_expr = (
        f"sum by (SrcSubnetLabel, DstSubnetLabel) "
        f"(count_over_time({source_filter} "
        f'| DstSubnetLabel=~"PLEXUS:.*" [{window}]))'
    )

    nodes = instant_query(loki_url, nodes_expr)
    edges = instant_query(loki_url, edges_expr)

    for result in nodes:
        label = result.get("metric", {}).get("SrcSubnetLabel")
        if label:
            node_kinds.setdefault(label, "subnet")

    observed = []
    for result in edges:
        metric = result.get("metric", {})
        src = metric.get("SrcSubnetLabel")
        dst = metric.get("DstSubnetLabel")
        if not src or not dst:
            continue
        node_kinds.setdefault(src, "subnet")
        node_kinds.setdefault(dst, "subnet")
        value = result.get("value", [None, "0"])[1]
        observed.append((src, dst, value, "observed"))

    return node_kinds, cidrs, containment, observed


def node_label(node, cidrs):
    if node.startswith("AND:"):
        return node
    if node.startswith("CLUSTER:"):
        return node
    return node.replace("PLEXUS:", "")


def render_dot(node_kinds, cidrs, vnis, containment, observed):
    lines = [
        "digraph plexus {",
        "  rankdir=LR;",
        '  node [shape=box, style=rounded, fontname="Helvetica"];',
        '  edge [fontname="Helvetica"];',
    ]
    for node in sorted(node_kinds):
        label = node_label(node, cidrs)
        if cidrs.get(node):
            label += "\\n" + ", ".join(cidrs[node])
        vni = vni_text(node, vnis)
        if vni:
            label += "\\n" + vni
        attrs = f'label="{label}"'
        kind = node_kinds[node]
        if kind == "AND":
            attrs += ', style="rounded,filled", fillcolor="#ede9fe"'
        elif kind == "CLUSTER":
            attrs += ', style="rounded,filled", fillcolor="#dbeafe"'
        lines.append(f"  {quote(node)} [{attrs}];")
    for src, dst, _, _ in sorted(containment):
        lines.append(
            f"  {quote(src)} -> {quote(dst)} [style=dashed, color=\"#b45309\"];"
        )
    for src, dst, value, _ in sorted(observed):
        lines.append(f"  {quote(src)} -> {quote(dst)} [label=\"{value}\"];")
    lines.append("}")
    return "\n".join(lines) + "\n"


def render_simple_svg_string(node_kinds, cidrs, vnis, containment, observed):
    width, height = 1400, 800
    layers = {
        "AND": sorted(n for n, k in node_kinds.items() if k == "AND"),
        "CLUSTER": sorted(n for n, k in node_kinds.items() if k == "CLUSTER"),
        "subnet": sorted(n for n, k in node_kinds.items() if k == "subnet"),
    }
    xs = {"AND": 140.0, "CLUSTER": 520.0, "subnet": 940.0}
    positions = {}
    for kind, nodes in layers.items():
        count = len(nodes)
        for index, node in enumerate(nodes):
            y = height * (index + 1) / (count + 1)
            positions[node] = (xs[kind], y)

    def esc(text):
        return (
            str(text)
            .replace("&", "&amp;")
            .replace("<", "&lt;")
            .replace(">", "&gt;")
        )

    parts = [
        f'<svg xmlns="http://www.w3.org/2000/svg" width="{width}" height="{height}" '
        f'viewBox="0 0 {width} {height}">',
        '<rect width="100%" height="100%" fill="#111827"/>',
    ]

    def draw_edge(src, dst, label, kind):
        x1, y1 = positions[src]
        x2, y2 = positions[dst]
        if kind == "contains":
            parts.append(
                f'<line x1="{x1 + 70:.1f}" y1="{y1:.1f}" x2="{x2 - 70:.1f}" '
                f'y2="{y2:.1f}" stroke="#f59e0b" stroke-width="1.5" '
                'stroke-dasharray="6,4"/>'
            )
        elif src == dst:
            parts.append(
                f'<path d="M {x1 - 12:.1f} {y1 - 26:.1f} '
                f'C {x1 - 45:.1f} {y1 - 90:.1f}, {x1 + 45:.1f} {y1 - 90:.1f}, '
                f'{x1 + 12:.1f} {y1 - 26:.1f}" fill="none" stroke="#6b7280" '
                'stroke-width="2"/>'
            )
            parts.append(
                f'<text x="{x1:.1f}" y="{y1 - 95:.1f}" fill="#f9fafb" '
                f'font-size="11" text-anchor="middle">{esc(label)}</text>'
            )
        else:
            parts.append(
                f'<line x1="{x1 + 70:.1f}" y1="{y1:.1f}" x2="{x2 - 70:.1f}" '
                f'y2="{y2:.1f}" stroke="#6b7280" stroke-width="2"/>'
            )
            parts.append(
                f'<text x="{(x1 + x2) / 2:.1f}" y="{(y1 + y2) / 2:.1f}" '
                f'fill="#f9fafb" font-size="11" text-anchor="middle">{esc(label)}</text>'
            )

    for src, dst, label, kind in containment:
        if src in positions and dst in positions:
            draw_edge(src, dst, label, kind)
    for src, dst, label, kind in observed:
        if src in positions and dst in positions:
            draw_edge(src, dst, label, kind)

    for node, (x, y) in positions.items():
        label = node_label(node, cidrs)
        subnet_cidrs = cidrs.get(node) or []
        cidr_text = ", ".join(subnet_cidrs)
        vni = vni_text(node, vnis)
        lines = [label]
        if cidr_text:
            lines.append(cidr_text)
        if vni:
            lines.append(vni)
        box = max(150, 8 * max(len(line) for line in lines))
        height_box = 20 + 16 * len(lines)
        kind = node_kinds[node]
        if kind == "AND":
            fill, stroke = "#312e81", "#f59e0b"
        elif kind == "CLUSTER":
            fill, stroke = "#1e3a8a", "#93c5fd"
        else:
            fill, stroke = "#1f2937", "#60a5fa"
        top = y - height_box / 2
        parts.append(
            f'<rect x="{x - box / 2:.1f}" y="{top:.1f}" width="{box}" '
            f'height="{height_box}" rx="8" fill="{fill}" stroke="{stroke}"/>'
        )
        first_y = y - (len(lines) - 1) * 8 + 4
        for index, line in enumerate(lines):
            font = 13 if index == 0 else 10
            fill_text = "#e5e7eb" if index == 0 else "#93c5fd"
            if index == 2:
                fill_text = "#c4b5fd"
            parts.append(
                f'<text x="{x:.1f}" y="{first_y + index * 16:.1f}" '
                f'fill="{fill_text}" font-size="{font}" text-anchor="middle">'
                f"{esc(line)}</text>"
            )
    parts.append("</svg>")
    return "\n".join(parts) + "\n"


def serve(port, loki_url, and_filter, window, placement, vnis):
    class Handler(BaseHTTPRequestHandler):
        def send_body(self, status, content_type, body):
            data = body.encode() if isinstance(body, str) else body
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Cache-Control", "no-store")
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):  # noqa: N802
            parsed = urllib.parse.urlparse(self.path)
            path = parsed.path
            params = urllib.parse.parse_qs(parsed.query)
            query_and = normalize_and(
                params.get("and", [and_filter])[0] or and_filter
            )
            query_window = params.get("window", [window])[0] or window
            try:
                if path == "/healthz":
                    self.send_body(200, "text/plain", "ok\n")
                    return
                node_kinds, cidrs, containment, observed = collect(
                    loki_url, query_and, query_window, placement
                )
                if path == "/topology.svg":
                    self.send_body(
                        200,
                        "image/svg+xml",
                        render_simple_svg_string(
                            node_kinds, cidrs, vnis, containment, observed
                        ),
                    )
                    return
                if path == "/nodes":
                    nodes = [
                        {
                            "id": node,
                            "title": node_label(node, cidrs),
                            "type": node_kinds[node],
                            "cidrs": cidrs.get(node, []),
                            "vnis": vnis.get(node, {}),
                        }
                        for node in sorted(node_kinds)
                    ]
                    self.send_body(200, "application/json", json.dumps({"nodes": nodes}))
                    return
                if path == "/edges":
                    edges = []
                    for src, dst, value, kind in containment + observed:
                        edges.append(
                            {
                                "id": f"{src}->{dst}",
                                "source": src,
                                "target": dst,
                                "value": value or 0,
                                "kind": kind,
                            }
                        )
                    self.send_body(200, "application/json", json.dumps({"edges": edges}))
                    return
                self.send_body(404, "text/plain", "not found\n")
            except Exception as exc:  # surface errors to the caller
                self.send_body(500, "application/json", json.dumps({"error": str(exc)}))

        def log_message(self, fmt, *args):
            sys.stderr.write("topology-api: " + (fmt % args) + "\n")

    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    print(f"topology API listening on :{port} (loki={loki_url})", flush=True)
    server.serve_forever()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--loki-url", default="http://172.18.0.2:31000")
    parser.add_argument("--and", dest="and_filter", default=".*", help="AND name regex")
    parser.add_argument("--window", default="15m", help="LogQL range, e.g. 15m")
    parser.add_argument("--placement", default="", help="placement.json for clusters/CIDRs")
    parser.add_argument("--vnis", default="", help="vnis.json for EVPN VNIs")
    parser.add_argument(
        "--out", default="out/observability/topology.dot", help="DOT output path"
    )
    parser.add_argument("--svg", action="store_true", help="also render an SVG graph")
    parser.add_argument("--serve", action="store_true", help="run the topology HTTP API")
    parser.add_argument("--port", type=int, default=8080, help="API port")
    args = parser.parse_args()

    placement = load_placement(args.placement)
    vnis = load_vnis(args.vnis)
    and_filter = normalize_and(args.and_filter)

    if args.serve:
        serve(args.port, args.loki_url, and_filter, args.window, placement, vnis)
        return 0

    node_kinds, cidrs, containment, observed = collect(
        args.loki_url, and_filter, args.window, placement
    )

    os.makedirs(os.path.dirname(args.out) or ".", exist_ok=True)
    with open(args.out, "w") as out:
        out.write(render_dot(node_kinds, cidrs, vnis, containment, observed))
    print(
        f"wrote {args.out} ({len(node_kinds)} nodes, "
        f"{len(containment)} containment edges, {len(observed)} observed edges)"
    )

    if args.svg:
        svg = args.out.rsplit(".", 1)[0] + ".svg"
        dot = shutil.which("dot")
        if dot:
            subprocess.run([dot, "-Tsvg", args.out, "-o", svg], check=True)
        else:
            with open(svg, "w") as out:
                out.write(
                    render_simple_svg_string(
                        node_kinds, cidrs, vnis, containment, observed
                    )
                )
        print(f"wrote {svg}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
