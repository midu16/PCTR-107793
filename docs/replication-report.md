# PCTR-107793 — Replication report (ngc686 lab, `mno` branch)

**Claim being replicated** (from the repository `README.md`):

> Reproduces, on any OpenShift cluster with OVN-Kubernetes (the default), the
> pod-to-pod datapath behaviour that causes the VGF throughput regression:
>
> **High-rate pod-to-pod UDP → every egress packet walks the OVS pipeline
> (`ovs_ct` conntrack+nat → `masked_flow_lookup` → geneve encap on cross-node →
> netfilter), all in softirq on a single CPU. That CPU saturates (high `%si`)
> while the container's reported CPU stays low → the "drops at ~25% reported
> CPU" symptom.**

**Verdict: reproduced**, element by element, **including the geneve-encap
element** that a single-node cluster cannot exercise. This 3-node cluster is
the first replication that places sender and server on different nodes.

> All file and directory names in this document are relative to the
> **repository root**. Cluster evidence lives in `evidence-single/`,
> `evidence-fault/`, `evidence-baseline/`; summary tables in
> `evidence-RESULTS.md`; raw analyzer output in `evidence-analysis.txt`.

## Environment

| | |
|---|---|
| Cluster | `ngc686.lab.local` — bare-metal OpenShift **4.22.25** (Kubernetes v1.35.10), API VIP 10.6.80.120, reached via the `supermicro-jumphost` bastion (`redhat@master1`, 10.6.80.115; kubeconfig `~/ngc686/abi/work/auth/kubeconfig`) |
| Nodes | **3 × supermicro** `m0`/`m1`/`m2` (all control-plane+worker), **96 CPUs / 128 GB** each, RHCOS 9.8.20261123-0, kernel `5.14.0-687.69.1.el9_8`, CRI-O 1.35.12 |
| CNI | **OVN-Kubernetes**: kernel datapath `system@ovs-system`, geneve port 6081 (`genev_sys_6081`), pod subnets 172.20/21/22.0.0/23 per node; RPS disabled on all queues |
| Registry | internal registry `Removed` → no-registry deploy (node-cached `registry.redhat.io/ubi9/python-311:latest`, scripts via `pctr-scripts` ConfigMap) |
| Tools | no `perf` on nodes; evidence via `ovs-dpctl`, `/proc` and the node-tracer DaemonSet |

## How it was run

Three captures on the dev-branch framework (`repro.sh` profiles), each with
60 s paired node snapshots + pod-side deltas (`collect-node-evidence.sh`):

1. **`./repro.sh single`** — concentrated fault: 1 sender pod × 1 thread,
   `RATE_PPS=0`, `PIN=1`, TTL=255, forced **cross-node** placement
   (sender `m2` → server `m0`) → `evidence-single/`.
2. **`./repro.sh fanin`** — 8 senders × 6 threads @ 150k pps target,
   anti-affinity across all 3 nodes, **FAULT TTL=255** → `evidence-fault/`.
3. **`./repro.sh baseline`** — identical fan-in load, **BASELINE TTL=64** →
   `evidence-baseline/`.

## Evidence, claim by claim

### 1. "High-rate pod-to-pod UDP"

`single`: one pinned Python thread offered **152,185 pps**
(`OutDatagrams` 9,587,663 in 63 s), all to the headless-service-resolved
server pod IP — no service VIP, no SNAT path. `fanin`: 8 pods offered
**~660k pps** aggregate (46.4M datagrams in 70 s).

### 2. "every egress packet walks the OVS pipeline (ovs_ct conntrack+nat → masked_flow_lookup → netfilter)"

Kernel-datapath evidence over the 60 s `single` window:

| counter | m2 (sender node) | m0 (server node) |
|---|---|---|
| flow lookups (`masked_flow_lookup`) | **711,526/s** | **706,641/s** |
| megaflow masks walked per lookup | 7.45 | 2.97 |
| upcalls to ovs-vswitchd | 38.8/s (0.005 %) | 7.9/s (0.001 %) |
| microflow-cache hit-rate | 63.9 % | 72.7 % |

Under `fanin` the cluster total reaches **3.29–3.37M lookups/s** for
~660k pps + replies ≈ 5 in-kernel lookups per packet end-to-end. The captured
megaflows show the per-packet pipeline stages explicitly
(`evidence-single/m2.node-snapshots.txt`, `UDP_FLOWS` section):

```
sender egress (m2):  ipv4(src=172.20.0.70,dst=172.16.0.0/255.248.0.0,proto=17,frag=no),
                     udp(src=16384/0xc000), packets:16,760,512,
                     actions:ct(zone=78,nat),recirc(0x5ef0f9)      ← conntrack, then a 2nd lookup
```

`ct(zone=…,nat)` → `recirc()` on every packet, in both directions, on both
nodes — the whole pipeline runs in softirq context (upcalls ≈ 0.01 %).

### 3. "geneve encap on cross-node" — reproduced for the first time

Sender-node megaflows build the tunnel; server-node flows decap and re-route:

```
m2 decap (server replies): tunnel(tun_id=0xff0003,src=10.6.80.116,dst=10.6.80.119,
                     geneve({class=0x102,type=0x80,len=4,0x40003/0x7fffffff}),flags(+key)),
                     ipv4(src=172.22.0.0/255.254.0.0,dst=172.20.0.70,proto=17,ttl=254,frag=no),
                     udp(src=4096/0xf000), packets:10,047,685,
                     actions:set(eth(...)),set(ipv4(ttl=253)),check_pkt_len(...),le(ct(zone=78,nat),recirc(...))

m0 ingress decap (sender packets): tunnel(tun_id=0xff0003,src=10.6.80.119,...),
                     ipv4(src=172.20.0.0/255.254.0.0,dst=172.22.0.127,proto=17,ttl=63,frag=no),
                     udp(src=16384/0xc000), packets:16,572,971, ...
```

