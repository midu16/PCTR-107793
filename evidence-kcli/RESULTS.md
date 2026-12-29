# PCTR-107793 replication results — kcli 2-VM environment (2026-12-30)

Raw evidence in this directory, captured by
`kcli-replicator/capture-evidence-kcli.sh` in the **same section-delimited
layout as `evidence-single/`** (the OpenShift single-node run), for two
paired 60 s windows:

* **fault** — TTL=255 (the VGF's self-written IP header)
* **baseline** — TTL=64

## Environment

* 2 × `pctr-node1` (central) / `pctr-node2` (chassis) on kcli — Rocky Linux
  9.8 GenericCloud, kernel `5.14.0-687.10.1.el9_8.0.1.x86_64`, 4 vCPU / 8 GB.
* OVN-Kubernetes components **exactly as shipped by OpenShift 4.20.52**
  (`openvswitch3.5-3.5.2-72.el9fdp.5`, `ovn25.03-25.03.3-83.el9fdp`), run as
  privileged containers — see `kcli-replicator/component-provenance.md`.
* OVN-K-shaped fabric: per-node logical switch + distributed `pctr-router` +
  stateful ACLs (`ct(commit)` per packet) + **geneve** cross-chassis, MTU 1400.
* Load: `traffic_gen.py` in pod netns (veth on `br-int`): one **unpaced,
  CPU-pinned** sender thread, 1200 B UDP, server replies carry the TTL knob.

## Results

| metric (60 s window) | fault (TTL=255) | baseline (TTL=64) |
|---|---|---|
| sender offered | 2,784,506 dgrams (**46,408 pps**) | 2,943,836 (**49,064 pps**) |
| arrived at server pod | 2,830,775 | 2,999,402 |
| **delivered to server app** (`InDatagrams`) | 1,121,109 | 1,627,649 |
| **dropped at server rcvbuf** (`RcvbufErrors`) | **1,709,666 (60.4 %)** | **1,371,753 (45.7 %)** |
| drops in the OVS datapath (`lost`) | **0** | **0** |
| ovs-vswitchd upcalls (misses) | 2 | 2 |
| flow lookups (node1) | 128,593/s (~2.8/pkt) | 147,674/s (~3.0/pkt) |
| sender's pinned vCPU | app 27.9 %, **softirq 71.7 %**, idle 0.0 % | app 29.0 %, **softirq 70.0 %**, idle 0.0 % |
| NET_RX on that vCPU | 46,013/s ≈ packet rate | 47,727/s |
| reply megaflow TTL | `ttl=255` → router `set(ipv4(ttl=254))` | `ttl=64` → `set(ipv4(ttl=63))` |

`node{1,2}-snapshots-*.txt` contain the full paired sections
(`OVS_DP_SHOW_{1,2}`, `SOFTIRQ_SNAP{1,2}`, `STAT_SNAP{1,2}`, `NF_CT_{1,2}`,
`PY_PROCS_{1,2}`, `RPS_CPUS`, `UDP_FLOWS`). The sender-side
`RcvbufErrors` (1.1–1.6 M per window) is the sender's *own* never-read
socket dropping the server's reply flood — by design of the generator.

## How much packet drop is happening?

* **45.7 %–60.4 % of the packets that reach the server pod are dropped at its
  socket receive buffer** in these two windows (across all four runs captured
  today: 40.6 %–60.4 % — the exact fraction tracks how fast the server
  happened to drain that window).
* The sender loses ~100 % of the server's replies at its own (never-read)
  socket — the sender is fire-and-forget by design.
* **Nothing is lost in the network or the datapath**: `ovs-dpctl` reports
  `lost: 0`, upcalls ≈ 2 per 60 s, and `arrived ≈ sent` at the server
  (~±2 % window-skew). Every drop is a kernel `RcvbufErrors` at the
  application boundary, not a geneve/OVS/conntrack loss.

## Is this normal, expected behaviour?

**Yes — for this workload, the drops are expected UDP behaviour and are
precisely the symptom PCTR-107793 replicates.**

* UDP has no flow control and no retransmission. A single-threaded Python
  app that does `recvfrom` + `sendto` per packet drains ~19–27k pps, while
  ~46–49k pps arrive; the kernel receive buffer (`rmem_default` ≈ 212 KB ≈
  ~180 × 1200 B packets) overflows and the kernel drops — counted as
  `RcvbufErrors`. That is by design under overload.
* The *anomalous* part — the reason this is a PCTR at all — is **why the app
  can't keep up while its reported CPU stays low**: its pinned vCPU is 0 %
  idle, with only ~28–29 % billed to the app and **70–72 % consumed by OVS
  softirq processing the app's own packets** (`ct` + recirc + geneve, ~3
  lookups/packet, all in-kernel). The OpenShift single-node run showed the
  same mechanism (46.3 %si, 51.7 % rcvbuf drops single / 90.5 % fan-in,
  "drops at ~25 % reported CPU").
* The TTL fault/baseline knob behaves as the README predicts **only on the
  routed cross-node path**: each TTL value lands in its own megaflow
  (`ttl=255→254` vs `ttl=64→63`). Throughput difference is within noise
  (~1–5 %), consistent with the OCP run's conclusion that the per-packet
  cost is dominated by conntrack + recirculation, not the megaflow split.

In short: **drops ≈ half the offered load at the receiving app, zero drops
in the fabric — the replication reproduces the reported condition, and the
drop magnitude is expected for an un-paced UDP flood into a single-threaded
receiver whose CPU is being eaten by its own datapath softirq.**

## Comparison with `evidence-single/` (OpenShift single-node run)

| | OCP 5.0.0-ec.6, single node, 48 CPUs | this environment, 2 nodes, 4 vCPU |
|---|---|---|
| offered pps (unpaced 1 thread) | 139,265 | 40,935–49,064 |
| hot-CPU %softirq / app | 46.3 % / 493 m of 2-core limit | 70–72 % / 28–29 % of the vCPU |
| rcvbuf drop share | 51.7 % (single), 90.5 % (fan-in) | 45.7–60.4 % |
| masks walked / packet | 1.87 (no flow cache) | ~1.0 (el9_8 flow cache, 99.99 % hit) |
| datapath lost / upcalls | 0 / 0.007 % | 0 / ≈0 |
| geneve encap | **not possible (single node)** | **present** |
| TTL megaflow split | **inert** (same-node, TTL wildcarded) | **engaged** (routed, per-TTL megaflow) |

## Reproduce

```bash
kcli-replicator/deploy.sh                        # environment
kcli-replicator/capture-evidence-kcli.sh         # this evidence directory
kcli-replicator/run-replication.sh single|baseline
kcli-replicator/teardown.sh
```
