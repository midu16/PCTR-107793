# PCTR-107793 replication results — ngc686 lab (2026-12-30, `mno` branch)

## Cluster

- **3-node** bare-metal OpenShift **4.22.25** (Kubernetes v1.35.10), nodes
  `m0`/`m1`/`m2` `.ngc686.lab.local` (all control-plane+worker), reached through
  the `supermicro-jumphost` bastion (`master1`, 10.6.80.115; API VIP 10.6.80.120).
- Supermicro nodes: **96 CPUs, 128 GB RAM each**, RHCOS 9.8.20261123-0 (Plow),
  kernel `5.14.0-687.69.1.el9_8.x86_64`, CRI-O 1.35.12.
- CNI: **OVN-Kubernetes** (kernel datapath `system@ovs-system`, geneve port 6081,
  `genev_sys_6081`), pod subnets `172.20.0.0/23` (m2), `172.21.0.0/23` (m1),
  `172.22.0.0/23` (m0). RPS disabled on all queues; no `perf` on the nodes.
- Internal image registry: `managementState: Removed` → **no-registry deploy mode**
  (node-cached `registry.redhat.io/ubi9/python-311:latest` + scripts via the
  `pctr-scripts` ConfigMap, as on the dev-branch cluster).

**Multi-node matters**: unlike the single-node `dev`-branch run, senders and the
server are placed on *different* nodes, so every packet additionally pays
**geneve encap (sender node) + decap (server node)** — the one pipeline element
the single-node cluster could not exercise.

## How it was run (dev-branch framework)

1. `./repro.sh deploy && ./repro.sh tracer` — ns `pctr-107793`, server +
   senders + node-tracer DaemonSet (privileged SCC on its own SA).
2. `./repro.sh single` — concentrated fault (TTL=255): 1 pinned sender (m2) →
   server (m0), cross-node, unpaced single thread ≈ **152k pps**.
   Evidence: `evidence-single/` (60 s paired snapshots on both nodes +
   `cpu-placement-probe.txt`).
3. `./repro.sh fanin` — 8 senders × 6 threads @ 150k pps target spread over all
   3 nodes (anti-affinity), **FAULT TTL=255** → `evidence-fault/`.
4. `./repro.sh baseline` — identical load, **BASELINE TTL=64** →
   `evidence-baseline/`.

Each capture: 60 s paired node snapshots (`ovs-dpctl show`/`dump-flows`,
`/proc/softirqs`, `/proc/stat`, `nf_conntrack_count`, `ps PSR`, RPS settings,
geneve iface stats, tracer-CSV tail) on every node that runs a pctr pod, plus
pod-side UDP snmp deltas, `kubectl top pod`, pod logs, and the full per-node
tracer CSVs. Analysis: `./analyze-evidence.py evidence-single evidence-fault
evidence-baseline` (output saved in `evidence-analysis.txt`).

## Results — fan-in load, FAULT vs BASELINE

Sender pods were re-spread by the scheduler between runs (fault: 3/2/3 on
m0/m1/m2; baseline: 3/3/2), so per-node m1/m2 columns swap; cluster totals are
the comparable metric.

| metric                                     | FAULT (TTL=255)      | BASELINE (TTL=64)    |
|--------------------------------------------|----------------------|---------------------|
| aggregate offered (sender `OutDatagrams`)  | **660,587 pps**      | 663,443 pps         |
| server pod delivered (`InDatagrams`)       | 81,035/s             | 78,236/s            |
| server pod drops at rcvbuf                 | 579,552/s            | 585,208/s           |
| **drop rate at server socket**             | **87.7 %**           | 88.2 %              |
| server container-reported CPU              | 504m (12.6 % of its 4-CPU limit) | 499m |
| `masked_flow_lookup`s — server node m0     | 1,976,024/s          | 1,989,005/s         |
| `masked_flow_lookup`s — cluster total      | 3,290,247/s          | 3,369,664/s         |
| masks walked per lookup — m0               | 2.90                 | 2.85                |
| NET_RX softirq events — cluster total      | 1,973,675/s          | 2,006,357/s         |
| node-wide softirq (CPU-cores, 96 per node) | 8.17 (m0 4.32 + m1 1.56 + m2 2.29) | 8.29 (4.38 + 2.40 + 1.51) |
| upcalls to ovs-vswitchd (misses)           | ≤0.015 % of lookups  | ≤0.010 %            |

**Verdict on the TTL knob:** every performance metric is **within noise**
(±2 %, mostly sender-placement variance). The megaflow *topology* does differ
(see below), but on this datapath that neither deepens the mask walk
measurably nor changes throughput/drop behaviour.

## Results — concentrated single-flow fault run (`evidence-single/`)

One pinned Python thread (m2, cpu32) offered **152,185 pps** cross-node to the
pinned server (m0, cpu33):

