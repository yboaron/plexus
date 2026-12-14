#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Pull NetObserv flows from a cluster-local Loki and push them to the hub Loki.

The Plexus access model only allows hub -> managed-cluster traffic, so spokes
cannot push to a hub Loki. This puller runs on the hub, queries a spoke's local
Loki through a hub-initiated port-forward, and forwards the flow log lines into
the hub's local Loki so the central Grafana dashboard sees every cluster.
"""

import argparse
import json
import os
import sys
import time
import urllib.parse
import urllib.request


def http(url, data=None, headers=None, timeout=30):
    req = urllib.request.Request(url, data=data, headers=headers or {})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def query_range(base, selector, start_ns, limit):
    params = urllib.parse.urlencode(
        {
            "query": selector,
            "start": str(start_ns),
            "limit": str(limit),
            "direction": "forward",
        }
    )
    raw = http(f"{base}/loki/api/v1/query_range?{params}")
    return json.loads(raw).get("data", {}).get("result", [])


def push(base, streams):
    body = json.dumps({"streams": streams}).encode()
    http(
        f"{base}/loki/api/v1/push",
        data=body,
        headers={"Content-Type": "application/json"},
    )


def read_last(state_file):
    try:
        with open(state_file) as f:
            return int(f.read().strip())
    except Exception:
        return None


def write_last(state_file, value):
    os.makedirs(os.path.dirname(state_file) or ".", exist_ok=True)
    with open(state_file, "w") as f:
        f.write(str(value))


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--source", required=True, help="spoke-local Loki base URL")
    parser.add_argument("--target", required=True, help="hub-local Loki base URL")
    parser.add_argument(
        "--state",
        required=True,
        help="checkpoint file holding the last forwarded timestamp (ns)",
    )
    parser.add_argument(
        "--selector",
        default='{app="netobserv-flowcollector"}',
        help="LogQL stream selector to pull",
    )
    parser.add_argument("--interval", type=float, default=5)
    parser.add_argument("--lookback", type=float, default=600)
    parser.add_argument("--limit", type=int, default=5000)
    args = parser.parse_args()

    last = read_last(args.state)
    if last is None:
        last = int(time.time() * 1e9) - int(args.lookback * 1e9)

    while True:
        try:
            results = query_range(args.source, args.selector, last + 1, args.limit)
            streams = []
            newest = last
            for stream in results:
                labels = stream.get("stream") or {}
                values = stream.get("values") or []
                if not labels or not values:
                    continue
                streams.append({"stream": labels, "values": values})
                for ts, _ in values:
                    ts = int(ts)
                    if ts > newest:
                        newest = ts

            if streams:
                push(args.target, streams)
                last = newest
                write_last(args.state, last)
                print(
                    f"forwarded {len(streams)} stream batch(es), checkpoint={last}",
                    flush=True,
                )
        except Exception as exc:  # keep polling through transient errors
            print(f"pull error: {exc}", file=sys.stderr, flush=True)

        time.sleep(args.interval)


if __name__ == "__main__":
    main()
