# Manual walkthrough

A guided version of the demo, driven one step at a time instead of by
`make kind-cockroachdb`. Every step is a command and a thing you watch
change, so you can stop anywhere and look around.

For what the demo claims and why it is built this way, read
[demo.md](demo.md). This file is the runbook.

## What you are looking at

```
                 ┌────────────────────────────────────┐
                 │  external IPAM  ·  atlas-ipam      │
                 │  one flat pool  ·  10.50.0.0/16    │
                 │  .3 spoke-1   .4 spoke-2   .5 hub  │
                 │  .6 writer    .7 client            │
                 └─────────────────┬──────────────────┘
                                   ╎
          allocate / release per pod, over mTLS (control plane)
                                   ╎
          ┌────────────────────────┴────────────────────────┐
          ╎                        ╎                        ╎
┌─────────┴──────────┐   ┌─────────┴──────────┐   ┌─────────┴──────────┐
│ plexus-hub         │   │ plexus-spoke-1     │   │ plexus-spoke-2     │
│                    │   │                    │   │                    │
│ CoreDNS            │   │ CoreDNS            │   │ CoreDNS            │
│  clusterset zone   │   │  clusterset zone   │   │  clusterset zone   │
│   .5   .3   .4     │   │   .5   .3   .4     │   │   .5   .3   .4     │
├────────────────────┤   ├────────────────────┤   ├────────────────────┤
│ crdb-0   10.50.0.5 │   │ crdb-0   10.50.0.3 │   │ crdb-0   10.50.0.4 │
│ writer   10.50.0.6 │   │ client   10.50.0.7 │   │                    │
└─────────┬──────────┘   └─────────┬──────────┘   └─────────┬──────────┘
          │                        │                        │
══════════╧════════════════════════╧════════════════════════╧═══════════
      stretched L2  ·  10.50.0.0/16  ·  one broadcast domain (EVPN)

  clusterset zone = cockroachdb.cockroach-vpc-db.svc.clusterset.local
                    identical on all three clusters, one A record per
                    live CockroachDB node
```

Five things, and each has a step below that makes it visible:

- **The stretched L2** — the bus at the bottom. Three Kubernetes clusters,
  one broadcast domain, joined by BGP EVPN.
- **The database** — one CockroachDB node per cluster, all on that bus.
- **The client** — an ordinary pod on the same network, created on
  **spoke-1**, the cluster whose database node you are going to stop.
- **The clusterset DNS records** — how a pod finds the database. The same
  name on every cluster, one address per live node.
- **External IPAM** — off to the side, dashed because it is control plane:
  it hands out addresses, it does not carry traffic. Every address in the
  picture came from its single pool.

Addresses are from one run; yours will differ in the last octet.

---

## Get the code

The demo builds images from three repositories, which must be siblings:

```bash
mkdir -p ~/prj && cd ~/prj

git clone -b poc/external-ipam   https://github.com/yboaron/plexus.git           plexus-ext-ipam
git clone -b poc/external-ipam   https://github.com/yboaron/ovn-kubernetes.git   ovn-kubernetes-ext-ipam
git clone -b feat/okep-6831-server https://github.com/yboaron/atlas-ipam-dev.git atlas-ipam-dev

cd plexus-ext-ipam
```

Every command below runs from `plexus-ext-ipam`. Override
`EXTERNAL_IPAM_OVN_KUBERNETES_PATH` and `ATLAS_IPAM_PATH` if you keep the
other two somewhere else.

You need `docker`, `kind`, `kubectl`, `helm`, `go` and `openssl`.

## Bring it up

Both from the `plexus-ext-ipam` directory you just changed into — one
shell is enough for this part; the three terminals the walkthrough uses
are set up after it.

```bash
make kind-external-ipam CLUSTERS=3 WORKERS=0   # ~25 min
make kind-cockroachdb-deploy CLUSTERS=3        # ~3 min
```

The first builds the images and brings up three kind clusters, the FRR
route reflector, the IPAM service, OVN-K with CUDN external-IPAM support on
every cluster, the Plexus controller, and the `cockroach-vpc` AND. The second applies the
StatefulSets and headless Services, patches CoreDNS, and bootstraps the
database.