| | sender (m2 cpu32) | server (m0 cpu33) |
|---|---|---|
| %usr / %sys / **%softirq** / %idle | 3.2 / 34.8 / **58.9** / **0.0** | 9.0 / 46.3 / **42.3** / **0.0** |
| container-reported CPU (`kubectl top`) | **380m** = 19 % of its 2-core limit | **552m** = 13.8 % of its 4-core limit |
| node-tracer CSV (5 s samples) | cpu32 avg **59.0 %si**, every sample | cpu33 ~42 %si |
| `masked_flow_lookup` rate (node) | 711,526/s | 706,641/s |
| masks walked per lookup | 7.45 | 2.97 |

- Server socket: 96,804/s delivered, **55,505/s dropped at rcvbuf (36.4 %)**.
- `cpu-placement-probe.txt`: `softnet_stat` proves the sender's packets are
  processed **on its own pinned CPU** (cpu32 backlog pulls ~148k pkt/s ≈ its
  send rate; cpu33 ~nothing). The `/proc/softirqs` NET_RX *event counter* for
  the stream is accounted one CPU off (cpu33, 166k/s) — a raise-accounting
  artifact; use `/proc/stat` %si + `softnet_stat` for placement.
- The saturation feeds back on throughput: cpu32 is 0 % idle, so the `sendto()`
  loop is starved by the softirq for its own packets — 152k pps is where the
  single thread tops out while sharing its CPU with its own packet processing.

## What reproduces (claim by claim)

1. **High-rate pod-to-pod UDP through the OVN datapath.** Headless-service
   resolution → server pod IP; 152k pps (single) / ~660k pps (fan-in), all
   UDP/5000, 1200 B.
2. **Every packet walks the OVS pipeline in-kernel.** Every megaflow carrying
   the stream executes `ct(zone=…,nat),recirc(…)` (see `UDP_FLOWS` sections);
   cluster-wide **3.3M `masked_flow_lookup`s/s** for ~660k pps + replies
   (≈5 lookups per packet end-to-end), 2.9–7.5 masks walked per lookup,
   upcalls ≈ 0.01 % (no ovs-vswitchd involvement), microflow-cache hit-rate
   61–73 %.
3. **geneve encap on cross-node — reproduced here (not testable on the 1-node
   dev cluster).** Sender-node flows build the tunnel
   (`tun_id=0xff0003`, `geneve({class=0x102,…})`), server-node flows decap and
   re-route (`set(ipv4(ttl=253))`, `check_pkt_len(...)`), both directions in
   the captured `UDP_FLOWS`.
4. **All in softirq on a single CPU that saturates at high %si while the
   container reports low CPU.** Sender's CPU: 58.9 %si + 34.8 %sys, **0 %idle**
   while `kubectl top` bills the pod 380m (~19 % of limit — the "~25 % reported
   CPU" symptom); server's CPU: 42.3 %si, 0 %idle, reported 552m (13.8 %).
5. **Drops at low reported CPU.** 36.4 % (single) to 87.7–88.2 % (fan-in) of
   packets dropped at the server socket rcvbuf while the server reports
   12.6 % of its limit.

## The TTL=255 megaflow question (fault vs baseline topology)

Unlike the single-node dev result (TTL fully wildcarded → knob inert), on this
**cross-node** datapath TTL **is unwildcarded** on routed/decapped paths:

- FAULT replies (TTL=255) get their own megaflows:
  `…proto=17,ttl=255…` (server-node post-conntrack egress) and
  `…proto=17,ttl=254…` (sender-node geneve decap) — a TTL bucket **only
  TTL=255-originated traffic can occupy** (255−1 routed hop).
- BASELINE replies (TTL=64) land in the **common bucket**
  (`…ttl=64…` post-ct, `…ttl=63…` after decap) shared with all ordinary
  default-TTL pod traffic — exactly the README's "shares the common megaflow".

So the README's megaflow-split mechanism is **confirmed structurally**
cross-node, but on this cluster it does **not** translate into a measurable
throughput/CPU regression (table above): the per-packet cost is dominated by
conntrack+recirc and the 2.9–7.5 mask walks per lookup that the cluster's own
traffic mix produces regardless of which TTL bucket the flow lands in.

## What does NOT reproduce

1. **A measurable TTL=255 performance penalty** (see above): own-megaflow
   confirmed, cost impact within noise.
2. **`perf top` symbols** (`masked_flow_lookup`, `nft_do_chain`,
   `__nf_conntrack_find_get`): `perf` is not present on these RHCOS nodes
   (same limitation as the dev cluster). The kernel-datapath counters above
   (`ovs-dpctl`) substitute for it.

## Cluster state after the run

Load **stopped** (sender Deployment scaled to 0) after evidence collection to
keep the lab usable; namespace `pctr-107793` left deployed with the server +
node-tracer (idle). Restart the load with `./repro.sh fanin` (or `single`),
tear everything down with `./repro.sh clean`.

## Artifacts

- `evidence-single/` — concentrated cross-node fault run + cpu-placement probe
- `evidence-fault/` — fan-in TTL=255 (all 3 nodes)
- `evidence-baseline/` — fan-in TTL=64 (all 3 nodes)
- `evidence-analysis.txt` — `analyze-evidence.py` output over all three runs
- `collect-node-evidence.sh` / `analyze-evidence.py` — collector + analyzer
  (multi-node aware; the dev-branch `collect.sh` covers the single-node case)
