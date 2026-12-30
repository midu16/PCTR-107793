# Incident report: OVN-Kubernetes pod-to-pod UDP throughput loss — single-CPU softirq saturation at low container-reported CPU

| Field | Value |
| --- | --- |
| Incident | `2026-12-30-ovnk-softirq-throughput` (production-reported case **PCTR-107793**, VGF) |
| Date | 2026-12-30 (opened, worked, and closed same day, UTC) |
| Severity | SEV3 (contained to lab load; production case reported, reproducible on demand) |
| Component | OVN-Kubernetes CNI (`ovnkube-node`) @ OpenShift 4.22.25 — ovn-kubernetes `c5a1a1ba`, OVN `26.03.4-70.el9fdp`, OVS `3.5.2-72.el9fdp.3`, kernel `5.14.0-687.69.1.el9_8` [00-incident.md header; 01-research.md §T] |
| Environment | `environments/private/ngc686.md` — lab cluster `api.ngc686.lab.local` (3 × 96-CPU nodes m0/m1/m2), kubernetes access via `oc --kubeconfig` wrapper; node-level via `oc debug node/<n>` |
| Classification | **`upstream-defect`** (primary) + two **`environment`** amplifiers (RPS/RFS-off softirq placement; cgroup metrics invisibility) [01-research.md §Classification] |
| Status | **fix-proposed** — Fix A validated to code level (build/tests/rollback dry-run), **not applied** to any target (needs image rebuild); Fix B **live-validated** red→green→rollback with user approval, then rolled back — target left as found [03-fix/fix.md, 03-fix/verification.md] |

## 1. Executive summary

- **Root cause**: OVN-Kubernetes' stock stateful fast path — its unconditional `allow-related` management-port ACL on every node switch (commit `385ca6bab`, 2020) plus OVN's 20.09 all-packets LB conntrack hint — makes every pod-to-pod packet pay ≥2 conntrack lookups + recirculated re-lookups (~6.6 µs softirq CPU/packet), with zero network policies [00-incident.md §Root cause; 01-research.md §A, §Classification].
- **Classification**: `upstream-defect` primary; two `environment` amplifiers are required for the failure shape: RPS/RFS-disabled softirq placement concentrates the cost on the workload's own CPU, and cgroup container-CPU accounting makes the saturation invisible to every standard metric [01-research.md §Classification].
- **Replicator**: one command, deterministic — RED exit 1 with four assertions (A1–A4) holding, run-to-run within 1.5%; `--counterfactual` (load off, config constant) collapses the whole signature, exit 0 [02-replicator/README.md, run-red.txt, run-counterfactual.txt].
- **Fix status (honest)**: Fix A (`--enable-stateless-mgmt-port-acl`, default-off) validated to code level only — apply/build/10 ginkgo specs incl. 4 new/reverse-apply rollback — **not applied** (requires image rebuild); its bound is documented: the LB-driven ct hint remains on OCP switches, so lookups/pkt ≤2 needs an ovn-org follow-up. Fix B (RPS on the two hot veths) executed live with explicit user approval: red→green→rollback→red-again; **rolled back**, platform and workload left as found [03-fix/fix.md §Application record; rps-execution-transcript.txt].
- **Verification**: Fix B GREEN flipped via assertion A2 — sender pps ceiling +58 % (156k→247k), cpu32 %si 59.16→22.27, reported CPU 382m→730m (invisibility gone); A3/A4 stayed red exactly as predicted (RPS is the amplifier fix, not the upstream-defect fix) [03-fix/out-rps/state.env: GREEN_RC=0, RED2_RC=1].

## 2. Symptom and impact

Under high-rate pod-to-pod UDP through the default OVN-K pod network (replicator: ~152k pps single-flow, ~664k pps 8-sender fan-in, 1200 B, TTL=255), the OVN-K datapath concentrates all per-packet processing in softirq on the CPU that originates the traffic [00-incident.md §Symptom]:

- Sender's pinned CPU: **58.9 %softirq + 34.8 %sys, 0 %idle** at 152,185 pps, while `kubectl top` reports the pod at **380m = 19 % of its 2-core limit** (replicator red run: 58.59 %si, 386m = 19.3 %) [00-incident.md §Symptom; 02-replicator/run-red.txt:34-36].
- Single-threaded receiver drops **36.4 % (single-flow) to 87.7–88.2 % (fan-in)** of packets at its socket rcvbuf while reporting ~13 % of its CPU limit (fan-in: 505m = 12.6 % of a 4-CPU limit) [00-incident.md §Symptom; evidence/service-scan-pod-udp.txt:3,8].
- Fan-in service scan (34 s window): offered ≈ 664,442 pps; delivered 80,206/s; `RcvbufErrors` 584,236/s (**87.9 % drop ratio**); every `InErrors` is a `RcvbufErrors`; **zero** kernel backlog/NIC drops anywhere (`softnet_stat dropped=0, time_squeeze=0` on all nodes) [00-incident.md §Service scan].
- Node-wide cost: **8.13 softirq CPU-cores cluster-wide** (~2.8 % of 288 CPUs) for ~745k pps both directions ≈ **10.9 µs softirq CPU per packet end-to-end**; single-flow concentration: **6.6 µs/packet on the `sendto()` CPU** [00-incident.md §Resource scan].
- ~88 % of the receiver node's inbound datapath work is spent on packets discarded at the last step [00-incident.md §Root cause step 4].

**Impact**: lab-contained (nodes stay `Ready`, no platform degradation; loss is continuous while the load runs). Production-reported case PCTR-107793 (VGF): a single-threaded high-rate UDP workload loses 36–88 % of its traffic with its metrics showing "mostly idle"; ongoing and reproducible on demand, not spreading [00-incident.md §Triage]. **SLOs do not exist for this lab environment** (not established in any artifact), so error-budget burn is not computable; impact is quantified by the measured loss ratios and softirq CPU cost above. Affected-users × duration: for the lab, the synthetic workload during the incident-day windows (34 s service-scan window, 45 s replicator windows); for production, the reported case's duration is **not established** in these artifacts.

