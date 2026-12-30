# Replicator: OVN-K single-CPU softirq saturation at low container-reported CPU

Reproduces: under a pinned, unpaced single-thread cross-node pod-to-pod UDP
stream (~145k pps), the OVN-Kubernetes stateful fast path
(`ct(zone,nat)`+`recirc` per packet + geneve encap) burns ~6.6 µs/packet in
softirq on the CPU that ran `sendto()` — saturating that CPU while
`kubectl top` reports the pod at ≤25 % of its limit — and the CPU-starved
single-threaded receiver drops ≥30 % of packets at its socket rcvbuf.

Component: OVN-Kubernetes CNI datapath @ OpenShift 4.22.25
(ovnkube-node, OVS kernel datapath `system@ovs-system`, geneve 6081,
kernel `5.14.0-687.69.1.el9_8`) — as pinned in `00-incident.md`.
Incident: `../00-incident.md` (root cause), `../01-research.md` (TRACE).

## Run

Exactly one command (workload ops in ns `pctr-107793` are pre-approved;
the platform is only read):

    ./run.sh                  # RED reproduction      -> exit 1 = signature present
    ./run.sh --counterfactual # mechanism necessity   -> exit 0 = collapse confirmed

Prerequisites: kubeconfig at `$KUBECONFIG` (default
`/tmp/opencode/kubeconfig-ngc686`, per `environments/private/ngc686.md`),
`oc` + `kubectl` + `python3` on PATH, and the repo-root workload driver
`$REPO_ROOT/repro.sh` (default: this repository). `run.sh` flips the
workload to the minimized `single` profile itself (1 sender × 1 thread,
unpaced, pinned, TTL=255), enforces cross-node placement with a bounded
reschedule loop (≤5 tries), captures a fixed 45 s paired-snapshot window
(sender-node `/proc/stat` + `ovs-dpctl show` via read-only `oc debug`,
pod-side `/proc/net/snmp` deltas, `kubectl top`), asserts the failure
signature, and writes everything under `out-red/`.

Restore the fan-in load afterwards (leaves 8 senders Running, as found):

    cd $REPO_ROOT && KUBECONFIG=$KUBECONFIG ./repro.sh fanin

## Expected result

Before fix (RED — measured 2026-12-30T09:06:43Z, `run-red.txt`, exit 1):

    === mechanism metrics (phase-4 fix targets) ===
      sender pps ceiling             : 145525 pps (single unpaced thread)
      sender pinned CPU cpu32   : %si=58.59  %sys=35.90  %usr=2.49  %idle=0.00  (busy=100.00%)
      sender reported CPU            : 386m = 19.3% of 2000m limit
      receiver delivered / dropped   : 95149/s vs 52145/s at rcvbuf -> drop ratio 35.40% of offered
      sender-node OVS lookups        : 703460/s = 4.83 lookups/packet (upcalls 36.9/s, masks/pkt 5.41)
    === failure-signature assertions ===
      A1 sender pinned-CPU saturation    : %si=58.59 >= 40.0 OR busy=100.00 >= 95.0 with idle=0.00 <= 0.5 ... PASS
      A2 invisible to container metrics  : reported 386m <= 500 (25% of limit) ... PASS
      A3 receiver starved -> rcvbuf drops: 35.40% >= 30.0 ... PASS
      A4 per-packet datapath work        : 4.83 lookups/pkt >= 3.0 ... PASS
    RESULT: RED — failure signature reproduced (all assertions hold). Exit 1.

Exit codes (both modes): harness error → 2; failure reproduced / mechanism
refuted → 1; failure absent (GREEN) / mechanism confirmed → 0.

After fix (GREEN, exit 0): any assertion fails while the sender still
reaches its pps floor — i.e. the metrics block shows the pinned CPU no
longer saturated (A1), and/or lookups/packet collapsed (A4), and/or the
receiver drains without rcvbuf drops (A3). Phase 4 flips this by changing
one of: the ct+recirc fast path (`allow-stateless` mgmt ACL /
`enable-stateless-acl-with-lb`), softirq steering (RPS/RFS), or UDP-GRO
engagement (`EnableUDPAggregation`) — candidate fixes in `../01-research.md`
§Fix directions. No fix is applied by this harness; the platform is
read-only in this phase.