`make kind-cockroachdb` does the same deploy and then runs the automated
verify and fail-test. Use it if you want the suite to prove the environment
before you start; use `-deploy` to go straight to driving it by hand.

Everything the demo generates lands in `output/` — the three kubeconfigs in
`output/kubeconfigs/`, the IPAM CA and certificates in `output/ipam-certs/`.

## Terminals

| | Purpose |
|---|---|
| **T1** | port-forward to the DB Console — blocks, leave it running |
| **T2** | SQL shell on the hub — interactive, leave it running |
| **T3** | everything else: kubectl, make, logs |

Plus a browser on `http://localhost:8080`.

**Start all three in the checkout.** Every path below is relative to it —
kubeconfigs are read from `output/kubeconfigs/`, and the `make` targets
only exist there:

```bash
cd ~/prj/plexus-ext-ipam
```

In **T3**, two shortcuts used throughout:

```bash
export NS=cockroach-vpc-db
export KC=output/kubeconfigs
```

---

## Part 1 — baseline

### 1. Every cluster has a database pod

**T3:**
```bash
for c in plexus-hub plexus-spoke-1 plexus-spoke-2; do
  echo "--- $c ---"
  KUBECONFIG=$KC/$c.conf kubectl -n $NS get pods --no-headers
done
```
```
--- plexus-hub ---
cockroachdb-0   1/1   Running   1   22h
crdb-workload   1/1   Running   0   22h
--- plexus-spoke-1 ---
cockroachdb-0   1/1   Running   1   22h
--- plexus-spoke-2 ---
cockroachdb-0   1/1   Running   1   22h
```

Three separate clusters, each with its own `cockroachdb-0`.

`crdb-workload` on the hub appends one row per second through the clusterset
name, for the whole run. It is the demo's continuity check: when you stop a
database node later, its log shows what a client sees, and its row count
shows whether the application lost any time at all. Nothing else can tell
you that after the fact.

### 2. Every pod has a distinct address from the shared subnet

**T3:**
```bash
for c in plexus-hub plexus-spoke-1 plexus-spoke-2; do
  echo -n "$c  "
  KUBECONFIG=$KC/$c.conf kubectl -n $NS get pod cockroachdb-0 \
    -o jsonpath='{.metadata.annotations.k8s\.ovn\.org/pod-networks}' \
  | grep -o '"ip_address":"[^"]*"' | head -1
done
```
```
plexus-hub      "ip_address":"10.50.0.5/16"
plexus-spoke-1  "ip_address":"10.50.0.3/16"
plexus-spoke-2  "ip_address":"10.50.0.4/16"
```

Three addresses, one `10.50.0.0/16`, no overlap — and each was allocated by
a **different** cluster, with no coordination between them beyond the shared
IPAM service.

Which cluster gets which address is **not** fixed: the pool hands out the
lowest free address to whoever asks first, so the mapping depends on the
order the three cluster-managers happened to call. Expect yours to differ
from the examples here, and from your own previous run. That the three are
distinct is the point; which is which is not.

### 3. Every cluster resolves the same name to the same three addresses

**T3:**
```bash
for c in plexus-hub plexus-spoke-1 plexus-spoke-2; do
  echo "--- $c ---"
  KUBECONFIG=$KC/$c.conf kubectl -n kube-system get configmap coredns \
    -o jsonpath='{.data.Corefile}' | grep -A6 'clusterset.local:53'
done
```
```
clusterset.local:53 {
    hosts {
        10.50.0.5 cockroachdb.cockroach-vpc-db.svc.clusterset.local
        10.50.0.3 cockroachdb.cockroach-vpc-db.svc.clusterset.local
        10.50.0.4 cockroachdb.cockroach-vpc-db.svc.clusterset.local
    }
}
```

The three CockroachDB services are exported across clusters **by hand** in
this demo: the same name, with one A record per live node, written into
every cluster's CoreDNS.

`cockroachdb.cockroach-vpc-db.svc.clusterset.local` is the name clients use
to reach the database — both the CockroachDB nodes finding each other and
any application pod.

### 4. Open the DB Console

**T1:**
```bash
KUBECONFIG=output/kubeconfigs/plexus-hub.conf \
  kubectl -n cockroach-vpc-db port-forward pod/cockroachdb-0 8080:8080
```