## 3. Environment and access manner

- OpenShift 4.22.25 (Kubernetes v1.35.10), 3 × supermicro nodes (control-plane+worker), 96 CPUs / 128 GB each, RHCOS 9.8.20261123-0, kernel 5.14.0-687.69.1.el9_8, CRI-O 1.35.12 [00-incident.md §Environment].
- CNI: OVN-Kubernetes, zone-based (per-node northd/nbdb/sbdb), **local** gateway mode (`--gateway-mode local --gateway-interface br-ex`), geneve port 6081, cluster MTU 1400, `EnableStatelessNetPol:false`, `EnableUDPAggregation:true`, single-stack IPv4, ipsec Disabled; OVS kernel datapath `system@ovs-system`, OVS 3.5.2-72.el9fdp.3; **RPS disabled on all interfaces** (`rps_cpus=0` on 6,602 queues); **no `perf` on nodes** [00-incident.md §Environment, §Runtime configuration pinned].
- ovnkube-node DaemonSet image digest `…@sha256:0c1d0672…d8f5` identical on all containers; stock DS/config — **no target drift** [00-incident.md §Runtime configuration pinned; 01-research.md §Local vs upstream@ref drift].
- Access manner: `env KUBECONFIG=/tmp/opencode/kubeconfig-ngc686 oc --kubeconfig … CMD`; node-level via `oc debug node/<n> -q -- chroot /host /usr/bin/bash -c 'CMD'` — all commands bounded, read-only against the platform; workload operations in ns `pctr-107793` explicitly pre-approved by the user [00-incident.md header; 02-replicator/run.sh:23-26].
- Replicator workload: ns `pctr-107793` (pctr-server, pctr-sender, pctr-node-tracer DaemonSet), driven by the PCTR-107793 repo-root replicator (`repro.sh`, `traffic_gen.py`); pre-swarm confirmation runs live in repo-root `evidence-single/`, `evidence-fault/`, `evidence-baseline/`, `evidence-RESULTS.md`, `docs/replication-report.md` [00-incident.md §Symptom].

## 4. Evidence and timeline

Timestamps are the `date -u` stamps recorded in the artifacts. **Clock caveat**: the analysis machine's clock runs ~UTC+1 ahead of true UTC; absolute times carry ±1 h uncertainty, but every rate is a same-clock delta and the relative order is unaffected [00-incident.md §Timeline; 02-replicator/README.md §What is real vs approximated].

| Time (UTC, machine) | Correlation ID | Event | Source |
| --- | --- | --- | --- |
| 2026-12-17 09:31 | — | Cluster installed (OCP 4.22.25); last platform churn ended 2026-12-22 14:39:55Z, 8 days before onset — change-first: nothing changed near onset | 00-incident.md §Timeline, §Scans; evidence/ovnkube-node-inventory.txt:461-463,482 |
| 2026-12-30 07:43–07:54 | evidence-single/-fault/-baseline | Pre-existing confirmation runs: signature measured (58.9 %si sender CPU; 36–88 % drops) | 00-incident.md §Timeline; repo `evidence-*/`, `evidence-RESULTS.md` |
| 2026-12-30 ~08:05 | — | Replicator load stopped (senders scaled 0) | 00-incident.md §Timeline |
| 2026-12-30 08:17:45–08:18:39 | deploy/pctr-sender (8 replicas) | Incident opened; fan-in load (8 senders, TTL=255) regenerated per user request; all senders Running | 00-incident.md §Timeline (UTC restatement); evidence/load-regen.txt:1,24 |
| 08:21:52–08:23:23 | pctr-server-58ff88964-klkd7 (m0) | Workload state + platform inventory pinned (pods Running, 0 restarts; server 507m; nodes 6–11 % CPU) | 00-incident.md §Timeline; evidence/workload-state-on.txt:1,30-36 |
| 08:23:21–08:23:55 | server UDP snmp t0/t1 | Service scan (34 s): delivered 80,206/s, dropped 584,236/s at rcvbuf (87.9 %) | evidence/service-scan-pod-udp.txt:1-11 |
| 08:23:46–08:23:58 | m0/m1/m2 paired snapshots | Resource scan (12 s): 8.13 softirq cores cluster-wide; 3.30M OVS lookups/s; upcalls ≤0.01 %; RPS=0 on 6,602 queues | evidence/node-scan-analysis.txt:3-114 |
| 08:26:46 | deploy/pctr-sender | Counterfactual: scaled 8→0 (pre-approved) | evidence/loadoff-scale.txt:1-4 |
| 08:27:32–08:28:05 | — | Load-off scans: softirq 0.31 cores; lookups 22,029/s; server UDP counters frozen (0 delivered, 0 dropped) | evidence/node-scan-analysis-loadoff.txt:5-110; evidence/loadoff-service-scan.txt:2-4 |
| 08:28:28–08:29:24 | deploy/pctr-sender 0→8 | Load restored; exact signature returns (85.4k delivered/s, 87.5 % dropped); cluster left as found (fan-in RUNNING) | evidence/load-restore.txt:1,13-14 |
| 09:06:43–09:08:15 | sender pctr-sender-69c897f565-57v7k @ m2/cpu32; server pctr-server-69fb5fdfd9-ctrh6 @ m0 | **Replicator RED run**: exit 1, A1–A4 all PASS (145,525 pps; 58.59 %si; 386m; 35.40 % drops; 4.83 lookups/pkt) | 02-replicator/run-red.txt:20,34-46 |
| 09:08:21–09:09:30 | cpu32 @ m2 (previously hot) | **Replicator counterfactual**: exit 0 — %si 0.00, lookups 6,134/s, 0 drops; mechanism proven | 02-replicator/run-counterfactual.txt:17-31 |
| 09:26:24 | .upstream/ovn-kubernetes @ c5a1a1ba | Fix A local validation: apply + build + 10 ginkgo specs (4 new) + config tests + reverse-apply rollback dry-run, all PASS | 03-fix/validation-local.txt:1-34 |
| 09:29:44–09:31:22 | veth c0322774e5c75c1 @ m2; 56c6ecece49b62e @ m0 | **Fix B live cycle begins** (user-approved): RED baseline via replicator (exit 1, 4.70 lookups/pkt) | 03-fix/rps-execution-transcript.txt:2-17 |
| 09:31:39–09:31:44 | both veths, mask `ffffffff,fffffffe,ffffffff` | APPLY: rps_cpus written on the two hot host-side veths (approval-gated /sys write); verified; softnet drops 0 | 03-fix/rps-execution-transcript.txt:19-26 |
| 09:31:50–09:32:44 | cpu32 @ m2 | **GREEN measurement**: exit 0 — pps 247,440; %si 22.27; reported 730m; 3.50 lookups/pkt; softnet drops 0 | 03-fix/rps-execution-transcript.txt:28-38; 03-fix/out-rps/state.env (GREEN_RC=0) |
| 09:34:55–09:35:00 | both veths | ROLLBACK: saved baseline masks restored; readback verified all-zero | 03-fix/rps-execution-transcript.txt:40-44 |
| 09:35:00–09:35:51 | cpu32 @ m2 | **RED-again**: exit 1 — pps 156,440; %si 59.16; 382m; 38.66 % drops; 4.54 lookups/pkt — RPS was the only variable | 03-fix/rps-execution-transcript.txt:46-55; 03-fix/out-rps/state.env (RED2_RC=1) |
| 09:35:51+ | ns pctr-107793 | Fan-in load restored (8/8 senders); platform left as found (rps_cpus all-zero) | 03-fix/rps-execution-transcript.txt:57-74 |
| 2026-12-30 (this phase) | — | `report.md` consolidated (phase 5) | this file |