### Red criteria (thresholds are variables at the top of `run.sh`)

| # | Assertion | Threshold | Measured (incident baseline) | Red run |
| --- | --- | --- | --- | --- |
| A1 | sender pinned-CPU saturation | %si ≥ 40 OR (busy ≥ 95 AND idle ≤ 0.5) | 58.9 %si, 0 %idle @152k pps | 58.59 %si, 100 % busy |
| A2 | invisible to container metrics | reported ≤ 500m (25 % of 2-core limit) | 380m (19 %) | 386m (19.3 %) |
| A3 | receiver starved → rcvbuf drops | drop ratio ≥ 30 % of offered | 36.4 % | 35.40 % |
| A4 | per-packet datapath work | ≥ 3 lookups/packet on sender node | 4.67 | 4.83 |
| — | sanity floor | sender ≥ 20k pps (else run void, exit 2) | 152,185 | 145,525 |

Margins: 18.6 pt (A1), 114 mCPU (A2), 5.4 pt (A3), 1.8 (A4) — sized to the
irreducible variance below. Run-to-run check: an earlier full capture
(09:04:06Z, `out-red/` overwritten) measured 59.29 %si / 147,031 pps /
35.11 % / 4.80 lookups-pkt — every metric within 1.5 % of the red run.

### Counterfactual (mechanism proof, `run-counterfactual.txt`, exit 0)

Scaling `deploy/pctr-sender` to 0 (pre-approved) and re-measuring the SAME
previously-hot CPU with the identical window shape:

    metric                       | red (load ON) | load OFF
    sender pinned CPU %softirq   | 58.59 %       | 0.00 %   (< 5, CF1 PASS)
    sender-node OVS lookups/s    | 703,460       | 6,134    (< 100k, CF3 PASS)
    sender pps                   | 145,525       | (senders scaled to 0)
    receiver offered / dropped   | 95,149/s / 52,145/s | 0 pkt / 0 pkt (CF2 PASS)

Removing the trigger removes the failure: softirq on cpu32 collapses to
0 %, lookups fall to the control-plane floor (6.1k/s, cf. cluster-wide
22k/s in `00-incident.md`), drops stop entirely, with all platform
configuration constant. Necessity, not just occurrence.

## What is real vs approximated

Real (on the live target, through the environment wrapper, read-only):
every measurement — per-CPU `/proc/stat` deltas, `ovs-dpctl show` deltas,
pod `/proc/net/snmp` deltas, `kubectl top`, ethtool/GRO state. The failure
itself is the stock platform behavior (no fault injection anywhere).

Approximated / deltas from production (documented, per playbook §7):

- The sender is the synthetic Python generator, not the production VGF
  app; same traffic shape (high-rate single-thread UDP/5000, 1200 B,
  self-written TTL=255 — via `IP_TTL`, not `IP_HDRINCL`; the fault-vs-
  baseline evidence showed TTL is performance-inert anyway).
- 3-node lab cluster at 660k pps aggregate ceiling vs production scale;
  96-CPU nodes make the "low node CPU %" dilution stronger, not weaker.
- Runtime budget: end-to-end 1.5–4 min per mode (measured 92 s red /
  70 s counterfactual on a warm cluster; dominated by profile roll-out
  and `oc debug` boot 5–60 s). The playbook's under-a-minute target is
  met by the assertion window itself (45 s), not the deploy+boot shell
  around it — recorded as the documented delta. On a cold cluster
  (fan-in → single) the red run took ~95 s.
- Clocks: the analysis machine runs ~UTC+1 ahead of true UTC
  (00-incident.md timeline note); every rate here is a same-clock delta,
  so no metric depends on absolute time.

Determinism: profile, TTL, payload, window and thresholds are pinned;
placement is made deterministic by the bounded cross-node loop (both
observed runs landed on m2/cpu32 after exactly one reschedule).
Irreducible variance: the scheduler's choice of pinned CPU and the
receiver-side RSS steering — absorbed by the assertion margins above.

## Minimization (shrink from the aggregate case)

1. **Aggregate**: 8 senders × 6 threads @150k pps target = 660,587 pps
   (`../../evidence-fault/`): reproduces 87.7 % rcvbuf drops and 8.17
   softirq-cores cluster-wide, but spreads the per-packet work across all
   CPUs — the single-CPU saturation signature is diluted.
