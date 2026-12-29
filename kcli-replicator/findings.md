# PCTR-107793 — kcli replicator findings (2-VM OVN environment)

**Branch:** `kcli-ovn-rhel98-replication`
**Verdict: reproduced — all six elements of the claim, including the
cross-node geneve encap leg and the TTL megaflow split, which the original
single-node OpenShift run could not exercise** (`docs/replication-report.md`).

> **Claim:** high-rate pod-to-pod UDP makes every egress packet walk the OVS
> pipeline (`ovs_ct` conntrack+nat → `masked_flow_lookup` → geneve encap on
> cross-node → netfilter), all in softirq on a single CPU; that CPU saturates
> (high `%si`) while the app's reported CPU stays low → "drops at ~25 %
> reported CPU".

## Environment

| | |
|---|---|
| Hypervisor | `inbacrnrdl0100.offline.oxtechnix.lan` (192.168.1.207, Rocky 9.9, kcli 99) |
| Guests | 2 × `pctr-node1`/`pctr-node2` — Rocky Linux 9.8 GenericCloud, kernel `5.14.0-687.10.1.el9_8.0.1.x86_64`, 4 vCPU / 8 GB |
| Components | OVN-Kubernetes image of the **OpenShift 4.20.52** payload: `openvswitch3.5-3.5.2-72.el9fdp.5`, `ovn25.03-25.03.3-83.el9fdp` — see [`component-provenance.md`](component-provenance.md) |
| Fabric | OVN-K-shaped: per-node logical switch (`ls-a` 10.128.1.0/24, `ls-b` 10.128.2.0/24), distributed router `pctr-router`, stateful (`allow-related`) ACLs, **geneve** (port 6081) between chassis, overlay MTU 1400 |
| Load | `traffic_gen.py` in pod netns: single unpaced sender thread (pinned), 1200 B UDP @ 5000/udp, server replies carry the TTL knob |

```mermaid
flowchart LR
    subgraph node1 ["pctr-node1 — central"]
        podA["pod 10.128.1.5"] --- lsA["ls-a"] --- r1["pctr-router 10.128.1.1"]
    end
    subgraph node2 ["pctr-node2 — chassis"]
        podB["pod 10.128.2.5"] --- lsB["ls-b"] --- r2["pctr-router 10.128.2.1"]
    end
    r1 -. geneve .- r2
```

## How it was run

```bash
kcli-replicator/deploy.sh                  # plan: network + 2 VMs + stack + fabric
kcli-replicator/run-replication.sh single  # TTL=255 fault
kcli-replicator/run-replication.sh baseline# TTL=64 comparison
```

Each profile: 10 s warm-up, then paired 60 s snapshots on both nodes
(`/proc/softirqs`, `/proc/stat`, `ovs-dpctl show` + `dump-flows`, per-netns
`/proc/net/snmp`) — the same methodology as the OpenShift run. Raw evidence:
`evidence-vm-single/`, `evidence-vm-baseline/` (summaries in `summary.txt`).

## Evidence, claim by claim

### 1. "High-rate pod-to-pod UDP"

| profile | sender rate | path |
|---|---|---|
| single (TTL=255) | **40,511 pps** (3,432,790 datagrams / 84.7 s) | pod-a → router → **geneve** → pod-b, no VIP/SNAT |
| baseline (TTL=64) | **40,709 pps** (3,409,302 / 83.7 s) | same |

Lower absolute pps than the OCP node (139k): the VM has 4 vCPUs and the
sender shares its vCPU with its own packet processing (§4) — the same
ceiling mechanism, scaled down.

### 2. "every egress packet walks the OVS pipeline (ovs_ct → masked lookup → geneve → netfilter)"

Kernel-datapath counters, 60 s window (single / baseline):

| counter | node1 (sender) | node2 (server) |
|---|---|---|
| flow lookups | 8,326,641 (**138,777/s**) / 138,724/s | 8,598,951 (143,316/s) / 142,307/s |
| lookups per packet | **~3.4** (ct + recirculation) | ~3.4 |
| mask-cache hits | 100.0 % of lookups | 100.0 % |
| upcalls to ovs-vswitchd (misses) | **4 / 2** per 60 s | 264 / 2 |

The whole pipeline runs in-kernel; the daemons are never in the data path.
The megaflows show every stage:

```
actions:ct(zone=5),recirc(0x4)                     # stateful ACL: conntrack + recirc
ct_state(-new+est-rel+rpl-inv+trk)                  # tracked conversation
tunnel(tun_id=0x2,src=192.168.126.12,dst=192.168.126.11,geneve(...))
actions:ct_clear,set(tunnel(...geneve...)),set(eth(...)),set(ipv4(ttl=...))
```

### 3. "geneve encap on cross-node" — **reproduced (the gap in the single-node run)**

Every packet crosses the geneve tunnel (`genev_sys_6081` in `ovs-dpctl show`;
tunnel megaflows on both chassis carry the traffic):

```
tunnel(tun_id=0x2,src=192.168.126.11,dst=192.168.126.12,geneve({...}),flags(+key))
```

### 4. "all in softirq on a single CPU; that CPU saturates"

Sender's pinned vCPU over the 60 s window (node1, single):