The console listens on the pod's own address, `10.50.0.5:8080`, on a subnet
your laptop has no route to — the AND declares it `type: Private`. The
port-forward is how you reach in.

Open **http://localhost:8080** → Overview.

![DB Console with three live nodes](images/console-overview-healthy.png)

`3 Live Nodes`, `0 Dead`, `0 Under-replicated`, and a node list showing
three addresses from the stretched subnet.

Three nodes, one per Kubernetes cluster, in **one** CockroachDB cluster —
one `Cluster id` at the top of the page. They only formed it because they
can open TCP 26257 to each other across cluster boundaries. The addresses
are the three from step 2.

### 5. Note the baseline

**T2** — open a SQL shell on the hub:
```bash
KUBECONFIG=output/kubeconfigs/plexus-hub.conf \
  kubectl -n cockroach-vpc-db exec -it cockroachdb-0 -- \
  /cockroach/cockroach sql --insecure -d demo
```
```sql
SELECT count(*) AS workload_rows FROM demo.workload;
```

Write the number down. The writer pod appends a row every second, and this
count is how you will prove the application never stopped.

---

## Part 2 — stop a database node

### 6. Scale spoke-1 to zero

**T3:**
```bash
KUBECONFIG=$KC/plexus-spoke-1.conf kubectl -n $NS \
  scale statefulset cockroachdb --replicas=0
```

The node stays down until you scale it back. Its PVC is kept.

**Console**, within ~10 seconds:

![DB Console with one node draining](images/console-overview-draining.png)

`Live Nodes` drops to 2 and the stopped node shows **DRAINING** — scaling a
StatefulSet sends SIGTERM, so CockroachDB shuts down gracefully rather than
being killed. It stays `DRAINING` while it is gone; a node that dies without
draining would show `SUSPECT` and then `DEAD` after about five minutes.

Every range it held is now **under-replicated**, and `Unavailable Ranges`
stays at **0**. Nothing became unreadable: two of three replicas is quorum.

### 7. Withdraw the dead node's DNS record

The clusterset records still list all three addresses, including the one
that now answers nothing. In a real deployment a multi-cluster service
controller would remove it the moment the endpoint went unready. Here that
is manual:

**T3:**
```bash
make kind-cockroachdb-dns CLUSTERS=3 EXCLUDE=plexus-spoke-1
```
```
  plexus-hub: 10.50.0.3
  plexus-spoke-1: (excluded - killed node)
  plexus-spoke-2: 10.50.0.5
```

Check it took effect on every cluster — the same command as step 3, now
returning two records instead of three:

```bash
for c in plexus-hub plexus-spoke-1 plexus-spoke-2; do
  echo "--- $c ---"
  KUBECONFIG=$KC/$c.conf kubectl -n kube-system get configmap coredns \
    -o jsonpath='{.data.Corefile}' | grep -A6 'clusterset.local:53'
done
```

Nothing was restarted or reconfigured to make this take effect: clients
pick up the change on their next lookup.

### 8. Write while the node is down

**T2 (hub):**
```sql
INSERT INTO demo.kv (k, v)
  SELECT COALESCE(MAX(k),0)+1, 'written-during-outage' FROM demo.kv;
SELECT * FROM demo.kv ORDER BY k;
```

Succeeds, on two of three nodes. (The key is derived rather than literal so
the step can be repeated without colliding with an earlier run.)

---

## Part 3 — a client pod on the stretched network

### 9. Run a client on the cluster that has no database

**T3:**
```bash
KUBECONFIG=$KC/plexus-spoke-1.conf kubectl -n $NS run crdb-client \
  --rm -i --restart=Never --image=cockroachdb/cockroach:v25.1.0 --command -- \
  bash -c 'for i in $(seq 1 12); do
    /cockroach/cockroach sql --insecure \
      --host=cockroachdb.cockroach-vpc-db.svc.clusterset.local:26257 \
      -d demo -e "SELECT * FROM demo.kv ORDER BY k;" && exit 0
    sleep 5
  done; exit 1'
```
```
ERROR: cannot dial server.
... dial tcp 10.50.0.4:26257: connect: no route to host
Failed running "sql"
k   v                       ts
1   written-during-outage   2026-12-28 11:04:39.048821
```

