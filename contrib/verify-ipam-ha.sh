#!/usr/bin/env bash
# SPDX-License-Identifier: Apache-2.0
#
# Verify that the external IPAM plugin survives losing a replica.
#
# The plugin is not stateless. Its allocator keeps the free-address set in
# memory, rebuilt by replaying the store, and hands addresses out under a
# process-local lock. Two replicas serving at once would each allocate from
# their own copy of that set, so running more than one is only safe because
# exactly one holds a lease at a time. That makes this test about correctness
# rather than uptime: the checks below are as much about what the standby
# refuses to do as about the takeover working.
#
#   1. exactly one replica serves; the other refuses             -> 200 / 503
#   2. the standby's refusal carries Retry-After, as the contract
#      requires, so a client backs off instead of failing
#   3. after the leader is SIGKILLed the standby takes over      -> 200
#   4. allocations the dead leader wrote are still there         -> no loss
#   5. the new leader hands out a different address than the one
#      already in use -- i.e. it rebuilt its allocator from the
#      store rather than starting from an empty one
#   6. the service address follows the leader, so callers never
#      have to know which replica is live
#
# Check 5 is the one that catches the subtle failure. A takeover that "works"
# but serves an empty or stale allocator would hand the same address to two
# workloads, and nothing before that point would notice.
#
# Requires an environment brought up with --external-ipam --ipam-ha.
#
# Usage:
#   contrib/verify-ipam-ha.sh [OPTIONS]
#
# Options:
#   --cert-dir DIR  Where the kind scripts put the PKI
#                   (default: output/ipam-certs)
#   --port PORT     Plugin port published on 127.0.0.1 (default: 9500)
#   --network NAME  Network to exercise (default: ha-check)
#   --cidr CIDR     Subnet for that network (default: 10.188.0.0/24)
#   --ttl SECONDS   Lease TTL the replicas were started with (default: 6)

set -euo pipefail

# shellcheck source=contrib/plexus-paths.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/plexus-paths.sh"

CERT_DIR="${IPAM_CERT_DIR:-${PLEXUS_IPAM_CERT_DIR}}"
PORT="${IPAM_PORT:-9500}"
IPAM_HOST="${IPAM_CONTAINER:-plexus-ipam}"
OCI_BIN="${OCI_BIN:-docker}"
PROBE="${IPAM_PROBE_CLUSTER:-plexus-hub}"
NETWORK="ha-check"
CIDR="10.188.0.0/24"
TTL=6

usage() { sed -n '3,41p' "$0"; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --cert-dir) CERT_DIR="$2"; shift 2 ;;
    --port)     PORT="$2"; shift 2 ;;
    --network)  NETWORK="$2"; shift 2 ;;
    --cidr)     CIDR="$2"; shift 2 ;;
    --ttl)      TTL="$2"; shift 2 ;;
    -h|--help)  usage; exit 0 ;;
    *) echo "unknown option: $1" >&2; usage >&2; exit 1 ;;
  esac
done

REPLICAS=("${IPAM_HOST}-a" "${IPAM_HOST}-b")

for replica in "${REPLICAS[@]}"; do
  if ! $OCI_BIN ps --format '{{.Names}}' 2>/dev/null | grep -qx "$replica"; then
    echo "error: replica ${replica} is not running; bring the environment up with --ipam-ha" >&2
    exit 1
  fi
done

# Whether to speak mTLS is decided by what the replicas are actually running
# with, not by whether a cert directory happens to exist: a previous mTLS run
# leaves one behind, and that would make a plaintext stack unreachable here
# for reasons that look nothing like the real cause.
MTLS=false
if $OCI_BIN inspect -f '{{json .Args}}' "${REPLICAS[0]}" 2>/dev/null | grep -q -- '-auth=mtls'; then
  MTLS=true
  if [ ! -f "${CERT_DIR}/ca.crt" ]; then
    echo "error: ${REPLICAS[0]} runs with mTLS but there is no CA at ${CERT_DIR}/ca.crt" >&2
    echo "       pass --cert-dir, or set IPAM_CERT_DIR, to point at the PKI" >&2
    exit 1
  fi
fi

replica_ip() {
  $OCI_BIN inspect -f '{{(index .NetworkSettings.Networks "kind").IPAddress}}' "$1"
}

# ipam_req REPLICA PATH [CURL_ARGS...] addresses one replica directly rather
# than going through the load balancer, so "which replica leads" is a
# question we ask each one rather than infer from where traffic lands.
#
# The kind bridge is routable from the host, so the replica's address works
# even though only the load balancer publishes a port. Under mTLS the
# certificate names the service and not the replica, so --resolve points the
# service name at this particular replica.
ipam_req() {
  local replica=$1 path=$2
  shift 2
  local scheme="http" host tls=()
  host="$(replica_ip "$replica")"
  if [ "$MTLS" = true ]; then
    scheme="https"
    tls=(--cacert "${CERT_DIR}/ca.crt"
         --cert "${CERT_DIR}/${PROBE}.crt"
         --key "${CERT_DIR}/${PROBE}.key"
         --resolve "${IPAM_HOST}:9500:${host}")
    host="$IPAM_HOST"
  fi
  # No -f: a 503 from a standby is an expected answer here, not an error.
  curl -s --max-time 10 "${tls[@]}" "$@" "${scheme}://${host}:9500${path}" 2>/dev/null || true
}

# ipam_code REPLICA PATH [CURL_ARGS...] -> status, or 000 if nothing answered.
ipam_code() {
  local replica=$1 path=$2
  shift 2
  ipam_req "$replica" "$path" -o /dev/null -w '%{http_code}' "$@"
}