Both directions cross the physical NIC inside geneve (`udp(dst=6081)` flows,
`genev_sys_6081` stats in the `GENEVE_IF` sections). The single-node dev
replication could only note "not applicable" here.

### 4. "all in softirq on a single CPU. That CPU saturates (high %si)"

`single` window, per-CPU `/proc/stat` deltas (96 CPUs per node):

| CPU | %usr | %sys | **%softirq** | %idle | who |
|---|---|---|---|---|---|
| **m2 cpu32** | 3.2 | 34.8 | **58.9** | **0.0** | sender's pinned CPU |
| **m0 cpu33** | 9.0 | 46.3 | **42.3** | **0.0** | server's pinned CPU |
| other 190 CPUs | ~0-4 | ~0.5-1 | ~0-6 | 84-97 | noise floor |

The node-tracer CSV shows cpu32 at **59.0 %si in every 5 s sample** — stable,
not transient. Placement is causal, not coincidental —
`evidence-single/cpu-placement-probe.txt`:

- `softnet_stat` deltas: the sender's pinned **cpu32 pulls ~148k pkt/s from
  the backlog** (≈ its own send rate) while cpu31/33/34 pull ~nothing;
- the sender's 152k pps egress is exactly the stream that saturates cpu32
  (0 % idle), because per-packet OVS processing for a `sendto()` runs in
  NET_RX softirq **on the CPU that executed `sendto()`** (RPS off).
- Caveat for future collectors: the `/proc/softirqs` NET_RX **event counter**
  for this stream is accounted on cpu33 (pinned+1, 166k/s) — a raise-accounting
  artifact. Trust `/proc/stat` %si + `softnet_stat` for placement, not
  per-CPU `/proc/softirqs` columns.

### 5. "while the container's reported CPU stays low"

Same window, `kubectl top pod` vs the real state of each pod's CPU:

| pod | reported | % of limit | actual state of its CPU |
|---|---|---|---|
| pctr-sender (m2) | **380m** | **19 %** of 2 cores | cpu32: 96.9 % busy, 0 % idle, **58.9 %si unreported** |
| pctr-server (m0) | **552m** | **13.8 %** of 4 cores | cpu33: 97.6 % busy, 0 % idle, 42.3 %si unreported |

Container metrics bill each pod only its threads' user+sys time (3.2+34.8 %
≈ 380m for the sender). The softirq that its own packets generate is
node-level and invisible to pod metrics — the regression mechanism: the app
cannot push faster *because* its CPU is busy doing the datapath's work
(152k pps is where the single thread tops out at 0 % idle).

### 6. "→ the drops at ~25% reported CPU symptom"

Receiver side, same window (server pod `Udp:` counters):

| | rate |
|---|---|
| delivered to socket (`InDatagrams`) | 96,804/s |
| **dropped at rcv buffer (`RcvbufErrors`)** | **55,505/s — 36.4 % of offered** |

Under `fanin` the single-threaded server falls far behind: **87.7 % (fault) /
88.2 % (baseline)** of ~660k pps dropped at rcvbuf while the server reports
504m — 12.6 % of its limit.

## Additional finding — the TTL knob: structurally real, performance-inert

The fault/baseline comparison (`evidence-RESULTS.md` table) is **within noise**
on every metric (lookups/s, masks/lookup, drops, throughput, reported CPU).
The *megaflow topology* does differ, and unlike the single-node dev result
("TTL fully wildcarded → knob inert"), cross-node TTL **is unwildcarded**:

- **FAULT (TTL=255)** replies occupy their own TTL bucket — post-conntrack
  egress on m0 matches `…,ttl=255,frag=no` and the decap on m2 matches
  `…,ttl=254,frag=no` (255 − 1 routed hop) — values **no ordinary pod traffic
  produces**:
  ```
  ipv4(src=172.22.0.127,dst=172.20.0.64/255.255.255.192,proto=17,tos=0/0x3,ttl=255,frag=no),udp(src=4096/0xf000)
  ```
- **BASELINE (TTL=64)** replies land in the common bucket everyone shares:
  `…,ttl=64,…` (post-ct) / `…,ttl=63,…` (decap) — same masks as all
  default-TTL pod-to-pod traffic.

So the README's "own megaflow vs common megaflow" mechanism is confirmed
structurally on the cross-node path; on this cluster it just doesn't deepen
the mask walk measurably (2.90 vs 2.85 hit/pkt on m0), because per-packet cost
is dominated by `ct+recirc` and the cluster's own mask-table depth.

## Reproduce

```bash
# from a machine that reaches the API VIP (via the supermicro-jumphost bastion)
export KUBECONFIG=<kubeconfig for api.ngc686.lab.local>
./repro.sh deploy && ./repro.sh tracer
./repro.sh single          # concentrated cross-node fault (TTL=255); check pods land on 2 nodes
./collect-node-evidence.sh evidence-single 60
./analyze-evidence.py evidence-single
./repro.sh fanin           # aggregate fault, then compare:
./collect-node-evidence.sh evidence-fault 60
./repro.sh baseline        # TTL=64
./collect-node-evidence.sh evidence-baseline 60
./repro.sh clean           # teardown (senders currently scaled to 0 on the cluster)
```

Raw evidence: `evidence-single/` (+ `cpu-placement-probe.txt`),
`evidence-fault/`, `evidence-baseline/`, `evidence-RESULTS.md`,
`evidence-analysis.txt`.
