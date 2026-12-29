# PCTR-107793 — Replication report

**Claim being replicated** (from the repository `README.md`):

> Reproduces, on any OpenShift cluster with OVN-Kubernetes (the default), the
> pod-to-pod datapath behaviour that causes the VGF throughput regression:
>
> **High-rate pod-to-pod UDP → every egress packet walks the OVS pipeline
> (`ovs_ct` conntrack+nat → `masked_flow_lookup` → geneve encap on cross-node →
> netfilter), all in softirq on a single CPU. That CPU saturates (high `%si`)
> while the container's reported CPU stays low → the "drops at ~25% reported
> CPU" symptom.**

**Verdict: reproduced** on the target cluster, element by element, with the
single-node caveat on geneve encap. Details below.

> All file and directory names in this document (`README.md`, `evidence-*/`,
> `repro.sh`, …) are relative to the **repository root**, not to `docs/`.

## Environment

| | |
|---|---|
| Cluster | `spoke.frntdeu1.pop.starlinkisp.net` — single-node OpenShift **5.0.0-ec.6** (Kubernetes v1.36.2), node `spoke-master-0` (control-plane+worker) |
| OS / kernel | RHCOS 10.2, kernel `6.12.0-211.45.1.el10_2.x86_64`, CRI-O 1.36 |
| CNI | **OVN-Kubernetes** (kernel OVS datapath `system@ovs-system`, geneve port 6081, MTU 1400) |
| Node | 48 CPUs, 30 GB RAM |
| Deployment | no-registry mode: node-cached `registry.redhat.io/ubi9/python-311:latest` + scripts via `pctr-scripts` ConfigMap (see README "Build & deploy") |

## How it was run

Two load profiles (see README "Tuning the load"):

1. **`./repro.sh single`** (concentrated — used for the per-CPU evidence):
   1 sender pod × 1 worker thread, `RATE_PPS=0` (unpaced `sendto` loop),
   `PIN=1` (the sender pins itself to one CPU), TTL=255 (fault).
   Pinning matters: per-packet OVS processing for a packet sent by a thread
   runs in NET_RX softirq **on the CPU that executed `sendto()`**. Without
   pinning, CFS migrates the thread and the softirq load wanders across
   CPUs (measured: the hot CPU pair rotated every few tens of seconds).
   The VGF equivalent — a busy single-threaded app — keeps its thread on
   one CPU, which is what `PIN=1` models deterministically.
2. **`./repro.sh fanin`** (default — used for the aggregate evidence and the
   TTL fault/baseline comparison): 8 sender pods × 6 threads at 150k pps
   target per pod. Full data in `evidence-fault/`, `evidence-baseline/`,
   summary in `evidence-RESULTS.md`.

Evidence captured with 60 s paired snapshots on the node
(`/proc/softirqs`, `/proc/stat`, `ovs-dpctl show` + `dump-flows`,
`nf_conntrack_count`), the node-tracer DaemonSet CSV (5 s samples), pod
`/proc/net/snmp` deltas, and `kubectl top pod`.

## Evidence, claim by claim

### 1. "High-rate pod-to-pod UDP"

`single`: one Python thread offered **139,265 pps** (9,330,727 datagrams in
the 67 s window, sender `Udp: OutDatagrams` delta). All traffic is
pod-to-pod: senders resolve the **headless** service to the server pod IP
(`10.128.1.23`) — no service VIP, no SNAT path.

`fanin`: 8 pods × 6 threads offered ~**700k pps** aggregate
(703,559/s NET_RX softirq events during the fault run).

### 2. "every egress packet walks the OVS pipeline (ovs_ct conntrack+nat → masked_flow_lookup → netfilter)"

Direct kernel-datapath evidence (`ovs-dpctl`), 60 s window under `single`:

| counter | value |
|---|---|
| flow lookups (**`masked_flow_lookup`** calls) | **645,821/s** (38.7M in 60 s) |
| megaflow masks walked | 65.2M, **1.87 masks per packet** |
| upcalls to ovs-vswitchd (misses) | 43/s — **0.007%**, i.e. the whole pipeline runs in-kernel |
| packets lost to upcall overflow | 0 |

The megaflows themselves show the per-packet pipeline stages
(`ovs-dpctl dump-flows`, sender→server direction):

```
recirc_id(0),in_port(58),eth(...),eth_type(0x0800),
ipv4(src=10.128.1.22,dst=0.0.0.0/128.0.0.0,proto=17,frag=no),udp(src=4096/0xf000),
packets:534156, ..., actions:ct(zone=72,nat),recirc(0x41f44)
```

Every packet: **`ct(zone=…,nat)`** (netfilter conntrack — `nf_conntrack_count`
moved 3228→3397 during the run, entries per source-port conversation) →
**recirculation** (a second masked lookup after conntrack, hence ~1.9
lookups per packet) → delivery. The microflow-cache hit-rate (57.3%) and
masks `hit/pkt: 1.89` confirm the mask walk runs for every packet.

### 3. "geneve encap on cross-node"

**Not applicable — single node.** All traffic is same-node pod-to-pod; no
geneve encapsulation occurs. The README itself notes ≥2 worker nodes are
needed for the encap cost; everything else in the pipeline (conntrack, nat,
masked lookup, netfilter) is present.