## 5. Root cause

**Proximate cause — trigger → mechanism → observable failure** (every link cited in 00-incident.md §Root cause):

1. **Trigger** — a high-rate single-source pod-to-pod UDP stream (fan-in: 8 senders × ~85k pps = 664k pps aggregate, or single-flow: one pinned thread at 152,185 pps) plus a 1:1 reply stream, through the default OVN-K pod network (headless service → pod IP; no service VIP, no SNAT) [00-incident.md §Root cause 1].
2. **Per-packet in-kernel pipeline (by design)** — every packet, in every direction, on every node it visits: megaflow lookup → `ct(zone=<per-port-pair>,nat)` → `recirc()` → second lookup → route; cross-node packets additionally get geneve encap on the egress node and decap + re-ct on the ingress node. Every sampled UDP megaflow carries `ct(zone=…,nat),recirc(…)` (e.g. `in_port(25) … actions:ct(zone=38,nat),recirc(0x1506cb)`, 22,967,250 packets [evidence/m0.loadon-node-scan.txt:2924]). Aggregate: **3.30M lookups/s for ~745k pps ≈ 4.4 megaflow lookups per packet end-to-end**, 2.07–2.65 masks walked per lookup, upcalls ≤0.01 % — the whole pipeline is in-kernel [00-incident.md §Root cause 2].
3. **CPU placement of the work** — with RPS disabled on every queue of every interface on all 3 nodes (6,602 queues, all `rps_cpus=0`), per-packet processing runs on the CPU that raised the packet: for pod egress, the CPU that executed `sendto()`; for inbound, the RSS-chosen mlx5 IRQ CPU. Egress placement proven directly: the pinned sender's cpu32 processes ~148k pkt/s ≈ its own send rate while cpu31/33/34 process ~nothing [00-incident.md §Root cause 3; repo `evidence-single/cpu-placement-probe.txt:13-18`].
4. **Saturation and starvation** — per-packet cost ≈ **6.6 µs of CPU**: one core fully consumed at 152,185 pps (0 %idle, 58.9 %si + 34.8 %sys); the sender thread competes with the softirq for its own packets → tops out at 152k pps; the single-threaded receiver competes with the softirq for its own replies → drains 80–97k/s against 152k–664k offered → socket rcvbuf fills → kernel drops: **36.4 % / 87.9 % RcvbufErrors**, after every dropped packet already paid the full datapath cost. No backlog/NIC drops anywhere, so link-level metrics stay green [00-incident.md §Root cause 4; evidence/service-scan-pod-udp.txt:3,8].
5. **Invisibility** — softirq time is accounted per-CPU in ksoftirqd/interrupt context, never to the pod's cgroup: sender 380m (19 % of limit), server 505m (12.6 %) while the CPUs they run on are 92–100 % busy; node metrics dilute the same cost over 96 CPUs (9 %/11 %/6 %). Every dashboard an operator watches says "healthy" — the reported production symptom [00-incident.md §Root cause 5].

**Confidence: high** for the mechanism (H1 enabled by H2): every link evidenced on the live target, clean load-off counterfactual (−96 %/−99.3 % with all platform config constant), eight competing explanations eliminated with recorded negative evidence in the 10-row Hypothesis Matrix, and the leading hypothesis survived four explicit refutation attempts [00-incident.md §Hypotheses, §Confidence].

## 6. Upstream trace

Full TRACE at pinned refs in `01-research.md` (`.upstream/` clones, gitignored, hashes recorded for re-creation):

| Repo | Pinned ref | Verified commit | Note |
| --- | --- | --- | --- |
| ovn-kubernetes | `c5a1a1ba2d92defe6245caaa342cb021ba311fd3` (release payload) | same; 2026-11-13, release-4.22 | on `origin/release-4.22`; `v0.3.11-12117-gc5a1a1ba2` |
| ovn | `v26.03.3` | `4c5118fc40d5…` (2026-09-18) | closest upstream tag to target's RHEL-internal `26.03.4-70.el9fdp` — **recorded approximation** (upstream `v26.03.4` does not exist) |
| ovs | `v3.5.2` | `774b5c70dd3e…` (2025-08-29) | matches target train `3.5.2-72.el9fdp.3` |

Trace chain (13 rows in 01-research.md §E; essential links):

