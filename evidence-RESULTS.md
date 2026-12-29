# PCTR-107793 replication results — spoke.frntdeu1 (2026-12-29)

## Cluster

- OpenShift 5.0.0-ec.6 (Kubernetes v1.36.2), single node `spoke-master-0`
  (control-plane+worker, RHCOS 10, kernel 6.12.0-211.45.1.el10_2, CRI-O 1.36).
- CNI: **OVN-Kubernetes** (geneve port 6081, MTU 1400) — `ovnkube-node` 8/8 running.
- 48 CPUs, 30 GB RAM. No internal image registry, no perf on the node.

## Deployment adaptation (no registry available)

The manifests shipped with `REGISTRY_PLACEHOLDER` and expect a pushed image.
This cluster has no registry reachable for a custom build, but the node
caches `registry.redhat.io/ubi9/python-311:latest`, so:

- Deployments run that image (`imagePullPolicy: IfNotPresent` → zero pulls).
- `traffic_gen.py` / `node_tracer.py` are delivered via the `pctr-scripts`
  ConfigMap mounted at `/app` (`25-scripts-cm.yaml`). Same code as the image path.
- Tracer runs under a dedicated `pctr-node-tracer` SA with the `privileged`
  SCC (needs hostNetwork/hostPID); server + sender stay under `restricted`.

Load used (per README "Tuning the load"): RATE_PPS=150000, SEND_THREADS=6,
8 sender replicas, 21 source ports each, PKT_SIZE=1200, single-node
(no geneve encap possible; same-node OVS/conntrack path only).

## Fixes made to the replicator itself

1. `repro.sh`: `_check_registry`/`_sed_ttl` were defined *after* the `case`
   that calls them → every `deploy|fault|baseline` failed with
   "command not found" (exit 127). Moved definitions above the `case`.
2. `repro.sh` `_sed_ttl`: restarted server+senders simultaneously. Senders
   resolve the headless service once at startup and picked up the
   *terminating* server pod's IP (publishNotReadyAddresses keeps it in DNS),
   blasting ~4.4M packets at a dead pod IP. Now: roll server → wait for
   exactly one live endpoint → roll senders.
3. `node_tracer.py`: `/proc/softirqs` columns are `CPU0…` but `/proc/stat`
   rows are `cpu0…`; the case mismatch made `net_rx_rate`/`net_tx_rate`
   always 0. Keys now normalized to lowercase.

## Results

Load steady-state (~700k pkt/s aggregate offered, all pod-to-pod UDP/5000):

| metric                                   | FAULT (TTL=255) | BASELINE (TTL=64) |
|------------------------------------------|-----------------|-------------------|
| total NET_RX softirq (pkt/s)             | 703,559         | 697,064           |
| busiest CPU NET_RX (pkt/s)               | 16,539          | 16,744            |
| hottest CPU max %softirq                 | 16.5 %          | 16.2 %            |
| avg %softirq, 10 hottest CPUs            | 13.5 %          | 13.3 %            |
| node-wide softirq (CPU-cores of 48)      | 6.08            | 6.11              |
| server pod delivered datagrams           | 5,518,503       | 5,627,584         |
| server pod RcvbufErrors (drops)          | 59,338,734      | 57,520,915        |
| server container-reported CPU            | 649m (16% of its 4-CPU limit) | 646m |

## What reproduces

1. **Softirq datapath cost invisible to container metrics.** ~700k pkt/s of
   pod-to-pod UDP drives ~6.1 CPU-cores (12.7% of the whole 48-CPU node) of
   softirq — every packet walks `ct(zone=…,nat)` + `masked_flow_lookup` in
   the OVS kernel datapath — while the pods report only their userspace
   cost (senders ~1.62 cores each, server 0.65 cores).
2. **"Drops at low reported CPU" symptom.** The single-threaded Python server
   drops ~90.5–91.5 % of packets at its socket rcv buffer
   (`RcvbufErrors` ≈ 59M vs `InDatagrams` ≈ 5.5M) while its *reported* CPU
   is only ~16 % of its limit. Reported CPU says "mostly idle" while the
   node burns 12.7 % of total capacity on the same packet stream.

## What does NOT reproduce (and why)

1. **The "one CPU at 40–70 %softirq while others ~0" signature.** With
   8 sender pods × 6 threads = 48 sender threads on a 48-CPU node, the
   scheduler (and per-CPU veth RX processing) spreads the softirq almost
   perfectly evenly: every CPU shows ~15.6k pkt/s and 13–16 %softirq.
   The original signature arises from a *single-threaded* app (VGF)
   pushing all egress through one CPU; Python also caps the absolute
   rate (~700k pkt/s), so no single CPU saturates.
2. **The TTL=255 megaflow split (fault vs baseline).** Identical results
   within noise (see table). Direct evidence from `ovs-dpctl dump-flows`:
   the reply-direction megaflows for both TTL=255 and TTL=64 pod-to-pod
   traffic contain **no ttl field at all** — TTL is fully wildcarded:
   ```
   ipv4(src=10.128.0.216,dst=0.0.0.0/128.0.0.0,proto=17,frag=no),udp(src=4096/0xf000) → ct(zone=72,nat),recirc(...)
   ```
   TTL is only unwildcarded on *routed* paths that decrement it
   (e.g. pod→host-gateway→API-server TCP flows: `…ttl=64… → set(ipv4(ttl=63))`).
   So on this OCP 5.0.0-ec.6 single-node OVN-K datapath the TTL knob does
   not deepen the mask walk; the fault/baseline switch is inert here.
   It may still engage cross-node (geneve/routed) — not testable on 1 node.
3. **geneve encap cost** — needs ≥2 worker nodes; single node here.

## Artifacts

- `evidence-fault/` — heavy TTL=255 run: node softirq snapshots, tracer CSV
  tail, pod-top, server snmp/logs.
- `evidence-baseline/` — TTL=64 run, identical load, same capture set.
- Replicator deployed and RUNNING on the cluster in the **single (concentrated)**
  profile: 1 pinned sender + 1 pinned server + node tracer in ns `pctr-107793`,
  ~139k pkt/s offered — this is the configuration documented in
  `docs/replication-report.md`. Switch profiles with `./repro.sh fanin`, conditions
  with `./repro.sh fault` / `./repro.sh baseline`, stop the load with
  `oc scale deploy/pctr-sender -n pctr-107793 --replicas=0`, teardown with
  `./repro.sh clean`.
- `25-scripts-cm.yaml` is regenerated from the `.py` sources by every
  `./repro.sh deploy` — edit the scripts and re-deploy to ship new code.