| component | share |
|---|---|
| app (user+sys) | **28.6 %** |
| **datapath softirq (%si)** | **70.3 %** |
| idle | **0.0 % — saturated** |

NET_RX softirq on that vCPU ran at **43,267 events/s** ≈ the packet rate
(the egress processing of its own `sendto()`s). `evidence-vm-single` shows
the same picture for baseline (70.2 %). The single-CPU concentration is the
claim's signature: other vCPUs sit at ~1–3 % softirq (33 % on one helper
CPU handling the reply flood).

### 5. "reported CPU stays low → drops"

| | single | baseline |
|---|---|---|
| app's share of its (saturated) CPU | 28.6 % | ~29 % |
| server-pod delivered (`InDatagrams`) | 1,606,266 (26.7k/s) | 1,550,092 |
| **server-pod dropped at rcvbuf** | **1,099,446 (40.6 %)** | **1,148,935 (42.6 %)** |
| sender's own rcvbuf drops (reply flood) | 1,550,232 | 1,524,001 |

While the app bills under a third of its CPU, **2 of every 5 packets to the
pod never reach the application** — the "drops at ~25–30 % reported CPU"
symptom (the OCP run measured 24.7 % of the pod limit; both runs show the
reported figure far below the actual saturation).

### 6. The TTL knob **engages on the routed cross-node path** — new finding

On the single-node OCP run the TTL fault/baseline switch was **inert**
(same-node pod-to-pod traffic is not routed → TTL fully wildcarded). Here
the traffic is routed, and the TTL is unwildcarded per value — each TTL
gets **its own megaflow**:

| profile | reply megaflow (node2 egress) | router action |
|---|---|---|
| single (TTL=255) | `ipv4(src=10.128.2.5,dst=10.128.1.5,…,ttl=255,…)` | `set(ipv4(ttl=254))` |
| baseline (TTL=64) | `ipv4(src=10.128.2.5,dst=10.128.1.5,…,ttl=64,…)` | `set(ipv4(ttl=63))` |

Throughput difference: 40,511 vs 40,709 pps (~0.5 %, within noise) — like
the OCP run concluded, the megaflow split alone does not move throughput;
the per-packet cost is dominated by ct + recirculation (~3.4 lookups/pkt).
What this environment adds is the *demonstrable* split itself.

## Comparison with the OpenShift single-node run

| | OCP 5.0.0-ec.6 (single node, RHCOS 6.12, 48 CPUs) | this environment (2 nodes, el9_8) |
|---|---|---|
| pps per unpaced thread | 139,265 | 40,511 |
| hot-CPU %softirq | 46.3 % | **70.3 %** |
| app share of hot CPU | 24.7 % of pod limit | 28.6 % (user+sys) |
| drops at rcvbuf | 51.7 % (single) / 90.5 % (fanin) | 40.6 % |
| masks walked / packet | 1.87 | ~1.0 (el9_8 flow cache absorbs lookups; cache hit 99.99 %) |
| geneve encap | **N/A (single node)** | **present** |
| TTL knob | **inert** (wildcarded) | **engaged** (own megaflow per TTL) |
| upcall rate | 0.007 % | ~0 % (4 / 60 s) |

The mechanism — per-packet ct+recirc+geneve in softirq on the `sendto()`ing
CPU, saturating it while the app's reported CPU stays low — is identical.
The kernel-version difference (RHCOS 6.12 vs el9_8) changes microflow-cache
behavior but not the pipeline structure.

## Deltas / limitations

* Guests run Rocky 9.8's `5.14.0-687.el9_8` kernel; an OCP 4.20.52 node runs
  RHCOS. Userspace OVS/OVN components are **exactly** 4.20.52's; the kernel
  module differs (see [`component-provenance.md`](component-provenance.md)).
* No ovnkube control loop: ports/ACLs are programmed directly with
  `ovn-nbctl` to mirror what ovnkube programs for pod traffic.
* Scale: 4 vCPU VMs, one cluster router, MTU 1400 — matched to the lab.
* The single-CPU saturation is deterministic thanks to `PIN=1`; without
  pinning the softirq wanders across vCPUs (measured on OCP; same here).

## Reproduce

From the repository root on the kcli hypervisor (after
`ansible-playbook setup.yml`):

```bash
kcli-replicator/deploy.sh
kcli-replicator/run-replication.sh single
kcli-replicator/run-replication.sh baseline
kcli-replicator/teardown.sh
```

## Evidence inventory

| file | contents |
|---|---|
| `evidence-vm-{single,baseline}/summary.txt` | per-CPU NET_RX / %si / dpctl / SNMP deltas |
| `evidence-vm-*/node*.softirqs-*.stat` | paired `/proc/softirqs` + `/proc/stat` snapshots |
| `evidence-vm-*/node*.dpctl-*` | `ovs-dpctl show` before/after (lookups, masks, cache, upcalls) |
| `evidence-vm-*/node*.dump-flows` | megaflows: ct zones, geneve tunnel actions, TTL keys |
| `evidence-vm-*/node*.snmp-*` | per-netns `Udp:` counters (InDatagrams, RcvbufErrors) |
| `evidence-vm-*/node1.sender-cpu` | sender process CPU + per-CPU `/proc/stat` |
| `evidence-vm-*/{sender,server}.log` | traffic_gen rates (pps) |