| Observed | Upstream@ref | Design intent | Divergence |
| --- | --- | --- | --- |
| Every pod-egress megaflow carries `ct(zone=38,nat),recirc` [m0.loadon-node-scan.txt:2924] | ovn-northd.8.xml:575-600; northd.c:6800-6818 @ ovn v26.03.3 — pre-ACL hint `ip → reg0[0]=1` whenever the switch is stateful | ct lookup before the ACL stage | **none — stock behavior** |
| Only ACL on the failing switch is `to-lport 1001 (ip4.src==172.22.0.2) allow-related [tier 2]` [nb-acl-list-m0.txt:1] | `addAllowACLFromNode` [base_network_controller_policy.go:333] @ ovn-k c5a1a1ba; **introducing commit `385ca6bab`** (2020) | allow node→pod traffic with implicit reply tracking | **none — the stateful verb is the root design choice** |
| LB hint fires for every packet too (16 service LBs on the switch) | ovn-northd.8.xml:620-652 — **OVN 20.09 decision** | un-DNAT invalid reply packets for LB correctness | none — an OCP node switch always has LBs |
| Second ct per packet in the out-port zone; `recirc` after every ct (4.4 lookups/pkt) | ofproto-dpif-xlate.c:291-316 @ ovs v3.5.2 | ct changes packet metadata; pipeline must restart | none |
| All work on sendto()/IRQ CPU; `rps_cpus=0` on 6,602 queues | kernel scaling docs; Red Hat IBM Z MCO pattern | kernel default: same-CPU processing; steering is opt-in | **environment default, not drift** |
| Pod reports 12–19 % CPU while its CPU is 92–100 % busy | kernel cgroup CPU accounting excludes softirq | container accounting contract | **environment/observability gap** |

**Introducing commit** (no `git bisect` — no known-good ref exists; the behavior is the stock fast path at every ref): the stateful management-port ACL was introduced by ovn-kubernetes commit **`385ca6bab`** — *"ovn: add allow-from-node ACL when adding management port"*, Dan Williams, 2020-01-26 — with the `allow-related` verb already present; the all-packets LB hint dates to the **OVN 20.09** decision (rationale in `ovn-northd.8.xml:620-652`) [01-research.md §Bisect].

**Classification** [01-research.md §Classification]: **`upstream-defect`** primary — a design-level performance defect (not a correctness bug) at the pinned refs: OVN-K unconditionally provisions a stateful `allow-related` mgmt-port ACL on every node switch, OVN's pipeline sends all IP packets through conntrack whenever any stateful ACL or any LB exists, and an OpenShift node switch always has both. No configuration removes it at this ref. Rejected alternatives, argued: `version-skew` (all components ship in one payload image; no drift), `local-divergence` (target is stock; RPS=0 is the documented default), `usage-violation` (upstream ships a feature gate explicitly aimed at "containers that transmit lots of small UDP packets" — this usage is anticipated). Two **`environment`** amplifiers are necessary for the observed failure shape: (1) RPS/RFS-off softirq placement; (2) cgroup-based container CPU accounting invisibility. Without the upstream per-packet cost the amplifiers are inert (load-off floor: 0.31 softirq-cores).