2. **Shrink threads and pods**: 1 sender × 1 thread, `RATE_PPS=0`
   (unpaced busy `sendto` loop), `PIN=1` → one flow, ~145–152k pps,
   everything on one CPU → the clean signature (58.6 %si + 35.9 %sys,
   0 %idle) still fails ⇒ minimal failing input.
3. **Shrink the TTL knob out of the causal set**: TTL=64 baseline is
   within ±2 % of TTL=255 on every metric (`../../evidence-RESULTS.md`)
   — the failure does not depend on the app's TTL quirk; TTL=255 kept
   only to stay faithful to the reported symptom.
4. **Same-node variant dropped** (dev-cluster evidence): cross-node
   placement is required so the geneve encap/decap hop is exercised
   (~2 of the 4.8 lookups/packet); enforced by the placement loop.

## `EnableUDPAggregation` / GRO verification (01-research.md open question)

The feature is `true` in the target config and upstream's userspace knobs
are all correctly in place (live capture `out-red/gro-check.txt`):

| Interface | rx-gro | rx-udp-gro-forwarding | gro_flush_timeout |
| --- | --- | --- | --- |
| sender host-side veth (OVN-K br-int port) | on | **on** | 50,000 ns (50 µs — upstream's constant) |
| uplink `eno1np0` (br-ex) | — | on | — |
| `genev_sys_6081` | rx-gro-hw off [fixed] | **off** | — |

No `"Could not enable UDP packet aggregation"` klog warning in
ovnkube-node logs (the cluster-wide-disable path, `gateway.go:438-447`),
and the veth carries the exact settings `setupVethUDPAggregationHost`
writes (`.upstream/ovn-kubernetes/go-controller/pkg/cni/helper_linux.go:72-102`,
feature commit `52a11f7e7`, 2022). Yet the harness measures 4.83
lookups/packet — every packet crosses the veth→OVS boundary as an
individual skb, i.e. aggregation never engages on the sender's hot path.

Why (established vs open):

- Upstream's own floor: "requires a new-enough kernel (5.15 or RHEL 8.5)"
  (`config.go:356-362`). The target runs `5.14.0-687.69.1.el9_8`.
- Kernel-side: GRO executes only in the NAPI receive path
  (`napi_gro_receive`); mainline veth did not use NAPI without an
  attached XDP program — "GRO was not possible without XDP, because veth
  did not use NAPI without XDP" (veth series, Mar 2024,
  https://lore.kernel.org/all/20240311124015.38106-1-ignat@cloudflare.com;
  the enablement "veth: allow enabling NAPI even without XDP"
  (`d3256efd8e8b`) is far newer than 5.14 in mainline). Whether the
  el9 5.14 kernel carries that backport is **not observable read-only**
  from the node (5.14 has no `/sys/class/net/<dev>/napi`, no kernel
  source on RHCOS) — recorded as the bounded gap.
- Secondary candidates (also not discriminable read-only; no `perf` on
  RHCOS): per-packet UDP-GRO flush conditions (e.g. CHECKSUM_PARTIAL
  skbs from the veth tx path), and the geneve tunnel itself having
  `rx-udp-gro-forwarding: off` (the decap side is per-packet regardless).
- Discriminating tests need platform mutation (attach XDP to force veth
  NAPI, or rerun on a kernel with confirmed veth-NAPI) — phase 4 /
  approval territory, listed here for the fix engineer. **Note for phase
  4:** the aggregation point is exactly the sender's hot veth — if a
  change makes it engage, this harness's `lookups/packet` metric
  collapses toward ~1/N per packet; that metric is the detector.

## Layout

    run.sh                one-command orchestrator (red + --counterfactual)
    inner-node.sh         node-side capture script (ships inside 'oc debug')
    parse-window.py       raw captures -> KEY=VAL metrics (fixture-tested)
    README.md             this file
    run-red.txt           red-run transcript (exit 1)
    run-counterfactual.txt counterfactual transcript (exit 0)
    out-red/              red-run artifacts: placement, node-window (raw
                          /proc/stat + ovs-dpctl + GRO state), pod-snmp,
                          pod-top, state.env (metrics, consumed by cf mode)
    out-counterfactual/   load-off artifacts + state.env