### 4. "all in softirq on a single CPU. That CPU saturates (high %si)"

`single` profile, 60 s window — NET_RX softirq events per CPU:

| CPU | NET_RX events/s | note |
|---|---|---|
| **cpu16** | **194,620** | sender's pinned CPU |
| **cpu30** | **120,779** | server's pinned CPU (its replies' egress) |
| other 46 CPUs | ~34 each | noise floor |

Per-CPU utilization over the window (`/proc/stat` deltas):

| CPU | %usr | %sys | **%softirq** | %idle |
|---|---|---|---|---|
| **cpu16 (sender)** | 10.6 | 38.7 | **46.3** | **0.0 — saturated** |
| **cpu30 (server)** | 24.5 | 43.3 | **29.4** | **0.0 — saturated** |
| cpu1..47 (others) | ~2-4 | ~0.7 | **0.1–0.2** | 94–97 |

The node-tracer CSV shows cpu16 at **46.0–46.5 %si in every single 5 s
sample** (8/8 samples) and cpu30 at 29.3–29.7 %si — stable, not transient.
This is the README's "one CPU with a large %softirq while the rest are ~0"
(46 %si here; the README's 40–70 % band is reached at this single-thread
rate). Note cpu0 idles at ~15 %si — pre-existing master-node control-plane
noise (its NET_RX rate is 38/s; it is TIMER/RCU etc., unrelated to the
replicator).

Why concentration requires pinning on this box: RPS is disabled
(`rps_cpus=0` on all queues), so softirq runs on the `sendto()`-ing CPU —
but unpinned, CFS migrates a busy thread every few tens of seconds and the
load wanders (measured before pinning: hot pair rotated cpu44+cpu20 →
cpu6+cpu30 across 5 s samples). A production single-threaded app holds its
CPU far more stably; `PIN=1` makes the demonstration deterministic.

### 5. "while the container's reported CPU stays low"

Same window, `kubectl top pod`:

| pod | reported CPU | its CPU limit | % of limit | actual state of its CPU |
|---|---|---|---|---|
| pctr-sender | **493m** | 2000m | **24.7 %** | cpu16: 95.6 % busy, 0 % idle, **46.3 %si unreported** |
| pctr-server | **680m** | 4000m | **17.0 %** | cpu30: 97.2 % busy, 0 % idle, 29.4 %si unreported |

Container metrics bill each pod only for its threads' user+sys time
(~49 % and ~68 % of one core). The softirq that its own packets generate —
46.3 % of cpu16 — is charged to nobody: it is node-level, invisible to pod
and even to most node dashboards that show average rather than per-CPU
load. The sender's reported CPU (**~25 %**) is the README's "~25 % reported
CPU" figure.

The saturation feeds back on throughput: cpu16 is 0 % idle, so the
`sendto()` loop itself is starved by the softirq for its own packets —
139k pps is where a single thread tops out while sharing its CPU with its
own packet processing. This is the throughput-regression mechanism: the
app cannot push faster *because* its CPU is busy doing the datapath's work.

### 6. "→ the drops at ~25% reported CPU symptom"

Receiver side, same window (server pod `Udp:` counters):

| counter | rate |
|---|---|
| delivered to socket (`InDatagrams`) | 67,220/s |
| **dropped at rcv buffer (`RcvbufErrors`)** | **71,994/s — 51.7 % of all packets addressed to the pod** |
| replies sent | 67,220/s |

So while the *sender* reports ~25 % CPU and the *server* reports 17 %, over
half the packets never reach the application. Under the `fanin` profile the
effect is starker (server single-threaded, more load): **90.5–91.5 % of
packets dropped at rcvbuf** (59.3M `RcvbufErrors` vs 5.5M `InDatagrams`)
with the server reporting 649m (16 % of its 4-core limit) — see
`evidence-RESULTS.md`.

## Additional finding — the TTL knob is inert on this datapath

The README's fault/baseline switch (reply TTL=255 vs 64, "own megaflow")
showed **no measurable difference** on this cluster
(`evidence-RESULTS.md`): TTL is fully wildcarded in the pod-to-pod
megaflows for both TTL values (no `ttl=` key in any UDP megaflow),
because same-node pod-to-pod traffic is not routed — TTL is only
unwildcarded on L3 paths that decrement it (e.g. pod→host-gateway→API
server flows: `…ttl=64… → set(ipv4(ttl=63))`). The TTL-based megaflow
split may still engage cross-node; it does not here. The pipeline cost,
single-CPU softirq, and drop symptoms reproduce regardless of TTL.

## Reproduce

```bash
export KUBECONFIG=$PWD/kubeconfig.yaml
./repro.sh deploy && ./repro.sh tracer   # ns + config + scripts + pods + node probe
./repro.sh single                        # concentrated load, TTL=255
# let it run ~2 min, then collect:
./collect.sh OUTDIR                      # and/or see the commands in this report
./repro.sh fanin                         # restore default fan-in profile
./repro.sh baseline                      # TTL=64 comparison
./repro.sh clean                         # teardown
```

Raw evidence: `evidence-single/` (concentrated profile — the run this report
documents), `evidence-fault/` + `evidence-baseline/` (fan-in fault/baseline
comparison), `evidence-RESULTS.md` (fan-in summary + TTL analysis).