**Corroboration** (upstream's own record): Red Hat FDP-1394 states the all-packets-to-ct precondition; the Apr 2021 ovs-dev `allow-stateless` series was explicitly motivated by this cost; the 2025 ovs-dev series confirms the dual ingress+egress ct lookup; NVIDIA GeForce NOW's production OVN-K deployment must opt into stateless ACL policies for high-rate UDP; Kube-OVN docs measure the same ct+recirc overhead (~20 %); David Ahern's "XDP vs OVS" documents the same single-CPU softirq placement. **No existing OCPBUGS ticket matches the full signature** (single-CPU softirq saturation at low container-reported CPU with UDP rcvbuf drops) — recorded as a gap: this appears to be an unreported combination [01-research.md §C].

## 7. Local replicator

One command, deterministic, isolated (workload ops in ns `pctr-107793` pre-approved; the platform is only read):

    ./run.sh                  # RED reproduction      -> exit 1 = signature present
    ./run.sh --counterfactual # mechanism necessity   -> exit 0 = collapse confirmed

[02-replicator/run.sh:20-21; README.md §Run]

- **RED** (measured 2026-12-30T09:06:43Z, exit 1): sender pps ceiling 145,525; cpu32 %si=58.59 + %sys=35.90, %idle=0.00 (busy 100 %); reported 386m = 19.3 % of limit; drop ratio 35.40 %; 4.83 lookups/packet (upcalls 36.9/s). All four assertions hold: **A1** pinned-CPU saturation (%si ≥ 40 OR busy ≥ 95/idle ≤ 0.5), **A2** invisible to container metrics (≤ 25 % of limit), **A3** receiver rcvbuf drops (≥ 30 %), **A4** per-packet datapath work (≥ 3 lookups/pkt); sanity floor 20k pps [02-replicator/run-red.txt:33-46; README.md §Red criteria].
- **Determinism**: thresholds sized to irreducible variance with margins 18.6 pt / 114 mCPU / 5.4 pt / 1.8; an earlier full capture measured 59.29 %si / 147,031 pps / 35.11 % / 4.80 — **every metric within 1.5 %** of the red run [02-replicator/README.md §Red criteria]. Both observed runs landed on m2/cpu32 after exactly one reschedule [README.md §What is real vs approximated]. Runtime: 92 s red / 70 s counterfactual (the 45 s assertion window meets the playbook's under-a-minute target; the deploy+`oc debug` boot shell does not — documented delta) [README.md].
- **Counterfactual (mechanism proof)**: senders scaled to 0 (pre-approved), same window shape, same previously-hot CPU: %si 58.59 → **0.00**; sender-node lookups 703,460/s → **6,134/s**; receiver 0 offered / 0 dropped — all platform config constant. Removing the trigger removes the failure: necessity, not just occurrence [02-replicator/run-counterfactual.txt:17-31].
- **Minimization** (shrink record in README.md §Minimization): 8 senders × 6 threads @660k pps → 1 sender × 1 thread, unpaced, pinned (~145–152k pps) → clean single-CPU signature; TTL=64 vs 255 within ±2 % on every metric (TTL shrunk out of the causal set); same-node variant dropped (cross-node placement exercises the geneve hop, ~2 of the 4.8 lookups/packet).
- **`EnableUDPAggregation` non-engagement bound**: the feature is `true`, all userspace knobs correctly in place on the hot veth (`rx-gro`, `rx-udp-gro-forwarding`, `gro_flush_timeout=50µs`), no disable warning in logs — yet 4.83 lookups/packet proves aggregation never engages. Upstream's own kernel floor is "5.15 or RHEL 8.5" vs the target's 5.14.0-687.el9; whether el9 5.14 carries the veth-NAPI backport is **not observable read-only** — recorded bounded gap; `lookups/packet` is the detector if a future change makes it engage [02-replicator/README.md §GRO verification].

## 8. Fix

Two fixes, one per classification [03-fix/fix.md]:

- **Fix A (`upstream-defect`, primary) — `fix.patch` against `ovn-kubernetes@c5a1a1ba`**: adds a default-off feature gate `--enable-stateless-mgmt-port-acl` (`EnableStatelessMgmtPortACL`, default **false** = zero behavior change). When enabled, `addAllowACLFromNode` provisions the per-node management-port ACL with OVN's `allow-stateless` action instead of `allow-related`, following the in-repo `EnableStatelessNetPol` pattern. Three files touched: config wiring, verb selection, and policy tests (expected-ACL helper parameterized + **4 new ginkgo specs**: create-stateless and update-stateful→stateless, ipv4+ipv6 — the update spec exercises the upgrade path via the mutable `action` field) [03-fix/fix.md §Change].
  - **Honest bound**: an OpenShift node switch also carries the cluster's service LBs, and the LB hint (`ip → reg0[2]=1` → `ct_lb_mark`) is emitted unconditionally per the OVN 20.09 decision. Fix A removes the ACL-driven per-packet hints and the node→pod egress ct, **but the LB-driven ct on pod-to-pod paths remains** until OVN (northd) changes — so the coordination bundle's "lookups/pkt ≤ 2" green criterion **cannot be met by Fix A alone** on an OCP-shaped cluster. That piece belongs to ovn-org/ovn and is carried in `upstream-pr.md` as the explicit upstream relationship [03-fix/fix.md §Rationale; 03-fix/upstream-pr.md].
  - **Known trade (why it is gated)**: with the gate on, pod→node replies no longer carry implicit allow-related permitting under default-deny **egress** NetworkPolicies — clusters relying on that implicit path must add explicit egress allows [03-fix/fix.md §Risk; upstream-pr.md].
  - **Status**: validated to code level only; **NOT applied to any target** — application requires a rebuilt ovnkube payload image, which the user excluded; recommended path is to land upstream and consume the backport rather than carry a fork [03-fix/fix.md §Application].
- **Fix B (environment amplifier 1) — `rps-validate.sh`**: reversible RPS enablement on the two hot host-side pod veths (`rps_cpus` masks covering all 96 online CPUs **except** each pod's own hot CPU; RFS stays 0). Plan mode by default; `--approved` executes the full red→apply→verify→measure→rollback→verify→measure cycle [03-fix/fix.md §Change, §Application].
- Amplifier 2 (cgroup accounting invisibility) is not fixable in component code; addressed by detectability (§10) [03-fix/fix.md].
- Alternatives considered and rejected with reasons: NB option `enable-stateless-acl-with-lb` (does not remove the all-IP hint; re-adds an egress ct pass; changes `ct.inv` drop semantics), `EnableStatelessNetPol`/acl-stateless annotations (only affects real netpols; zero exist), scoping LBs out of node switches (OVN northd behavior; out of repo), `EnableUDPAggregation` (already on; kernel-floor blocked), RPS on br-int/geneve/uplink (inert or platform-wide blast radius), workload scaling (workaround, not a fix) [03-fix/fix.md §Alternatives].

## 9. Verification

**Fix A — local (clone-side) validation**, all captured in `03-fix/validation-local.txt` (2026-12-30T09:26:24Z, substrate `.upstream/ovn-kubernetes@c5a1a1ba`, go1.26.5):

| Step | Result | Anchor |
| --- | --- | --- |
| `git apply --check` against pristine ref | PASS | validation-local.txt:8-9 |
| apply + `gofmt -l` (3 files) | clean | :11-13 |
| `go build ./...` full tree | PASS | :15-16 |
| ginkgo focus `AllowFromNode` | **10 of 523 specs PASS** = 6 pre-existing + 4 new | :18-20 |
| `pkg/config` tests (flag + gcfg wiring) | PASS | :22-23 |
| rollback dry-run: reverse-apply → pristine → rebuild | PASS; tree byte-identical to defect state; re-apply then final revert — clone left pristine | :25-34 |

Not established for Fix A: **datapath red→green** (needs a rebuilt ovnkube image + DaemonSet rollout — not executable under the user's constraint; expected observable on LB-free switches: pre-ACL hint flows disappear, `lookups/pkt` 4.83 → ≤2) and the **reply-regression e2e** under default-deny egress policies (open validation item carried in the PR draft) [03-fix/verification.md].

**Fix B — live red→green→rollback→red-again**, executed with explicit user approval 2026-12-30 09:29:44–09:36 UTC through the ngc686 environment wrapper on nodes m0+m2 (sender veth `c0322774e5c75c1`@m2, server veth `56c6ecece49b62e`@m0), full transcript `03-fix/rps-execution-transcript.txt`, raw cycle data `03-fix/out-rps/` (`rps-baseline.env` all-zero, `apply/`, `rollback/`, `state.env`) [03-fix/fix.md §Application record]:

| metric | RED baseline (RPS off) | GREEN (RPS on) | RED again (rollback) |
| --- | --- | --- | --- |
| sender pps ceiling | 145–156k | **247,440 (+58 %)** | 156,440 |
| sender cpu32 %softirq | ~59 | **22.27** | 59.16 |
| sender cpu32 %sys | ~35 | 57.84 (userspace sendto loop) | 34.86 |
| sender reported CPU | 382–386m | **730m (36.5 % of limit — visible)** | 382m |
| receiver delivered/dropped | ~95k/60k (38.7 %) | 120k/127k (51.4 %) | 96k/61k (38.7 %) |
| lookups/pkt (sender node) | 4.54–4.70 | 3.50 | 4.54 |
| softnet drops | 0 | 0 | 0 |

- **GREEN flipped via A2** (the harness declares RED only when all four assertions hold): with softirq steered off the pod's own CPU, the container's reported CPU rose to 36.5 % of limit — the invisibility symptom disappears and the pps ceiling rises 58 %. A1's %si clause collapsed (22.27 < 40) though its busy/idle clause still held (the freed CPU was immediately consumed by the sendto loop); **A3/A4 stayed assertion-red exactly as predicted** — RPS does not fix the upstream ct+recirc defect (3.50 lookups/pkt, still ≥ 3) nor the receiver's single-thread limit (drop ratio rose with the higher offered rate) [03-fix/fix.md §Application record; rps-execution-transcript.txt:28-38].
- **Rollback**: exact per-queue baseline restored and verified by readback (all-zero); the full signature returned after rollback — **RPS was the only variable** (mechanism proof at the fix level). Platform and workload left as found: rps_cpus restored to baseline, fan-in load RUNNING, nodes Ready [rps-execution-transcript.txt:40-74].
- Exit codes recorded: `GREEN_RC=0`, `RED2_RC=1` [03-fix/out-rps/state.env]. Softnet drop counters stayed 0 in every window — no backlog-pressure side effect [rps-execution-transcript.txt:25,38].

## 10. Recommendations and prevention

### Action items (blameless; owners and dates filled by the owning team)

| # | Class | Action | Source artifact | Owner | Due | Status |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | detect | Per-CPU softirq-skew alert: `avg_over_time(rate(node_cpu_seconds_total{mode="softirq"}[2m])[5m:]) > 0.40` on **any single core** AND the pod(s) on that core report < 25 % of their CPU limit; companion rate alert on UDP `RcvbufErrors`. Thresholds mirror the measured signature (58.59 %si at 19.3 % reported; cluster-average 2.8 % never fires on a 96-core node) | 03-fix/fix.md §Detectability item 3 | | | proposed |
| 2 | detect | Adopt the replicator harness (A1–A4) as a regression detector; **A4 (`lookups/pkt ≥ 3`, measured 4.83) detects both the upstream ct+recirc defect and `EnableUDPAggregation` non-engagement** (aggregation engaging collapses it toward ~1/N); plus Fix A's 4 ginkgo specs pin the gated verb | 03-fix/fix.md §Detectability items 1-2; 02-replicator/README.md §GRO | | | available |
| 3 | mitigate | RPS MachineConfig for affected nodes (Red Hat IBM Z precedent) — live-validated in this incident: +58 % pps ceiling, %si 59→22, invisibility gone; scope masks to exclude the workload's own CPUs | 03-fix/fix.md §Application record; 01-research.md §C | | | validated, not deployed |
| 4 | mitigate | Workload guidance for the VGF case: spread sender/receiver threads across pods (workaround; does not fix attribution) | 00-incident.md §Mitigation | | | recorded |
| 5 | prevent | File the Fix A upstream PR (`03-fix/upstream-pr.md` draft) against ovn-kubernetes/ovn-kubernetes master; needs DCO + the default-deny-egress reply-regression e2e before the gate is enabled by default anywhere | 03-fix/upstream-pr.md | | | drafted |
| 6 | prevent | ovn-org northd follow-up: revisit the OVN 20.09 all-packets LB ct hint so `lookups/pkt ≤ 2` is achievable on OCP-shaped switches (the piece Fix A cannot remove) | 03-fix/upstream-pr.md §What this PR deliberately does NOT fix; 03-fix/fix.md §Rationale | | | open |
| 7 | prevent | UDP-aggregation kernel-floor investigation: does el9 5.14 carry the veth-NAPI backport (`d3256efd8e8b`)? Requires platform mutation or a kernel with confirmed veth-NAPI; `lookups/pkt` is the detector | 02-replicator/README.md §GRO verification | | | open |
| 8 | prevent | Candidate OCPBUGS ticket: no existing ticket matches the full signature (single-CPU softirq saturation at low container-reported CPU with UDP rcvbuf drops); nearest records are FDP-1394 and the IBM Z RPS guidance | 01-research.md §C | | | candidate |
| 9 | prevent | Fix A datapath validation on an LB-free switch + reply-regression e2e (needs rebuilt ovnkube image) | 03-fix/verification.md §Fix A green criteria | | | not established |

### Contributing factors (fault-tree style; conditions and roles, never individual blame)

    Single-threaded UDP workload drops 36–88 % of packets while all standard metrics read "healthy"
    ├── AND  Per-packet datapath cost — upstream defect [01-research.md §Classification]
    │     ├── OVN-Kubernetes unconditionally provisions a stateful `allow-related`
    │     │   management-port ACL on every node switch (addAllowACLFromNode, 385ca6bab, 2020)
    │     │   → `has_stateful_acl` → per-packet pre-ACL ct hints, with zero netpols
    │     └── OVN 20.09 decision: any LB on the switch → all IP packets through conntrack
    │         (an OpenShift node switch always carries service LBs)
    │         → ≥2 ct(zone,nat)+recirc per packet per node visit ≈ 6.6 µs softirq/packet
    ├── AND  Concentration on one CPU — environment amplifier 1 [00-incident.md §Root cause 3; §Systemic 2]
    │     ├── RHCOS/kernel defaults: RPS/RFS never enabled (6,602 queues zeroed); no OCP knob surfaces it
    │     ├── Egress softirq intrinsically tied to the sendto() CPU (veth xmit → netif_rx)
    │     └── A single 5-tuple cannot RSS-spread; inbound is spread but the receiver's own
    │         replies concentrate on its CPU
    ├── AND  Invisibility to operators — environment amplifier 2 [00-incident.md §Root cause 5; §Systemic 4]
    │     ├── Container CPU accounting structurally excludes softirq (cgroup contract)
    │     ├── Node dashboards average over 96 CPUs (measured 2.8 % cluster-wide while one core was 100 % busy)
    │     └── Nothing in the stack alerts on per-CPU %si; the app's own telemetry reports idle
    └── AND  Trigger — workload shape (usage anticipated upstream, not a violation) [01-research.md §Classification]
          └── Single-threaded high-rate UDP (152k–664k pps, 1200 B): ordinary traffic for which
              upstream ships EnableUDPAggregation — but it does not engage on kernel 5.14 (§7)

Latent-condition chain (why it went undetected): the loss presents as "receiver too slow at 12–19 % reported CPU" because the kernel drops at the socket rcvbuf only *after* the packet has paid the full pipeline cost — pointing operators at the application while the actual constraint is the datapath consuming the application's own CPU [00-incident.md §Systemic 5].

### What went well / what went poorly

**Went well**

- Change-first answered before exotic hypotheses: last platform churn ended 2026-12-22, 8 days before onset; the onset was the deliberate replicator load [00-incident.md §Scans].
- Pre-existing confirmation runs (`evidence-single/-fault/-baseline`) meant the signature was already measured when the incident opened — no time lost re-deriving it [00-incident.md §Timeline].
- Clean counterfactual discipline: load-off with all config constant removed 96–99.3 % of the measured cost; load-restore returned the exact signature [00-incident.md §Counterfactual].
- 10-row Hypothesis Matrix with 8 eliminated alternatives and recorded negative evidence; the leading hypothesis survived four explicit refutation attempts; H3's partial role recorded honestly, not waved away [00-incident.md §Hypotheses].
- One-command deterministic replicator (run-to-run within 1.5 %), minimized to a single unpaced thread, with the TTL knob shrunk out of the causal set [02-replicator/README.md].
- Fix B's live validation was fully reversible (exact-save/exact-restore with verified readback) and its **predicted** partial-green (A3/A4 stay red) was stated beforehand and observed — no overclaiming [03-fix/fix.md §Application record; verification.md].
- Fix A carried an explicit honest bound (LB hint remains) instead of claiming the unachievable green criterion [03-fix/verification.md].

**Went poorly**

- Detection: the failure mode is structurally invisible to every standard metric — softirq is never billed to the pod's cgroup, node averages dilute over 96 CPUs, and nothing alerts on per-CPU %si; no SLOs/alerting exist in this lab. The production case was reported from application-level symptoms, not platform signals [00-incident.md §Root cause 5, §Systemic 4].
- Tooling gaps on RHCOS nodes: **`perf` is absent**, so the exact in-softirq CPU split (ct vs geneve encap vs netfilter hooks) is not established — bounded residual uncertainty, not resolved [00-incident.md §Confidence; 03-fix/verification.md].
- `/proc/softirqs` NET_RX is an *event* counter with a raise-accounting artifact — for the single-flow stream it was accounted one CPU off (cpu33, 166k/s) while the packets were processed on cpu32; diagnosis had to fall back to `/proc/stat` %si + `softnet_stat` for placement [repo `evidence-RESULTS.md:81-85`].
- Analysis machine clock runs ~UTC+1 ahead of true UTC — absolute timestamps carry ±1 h uncertainty (all rates are same-clock deltas, so unaffected) [00-incident.md §Timeline; 02-replicator/README.md].
- `oc` v5 `top` subcommand missing (**unverified** — carried from the coordination bundle; no artifact anchor found during spot-checks; the scans used `kubectl top` instead).
- Replicator end-to-end runtime (92 s red / 70 s counterfactual) exceeds the playbook's under-a-minute target; only the 45 s assertion window meets it — documented delta [02-replicator/README.md].
- No existing upstream/OCPBUGS ticket matches the full signature — the combination went unreported until now [01-research.md §C].

## Gaps ("not established")

- **Exact in-softirq CPU split** (OVS ct vs geneve encap vs netfilter hooks): needs `perf`, absent on RHCOS nodes; only aggregate cost is measured [00-incident.md §Confidence; 03-fix/verification.md].
- **Fix A datapath red→green**: needs a rebuilt ovnkube image + DaemonSet rollout (excluded by user constraint); expected effect documented, not demonstrated [03-fix/verification.md].
- **Fix A reply-regression e2e** under default-deny egress NetworkPolicies: open validation item in the PR draft [03-fix/verification.md; upstream-pr.md].
- **el9 5.14 veth-NAPI backport question** (does the kernel carry `d3256efd8e8b`?): not observable read-only; blocks the `EnableUDPAggregation` engagement story [02-replicator/README.md §GRO].
- **OVN 26.03.3 ↔ 26.03.4-70.el9fdp delta** on the anchored northd/controller functions: research substrate approximation, recorded [01-research.md §R].
- **Production impact duration/user count** for case PCTR-107793 and **SLOs/error budget**: not established in these artifacts (no SLOs exist for the lab).
- **ovnkube-node ×8 restarts**: symmetric on all nodes, install-window churn, unrelated to the mechanism — verified only if the report needs it [00-incident.md §Confidence].

## Appendix: artifact index

All paths relative to the repository root (`/home/midu/PCTR-107793`). Incident directory: `incidents/2026-12-30-ovnk-softirq-throughput/`.

**Phase artifacts**

| Path | Content |
| --- | --- |
| `incidents/…/00-incident.md` | Triage (SEV3), timeline, service/resource/counterfactual scans, 10-row Hypothesis Matrix, root cause (proximate + systemic), confidence & open questions |
| `incidents/…/01-research.md` | Upstream TRACE: pinned refs, failure-to-source mapping, introducing-commit table, designed-pattern walk, corroboration, 13-row trace chain, classification, fix directions |
| `incidents/…/02-replicator/run.sh` | One-command orchestrator (RED + `--counterfactual`), pinned thresholds A1–A4 + CF1–CF3 |
| `incidents/…/02-replicator/inner-node.sh` | Node-side capture script (ships inside `oc debug`) |
| `incidents/…/02-replicator/parse-window.py` | Raw captures → KEY=VAL metrics |
| `incidents/…/02-replicator/README.md` | Run instructions, red criteria + margins, counterfactual, real-vs-approximated, minimization record, GRO/`EnableUDPAggregation` bound |
| `incidents/…/02-replicator/run-red.txt` | Red-run transcript, 2026-12-30T09:06:43Z, exit 1 |
| `incidents/…/02-replicator/run-counterfactual.txt` | Counterfactual transcript, exit 0 |
| `incidents/…/02-replicator/out-red/` | Red-run artifacts: `placement.txt`/`.env`, `node-window.txt`, `pod-snmp.txt`, `pod-top.txt`, `gro-check.txt`, `state.env` |
| `incidents/…/02-replicator/out-counterfactual/` | Load-off artifacts: `node-window.txt`, `pod-snmp.txt`, `pod-top.txt`, `state.env` |
| `incidents/…/03-fix/fix.patch` | Fix A: default-off `--enable-stateless-mgmt-port-acl` gate (3 files, 4 new ginkgo specs) |
| `incidents/…/03-fix/fix.md` | Fix rationale, alternatives, risk/rollback, detectability, application plan + **Application record (Fix B live cycle, user-approved)** |
| `incidents/…/03-fix/rps-validate.sh` | Fix B: plan/`--approved` RPS red→green→rollback cycle script |
| `incidents/…/03-fix/upstream-pr.md` | Upstream PR draft (openshift/ovn-kubernetes; not submitted) incl. the ovn-org LB-hint relationship |
| `incidents/…/03-fix/verification.md` | Phase-4 verification record: red baseline, Fix A local validation, green criteria + honest bounds, not-established list |
| `incidents/…/03-fix/validation-local.txt` | Fix A local validation transcript (apply/build/tests/rollback dry-run) |
| `incidents/…/03-fix/rps-execution-transcript.txt` | Fix B live execution transcript (phases 0–10, 09:29:44–09:35:51) |
| `incidents/…/03-fix/out-rps/rps-baseline.env` | Per-queue rps_cpus baseline (64 queues, all-zero) — rollback truth |
| `incidents/…/03-fix/out-rps/apply/` | GREEN-window raw captures (`node-window.txt`, `pod-snmp.txt`, `pod-top.txt`) |
| `incidents/…/03-fix/out-rps/rollback/` | RED-again-window raw captures |
| `incidents/…/03-fix/out-rps/red-transcript.txt` | Fix B RED-baseline transcript |
| `incidents/…/03-fix/out-rps/state.env` | `GREEN_RC=0`, `RED2_RC=1` |
| `incidents/…/report.md` | This report |

**Evidence (`incidents/…/evidence/`)**

`analyze-node-scan.py`, `node-scan-inner.sh` (capture tooling); `env-verification.txt`; `load-regen.txt`; `load-restore.txt`; `loadoff-scale.txt`; `loadoff-service-scan.txt`; `m0/m1/m2.loadon-node-scan.txt`; `m0/m1/m2.loadoff-node-scan.txt`; `node-scan-analysis.txt`; `node-scan-analysis-loadoff.txt`; `service-scan-pod-udp.txt`; `workload-state-on.txt`; `network-config.txt`; `netpol-and-ns.txt`; `ovnkube-node-inventory.txt`; `ovn-version-m0.txt`; `nb-acl-list-m0.txt`; `nb-lb-list-m0.txt`; `nb-show-m0.txt`; `nb-switch-config-m0.txt`; `sb-lflow-list-m0.txt`; `sb-datapath-bindings-m0.txt`.

**Repo-root context (pre-swarm confirmation runs; referenced, not re-derived)**

`repro.sh`, `traffic_gen.py` (root replicator); `evidence-single/`, `evidence-fault/`, `evidence-baseline/`, `evidence-RESULTS.md`, `evidence-analysis.txt`, `docs/replication-report.md`.

**Upstream substrate (gitignored; re-creatable per 01-research.md §R)**

`.upstream/ovn-kubernetes` @ `c5a1a1ba`, `.upstream/ovn` @ `v26.03.3` (`4c5118fc`), `.upstream/ovs` @ `v3.5.2` (`774b5c70`).

### Citation spot-check record (anti-hallucination pass)

The reporter opened and confirmed the following anchors during consolidation: `evidence/m0.loadon-node-scan.txt:2924` (megaflow `ct(zone=38,nat),recirc(0x1506cb)`, 22,967,250 packets); `evidence/nb-acl-list-m0.txt:1` (the sole `allow-related` mgmt-port ACL); `evidence/service-scan-pod-udp.txt:3,8` (server snmp deltas behind 80,206/s delivered and ~584k/s `RcvbufErrors`); `evidence/node-scan-analysis.txt:5,7,20-29,32,36` (m0 4.23 softirq cores, cpu80 43.4 %si, softnet/NET_RX, 1,976,023 lookups/s, RPS 978 queues all-zero); `02-replicator/run-red.txt:33-46` and `run-counterfactual.txt:16-31` (assertions and exit codes); `03-fix/rps-execution-transcript.txt:2-74` (Fix B phases, values, timestamps); `03-fix/out-rps/state.env` (GREEN_RC=0 / RED2_RC=1); `03-fix/validation-local.txt:8-34` (Fix A local validation); `evidence/load-regen.txt:1,24` and `evidence/load-restore.txt:1,13-14` (timeline anchors); `03-fix/fix.patch:1-40` (gate + flag wiring). One claim carried from the coordination bundle — "`oc` v5 `top` subcommand missing" — found no artifact anchor and is marked **unverified** above; all other report claims trace to the artifacts cited inline.