fails=0
ok()  { echo "  PASS: $*"; }
bad() { echo "  FAIL: $*" >&2; fails=$((fails+1)); }

echo "=== External IPAM HA: one writer, and a takeover that keeps its state ==="
echo "replicas: ${REPLICAS[*]}"
echo "mTLS:     ${MTLS}"
echo ""

echo "--- 1. exactly one replica serves ---"
leader=""
standby=""
for replica in "${REPLICAS[@]}"; do
  c="$(ipam_code "$replica" /v1/status)"
  echo "  ${replica} /v1/status -> ${c}"
  case "$c" in
    200) leader="$replica" ;;
    503) standby="$replica" ;;
  esac
done
if [ -n "$leader" ] && [ -n "$standby" ]; then
  ok "${leader} leads, ${standby} stands by"
else
  bad "expected one 200 and one 503; a split brain or a dead replica is worse than either"
  exit 1
fi

echo ""
echo "--- 2. the standby refuses retriably ---"
retry_after="$(ipam_req "$standby" /v1/status -D - -o /dev/null \
  | grep -i '^retry-after:' | tr -d '\r' || true)"
if [ -n "$retry_after" ]; then
  ok "standby sends ${retry_after}"
else
  bad "the standby's 503 has no Retry-After; a client would treat it as a hard failure"
fi

echo ""
echo "--- 3. allocate on the leader, then kill it ---"
reg="$(ipam_code "$leader" "/v1/networks/${NETWORK}/clusters/${PROBE}" \
  -X PUT -H 'Content-Type: application/json' -d "{\"subnets\":[\"${CIDR}\"]}")"
case "$reg" in
  2*) ;;
  *) bad "registering ${NETWORK} on the leader returned ${reg}"; exit 1 ;;
esac
alloc="$(ipam_req "$leader" "/v1/networks/${NETWORK}/clusters/${PROBE}/allocations" \
  -X POST -H 'Content-Type: application/json' -d '{"workload_id":"ha-w1"}')"
ip_before="$(echo "$alloc" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
if [ -z "$ip_before" ]; then
  bad "could not allocate on the leader: ${alloc}"
  exit 1
fi
echo "  allocated ${ip_before} for ha-w1 on ${leader}"

# SIGKILL rather than a graceful stop: a crashed leader cannot release its
# lease, so this exercises the expiry path, which is the slow one.
$OCI_BIN kill -s KILL "$leader" >/dev/null
echo "  killed ${leader} (SIGKILL, so only the ${TTL}s lease expiry frees the lease)"

echo ""
echo "--- 4. the standby takes over ---"
start=$(date +%s)
deadline=$(( TTL * 4 + 30 ))
took_over=false
while [ $(( $(date +%s) - start )) -lt "$deadline" ]; do
  if [ "$(ipam_code "$standby" /v1/status)" = "200" ]; then
    took_over=true
    break
  fi
  sleep 1
done
elapsed=$(( $(date +%s) - start ))
if [ "$took_over" = true ]; then
  ok "${standby} became leader after ${elapsed}s (lease TTL ${TTL}s)"
else
  bad "${standby} never took over within ${deadline}s"
  $OCI_BIN logs "$standby" 2>&1 | tail -20 >&2 || true
  exit 1
fi

echo ""
echo "--- 5. nothing the dead leader wrote was lost ---"
after="$(ipam_req "$standby" "/v1/networks/${NETWORK}/clusters/${PROBE}/allocations")"
if echo "$after" | grep -q 'ha-w1' && echo "$after" | grep -q "$ip_before"; then
  ok "${ip_before} for ha-w1 survived the failover"
else
  bad "the new leader does not see the previous leader's allocation: ${after}"
fi

echo ""
echo "--- 6. the new leader rebuilt its allocator, it did not start empty ---"
alloc2="$(ipam_req "$standby" "/v1/networks/${NETWORK}/clusters/${PROBE}/allocations" \
  -X POST -H 'Content-Type: application/json' -d '{"workload_id":"ha-w2"}')"
ip_after="$(echo "$alloc2" | grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | head -1)"
if [ -z "$ip_after" ]; then
  bad "the new leader could not allocate: ${alloc2}"
elif [ "$ip_after" = "$ip_before" ]; then
  bad "the new leader handed out ${ip_after} again -- it is allocating from an empty set"
else
  ok "new allocation ${ip_after} does not collide with ${ip_before}"
fi

echo ""
echo "--- 7. the service address follows the leader ---"
# The point of the health check: callers use one stable address and never
# have to know which replica is live.
lb_url="http://127.0.0.1:${PORT}/v1/status"
lb_args=()
if [ "$MTLS" = true ]; then
  lb_url="https://${IPAM_HOST}:${PORT}/v1/status"
  lb_args=(--cacert "${CERT_DIR}/ca.crt"
           --cert "${CERT_DIR}/${PROBE}.crt"
           --key "${CERT_DIR}/${PROBE}.key"
           --resolve "${IPAM_HOST}:${PORT}:127.0.0.1")
fi
lb_ok=false
start=$(date +%s)
while [ $(( $(date +%s) - start )) -lt 40 ]; do
  c="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 "${lb_args[@]}" "$lb_url" 2>/dev/null || true)"
  if [ "$c" = "200" ]; then
    lb_ok=true
    break
  fi
  sleep 1
done
if [ "$lb_ok" = true ]; then
  ok "the service address answers 200 with the original leader gone"
else
  bad "the load balancer did not re-point at the new leader (last status ${c:-none})"
fi

echo ""
if [ "$fails" -eq 0 ]; then
  echo "HA verification passed."
else
  echo "HA verification failed (${fails} check(s))." >&2
fi
exit "$fails"