**The first loop iteration fails on purpose.** spoke-1 has no pods on the
stretched network — its database node is scaled to zero — so the client
pod is the first there, and OVN-K only programs the node's EVPN
configuration once a pod is attached. Until the BGP session learns the
remote routes (~10 seconds), there is no route to the other clusters; the
loop keeps the pod alive across that window, and the next iteration gets
the rows. A one-shot `cockroach sql` would exit on the error and `--rm`
would withdraw the EVPN configuration again, so re-running it loses the
same race.

**spoke-1 has no database node running**, and a plain pod there just queried
the database. No manifest was needed — the CUDN is the namespace's primary
network. The pod took `10.50.0.7` from the same IPAM pool, resolved the
clusterset name to the two surviving addresses, and reached a node in a
**different Kubernetes cluster** across the EVPN fabric.

### 10. This is how a real workload reaches the database

The client used the `cockroach` CLI because the image was to hand, but the
connection is ordinary PostgreSQL wire protocol on port 26257. A real
application swaps the CLI for `pgx`, `psycopg` or JDBC and nothing else
changes:

```
postgresql://app@cockroachdb.cockroach-vpc-db.svc.clusterset.local:26257/demo
```

There is no primary to find — any node serves any query as a gateway. The
client needs to reach one and should know several, which is what the
clusterset name gives it.

---

## Part 4 — recovery

### 11. Scale back up

**T3:**
```bash
KUBECONFIG=$KC/plexus-spoke-1.conf kubectl -n $NS \
  scale statefulset cockroachdb --replicas=1

KUBECONFIG=$KC/plexus-spoke-1.conf kubectl -n $NS get pod cockroachdb-0
```
```
cockroachdb-0   0/1   Running   1   20s
```

It stays at `0/1`. Why:

```bash
KUBECONFIG=$KC/plexus-spoke-1.conf kubectl -n $NS logs cockroachdb-0
```
```
[wrapper] my_ip=10.50.0.3; waiting for cockroachdb...clusterset.local to include it
```

The pod has an address again, but DNS does not list it. Rather than join a
cluster its peers cannot reach, the startup wrapper waits.

> **Two mechanisms, one symptom.** `STATUS: Running` is the container — the
> wrapper process is alive. `READY: 0/1` is the **readinessProbe**, an
> `httpGet /health` on port 8080 that kubelet runs every 5s. The wrapper
> never reaches `exec cockroach start`, so nothing listens on 8080, so the
> probe fails. The DNS wait is in the wrapper; the readiness is kubelet
> reacting to its consequence.

### 12. Put it back in DNS

**T3:**
```bash
make kind-cockroachdb-dns CLUSTERS=3
```
```
  plexus-hub: 10.50.0.5
  plexus-spoke-1: 10.50.0.3
  plexus-spoke-2: 10.50.0.4
```

Three records again, and within ~30 seconds:

```bash
KUBECONFIG=$KC/plexus-spoke-1.conf kubectl -n $NS get pod cockroachdb-0
KUBECONFIG=$KC/plexus-spoke-1.conf kubectl -n $NS logs cockroachdb-0 \
  | grep -E 'nodeID|status:'
```
```
cockroachdb-0   1/1   Running   1   3m
status:   restarted pre-existing node
nodeID:   2
```

It rejoined as **n2**, not as a fourth node: the PVC survived the
scale-down, so it still has its store.

### 13. It caught up on its own

**T3** — read from the node that was down and never saw the write:
```bash
KUBECONFIG=$KC/plexus-spoke-1.conf kubectl -n $NS exec cockroachdb-0 -- \
  /cockroach/cockroach sql --insecure -d demo -e "SELECT * FROM demo.kv ORDER BY k;"
```

The outage row is there. Nobody copied it across by hand.

**T2:**
```sql
SELECT count(*) AS workload_rows FROM demo.workload;
```

Higher than step 5 by roughly the number of seconds that passed — no gap
while the node was gone.

**Console:** `3 Live`, `0 Dead`, under-replicated draining back to `0`.

---

## Clean up

**T3:**
```bash
make kind-cockroachdb-clean CLUSTERS=3   # workload and DNS patch, clusters stay up
make kind-cleanup                        # everything, including output/
```
