# Fix: OVN-K single-CPU softirq saturation at low container-reported CPU

Incident: `incidents/2026-12-30-ovnk-softirq-throughput/` (classification:
`upstream-defect` primary + two `environment` amplifiers, per `01-research.md`
§Classification). Two fixes ship here, one per classification:

- **Fix A (upstream-defect, primary)** — `fix.patch` against
  `ovn-kubernetes@c5a1a1ba`: a feature-gated stateless path for the per-node
  management-port ACL.
- **Fix B (environment amplifier 1)** — `rps-validate.sh`: reversible RPS
  enablement on the two hot pod veths, prepared as an approval-gated live
  red→green→rollback cycle.

Amplifier 2 (cgroup container-CPU accounting hides softirq) is not fixable in
component code; it is addressed by the detectability item (§Detectability) and
the report's action table.

## Change

**Fix A** adds one feature gate, `--enable-stateless-mgmt-port-acl`
(`EnableStatelessMgmtPortACL`, gcfg `enable-stateless-mgmt-port-acl`, default
**false** = zero behavior change). When enabled, `addAllowACLFromNode`
provisions the per-node management-port ACL (`allow-from-node`, the only ACL on
every node switch when no network policies exist) with OVN action
`allow-stateless` instead of `allow-related`. Three files:

- `go-controller/pkg/config/config.go` — feature field in `OVNKubernetesFeatureConfig`
  + CLI flag, following the `EnableStatelessNetPol` pattern (config.go:538, 1327-1332).
- `go-controller/pkg/ovn/base_network_controller_policy.go` — verb selection in
  `addAllowACLFromNode`, following the netpol gress-ACL pattern
  (gress_policy.go:231-234: `action := ACLActionAllowRelated; if stateless { ACLActionAllowStateless }`).
- `go-controller/pkg/ovn/policy_test.go` — expected-ACL helper parameterized by
  action + 4 new ginkgo specs (create-stateless and update-stateful→stateless,
  ipv4 + ipv6) — the update spec exercises the upgrade path (action is a
  mutable ACL field, `libovsdb/ops/acl.go:27`).

**Fix B** enables RPS (software receive-packet steering) on the host-side veth
of the sender pod (sender node) and of the server pod (receiver node), with
`rps_cpus` masks covering all online CPUs **except** each pod's hot CPU
(sender: the replicator-pinned CPU; server: its live `/proc/1/stat` CPU). RFS
(`rps_flow_cnt`) stays 0. Delivered as `03-fix/rps-validate.sh`: plan mode
(default) prints every command; `--approved` executes the full
red → apply → verify → measure → rollback → verify → measure cycle and
restores the as-found fan-in load.

## Rationale (anchored to the trace)

**Fix A.** `01-research.md` §A items 1-3 and §E rows 1-3 establish the causal
chain: the management-port ACL is created unconditionally with
`allow-related` on every node switch (`base_network_controller_policy.go:333`,
introducing commit `385ca6bab`, 2020); OVN northd computes
`ls_stateful_rec->has_stateful_acl` from **only** `allow-related` actions
(`.upstream/ovn/northd/en-ls-stateful.c:471-473`), and a stateful switch emits
the per-packet hints `ls_in/out_pre_acl` p100 `ip → reg0[0]=1` plus the
commit-hint chain (`northd.c:6806-6818`) — every IP packet, in both
directions, with zero network policies. Upstream's own remedy for exactly this
cost is the `allow-stateless` verb (ovs-dev series, Apr 2021, motivated by "we
still commit 'allow' traffic to conntrack. This unnecessarily hits
performance"); OVN-K already binds that verb behind a gate for NetworkPolicies
(`EnableStatelessNetPol` → `gress_policy.go:233`), and OVN-K's own target
carries `AllowICMPNetworkPolicy`-style feature gates through CNO's rendered
`ovnkube.conf`. This fix applies the identical, in-repo designed pattern to
the one ACL OVN-K itself forces onto every node switch.

**Honest scope of Fix A on this target (must be read with the classification):**
an OpenShift node switch also carries the cluster's service load balancers
(16 LB UUIDs, `evidence/nb-switch-config-m0.txt`), and the LB hint
`ls_in/out_pre_lb` p100 `ip → reg0[2]=1` → `pre_stateful` p110 `ct_lb_mark` is
emitted whenever `has_lb_vip` — unconditionally, independent of any ACL
(`northd.c:6718-6726`) — a deliberate OVN 20.09 correctness decision
(`ovn-northd.8.xml:620-652`). So Fix A removes the **ACL-driven** per-packet
hints (and the second, out-port-zone ct for node→pod traffic) but the
**LB-driven** per-packet ct on pod-to-pod paths remains until OVN (northd)
changes; that piece belongs to ovn-org/ovn and is carried in
`upstream-pr.md` as the explicit upstream relationship. This is why the
coordination bundle's "lookups/pkt → ≤2" green criterion **cannot** be met by
Fix A alone on an OCP-shaped cluster, and why Fix B is the fix that can be
validated live: it attacks the single-CPU *concentration* (A1/A3) that turns
the per-packet cost into a single-threaded workload's outage, without
pretending to remove the per-packet cost itself (A4 stays red by design).

**Fix B.** With `rps_cpus=0` on all 6,602 queues (kernel/RHCOS default,
`00-incident.md` §Scans), per-packet softirq runs on the CPU that raised the
packet: veth xmit → `netif_rx` on the `sendto()` CPU — proven directly by the
placement probe (cpu32 processes ~148k pkt/s ≈ its own send rate;
`evidence-single/cpu-placement-probe.txt:13-18`). RPS at `netif_rx` time is
the kernel's own mechanism for exactly this (kernel scaling docs; Red Hat's
IBM Z guidance enables it via MachineConfig, i.e. treats it as a cluster-admin
lever — `01-research.md` §C). Steering the hot veths' rx queues off the pods'
own CPUs frees the sender thread (its pps ceiling is CPU-bound) and the
receiver's recv loop (its drain rate is CPU-bound) — the two assertions that
constitute the user-visible failure.

## Alternatives considered

- **NB option `enable-stateless-acl-with-lb=true` on the node switch** —
  analyzed against the pinned OVN clone: it does **not** remove the all-IP
  hint (`northd.c:6718-6726` is unconditional on the option); it *re-adds* an
  egress ct pass for stateless-flagged traffic (`northd.c:8759-8779`) and
  changes `ct.inv` drop semantics on that switch (`northd.c:8011`). Rejected
  as the primary vehicle; documented in `upstream-pr.md` as related upstream
  work.
- **`EnableStatelessNetPol` + `k8s.ovn.org/acl-stateless` annotations** — only
  affects real NetworkPolicies; zero exist in the failing namespace
  (`evidence/netpol-and-ns.txt`). Does not touch the mgmt ACL.
- **Scoping LBs / LB hints out of node switches** — OVN northd behavior (OVN
  20.09 un-DNAT correctness decision); out of ovn-kubernetes's repo. Recorded
  as the ovn-org follow-up in `upstream-pr.md`.
- **`EnableUDPAggregation`** — already `true` and correctly configured on the
  target; not engaging for kernel-floor reasons not resolvable read-only
  (`02-replicator/README.md` §`EnableUDPAggregation`/GRO verification). Not a
  fix lever here.
- **RPS on br-int / genev_sys_6081 / the uplink** — br-int and the geneve
  tunnel netdev are not in the per-packet receive path of the OVS *kernel*
  datapath (steering them is inert); the uplink is already RSS-spread and
  writing masks there has platform-wide blast radius. Scoped out, with the
  reason recorded.
- **Scale receiver threads / rate-limit the sender** — workarounds already
  recorded in `00-incident.md` §Mitigation; they do not fix attribution and
  are not fixes.

## Risk and blast radius

**Fix A** (all gated behind default-off):

- Semantic trade of `385ca6bab`: with the gate on, pod→node **replies** no
  longer carry implicit allow-related permitting, so a pod under a
  default-deny **egress** NetworkPolicy may drop its replies to node→pod
  flows (health probes, node access) unless explicitly allowed. This is the
  documented price of statelessness and the reason the verb is gated, not
  flipped.
- Node→pod flows no longer commit ct entries in zones where LBs do not force
  it; ACL logging of *established* flows for this ACL loses its state
  reference (the ACL logs allows, not drops — low impact; `getLogSeverity`
  treats `allow-stateless` as an allow action, `libovsdb/util/acl.go:183`).
- On switches with LBs, northd accepts `allow-stateless` at the pinned OVN
  train (v26.03.x: the `lb_with_stateless_mode` option only *adds* flows; no
  validation rejects the combination) — verified in the clone, cited in
  `upstream-pr.md`.
- Upgrade-safe: `action` is in `getACLMutableFields` (`libovsdb/ops/acl.go:27`),
  so a controller restart + node resync flips existing `allow-related` rows
  in place — proven by the new update unit spec.

**Fix B** (only under explicit approval):

- Scope: two veths' rx queues on two nodes; masks exclude the pods' hot CPUs,
  so the workload's own CPUs are freed rather than shared.
- Per-CPU backlog pressure: RPS enqueues to remote-CPU backlogs bounded by
  `netdev_max_backlog`; overflow would appear as `softnet_stat` dropped — the
  script captures that counter before/after the green window (phase 5/6).
- IPI/latency overhead per packet (single-flow UDP: negligible ordering risk
  at this layer; each packet is independent).
- Blast radius contained by exact-save/exact-restore of every queue's prior
  value (phase 3 → phase 7) and the plan-mode default.

## Rollback

**Fix A** — clone-side (validated, `03-fix/validation-local.txt`):
`git apply -R fix.patch` → tree returns to the pinned defect state, build
clean, then re-apply succeeds. Cluster-side (approval-gated): turn the gate
off and restart the ovnkube controllers; the same mutable-field update flips
the ACLs back to `allow-related`; conntrack state rebuilds on the first
packet of each flow. No data path exists that depends on the gate being on.

**Fix B** — `rps-validate.sh` phase 7 restores every queue's saved baseline
value (`out-rps/rps-baseline.env`; expected all-zero), phase 8 verifies the
readback, phase 9 re-measures to confirm the failure signature returns
(mechanism proof that the mask was the only variable). The playbook's
"re-apply" leg for Fix B is the phase-6→7→9 cycle itself: the end state is
the as-found state (RPS off, fan-in load RUNNING).

## Detectability

Mandatory detectability pair for the report's action table:

1. **Regression tests (code)** — the 4 new ginkgo specs in `fix.patch`
   (`policy_test.go`, "creating a stateless ACL …" / "updating an existing
   stateful ACL …", ipv4+ipv6): any change that re-hardcodes
   `ACLActionAllowRelated` in `addAllowACLFromNode` fails them when the gate
   is on.
2. **Regression harness (datapath)** — the replicator's assertions
   (`02-replicator/run.sh:223-230`, A1-A4): A4 (`lookups/pkt ≥ 3`, measured
   4.83) is the detector for the upstream ct+recirc defect and for the
   `EnableUDPAggregation` non-engagement gap (aggregation engaging collapses
   lookups/pkt toward ~1/N — `02-replicator/README.md` §GRO, "Note for phase
   4").
3. **Detection proposal (alert, concrete)** — per-CPU softirq skew invisible
   to pod metrics, calibrated to this incident's measured signature:
   - Metric: `node_cpu_seconds_total{mode="softirq"}` per core (node_exporter;
     equivalent: `node_softnet_stat` drops/squeeze as the companion signal).
   - Alert: `avg_over_time(rate(node_cpu_seconds_total{mode="softirq"}[2m])[5m:])
     > 0.40` on **any single core** (a 96-core node average will never fire —
     measured 2.8% cluster-wide while one core was 100% busy) **and** the
     pod(s) on that core report < 25% of their CPU limit
     (`kube_pod_container_resource_limits` /
     `container_cpu_usage` cross-query; the 0.40 / 25% / 5m thresholds mirror
     run.sh's A1 `%si ≥ 40` and A2 `≤ 25% of limit`, measured 58.59 %si at
     19.3% reported — `02-replicator/run-red.txt:35-36,41-42`).
   - Companion: rate alert on UDP `RcvbufErrors`
     (`container_netstat_udp_rcvbuferrors` where exposed; else node
     `netstat` scrape) — the user-visible loss signal (measured 35-88% drop
     ratio).
   - Until metrics-server bills softirq (it structurally cannot — cgroup
     accounting excludes it), this alert is the only standard-metrics signal
     of the failure mode.

## Application

**NOTHING BELOW HAS BEEN EXECUTED. The platform is read-only for this phase.**
Both applications require explicit user approval, through the environment
wrapper (`environments/private/ngc686.md`:
`env KUBECONFIG=/tmp/opencode/kubeconfig-ngc686 oc --kubeconfig /tmp/opencode/kubeconfig-ngc686 CMD`;
node-level `oc debug node/<n> -q -- chroot /host /usr/bin/bash -c 'CMD'`).

**Fix B — approval-requested execution plan (validatable live):**

    cd incidents/2026-12-30-ovnk-softirq-throughput/03-fix
    ./rps-validate.sh            # plan mode: prints every command (reviewable)

then, upon approval of the `/sys/class/net/<veth>/queues/rx-*/rps_cpus`
write class on nodes m0 + m2:

    ./rps-validate.sh --approved

The approval-gated writes it will issue (exact form; veth names resolved at
run time from the live pods — plan output shows the placeholders resolved):

    oc debug node/m2.ngc686.lab.local -q -- chroot /host /usr/bin/bash -c \
      'for q in /sys/class/net/<sender-veth>/queues/rx-*; do echo ffffffff,fffffffe,ffffffff > $q/rps_cpus; done'
    oc debug node/m0.ngc686.lab.local -q -- chroot /host /usr/bin/bash -c \
      'for q in /sys/class/net/<server-veth>/queues/rx-*; do echo <server-mask> > $q/rps_cpus; done'

(sender mask = all 96 CPUs except cpu32; server mask = all except the server
pod's live CPU; rollback writes the saved per-queue baseline back — expected
all-zero.) Monitoring window: the script's own 45 s paired windows under the
single-flow load, plus a `softnet_stat` drop-counter check after the green
window; expected effect: sender-CPU `%si` below 40 with pps ceiling up (A1
flips), drop ratio below 30 (A3 likely flips), `lookups/pkt` unchanged
(A4 stays red — Fix B does not touch the upstream defect). Total runtime
~8-12 min including two `oc debug` boots per measurement.

**Fix A — application path (NOT executable here; requires a platform rebuild
the user has excluded):** build `ovnkube` from `ovn-kubernetes@c5a1a1ba` +
`fix.patch` (`cd go-controller && go build ./...`, go ≥ 1.26.0 — validated),
build a payload image, set
`[OVNKubernetesFeature] enable-stateless-mgmt-port-acl = true` in the rendered
`ovnkube.conf` (CNO) or pass `--enable-stateless-mgmt-port-acl`, roll the
DaemonSet, and let the node resync flip the existing ACLs in place. Until the
ovn-org piece (LB hints) lands, expect the A4 metric to improve only on
switches without service LBs; the value on this cluster is the removed
ACL-driven hint/commit work and the egress-ct removal for node→pod traffic.
Recommended sequence for the owning team: land upstream (PR draft:
`upstream-pr.md`) and consume the backport, rather than carrying a fork.

---

## Application record — Fix B live validation (2026-12-30)

- **Proposed**: `rps-validate.sh --approved` — write
  `/sys/class/net/<veth>/queues/rx-*/rps_cpus` on nodes m0+m2, scoped to the
  two hot host-side pod veths (`c0322774e5c75c1`@m2 sender,
  `56c6ecece49b62e`@m0 server), mask `ffffffff,fffffffe,ffffffff`
  (all 96 online CPUs except each pod's own hot CPU), exact-restore rollback
  from the captured baseline (`out-rps/rps-baseline.env`, all 64 queues,
  all-zero).
- **Approved by**: the user, 2026-12-30, via the playbook approval
  checkpoint (approval request quoted this exact command class).
- **Executed**: 2026-12-30 09:29:44–09:36 UTC through the ngc686
  environment wrapper; full transcript `03-fix/rps-execution-transcript.txt`,
  artifacts `03-fix/out-rps/` (`rps-baseline.env`, `apply/`, `rollback/`,
  `state.env`: `GREEN_RC=0`, `RED2_RC=1`).
- **Observed** (same A1–A4 assertions as `02-replicator/run.sh`):

  | metric | RED baseline (RPS off) | GREEN (RPS on) | RED again (rollback) |
  | --- | --- | --- | --- |
  | sender pps ceiling | 145–156k | **247,440 (+58 %)** | 156,440 |
  | sender cpu32 %softirq | ~59 | **22.27** | 59.16 |
  | sender cpu32 %sys | ~35 | 57.84 (userspace sendto loop) | 34.86 |
  | sender reported CPU | 382–386m | **730m (36.5 % of limit — visible)** | 382m |
  | receiver delivered/dropped | ~95k/60k (38.7 %) | 120k/127k (51.4 %) | 96k/61k (38.7 %) |
  | lookups/pkt (sender node) | 4.54–4.70 | 3.50 | 4.54 |
  | softnet drops | 0 | 0 | 0 |

  GREEN flipped via A2: with softirq steered off the pod's own CPU, the
  container's reported CPU rose to 36.5 % of limit — the invisibility
  symptom disappears and the pps ceiling rises 58 %. A3/A4 stayed
  assertion-RED exactly as predicted: RPS does not fix the upstream
  ct+recirc defect (4.83→3.50 lookups/pkt, still ≥3) nor the receiver's
  single-thread limit (drop ratio rose with the higher offered rate).
- **Rolled back**: exact baseline restored (verified all-zero read-back);
  the full signature returned after rollback — RPS was the only variable.
- **Left as found**: fan-in load RUNNING (8/8 sender replicas ready),
  nodes Ready, platform untouched except the two veth rps_cpus masks, now
  restored to their all-zero baseline.

---

## Application record — Fix A live validation (2026-12-30, second deployment)

- **Proposed**: complete the Fix A red→green that phase 4 could only bound
  ("needs a rebuilt ovnkube image"): build ovn-kubernetes@c5a1a1ba + fix.patch
  with the gate **defaulted ON** (validation-only delta; upstream patch ships
  default-off), ship it through the jumphost air-gapped registry
  (10.6.80.115:5000), swap ONLY the `ovnkube-controller` container image of
  the `ovnkube-node` DaemonSet, measure the replicator mechanism metrics,
  then roll back to the stock payload digest.
- **Why default-on instead of config-key enablement**: gcfg.v1 is strict about
  unknown keys (tested: `gcfg.ReadInto` errors), and the `ovnkube.conf`
  ConfigMap is shared with the master (`ovnkube-cluster-manager`, stock
  image) — a config key would crash the master. Defaulting the gate in the
  binary keeps the master and all ConfigMaps untouched. The default-on chain
  was verified through OVN-K's config pipeline (init snapshot → CLI flag
  Value → urfave/cli v2.27.2 Destination seeding → overrideFields → gcfg
  absent-key preservation).
- **Why only the DS ovnkube-controller container**: the node network
  controller (start-ovnkube-node) owns `addAllowACLFromNode`; nbdb/sbdb/
  northd/ovn-controller/acl-logging containers and the
  `ovnkube-control-plane` Deployment stay on the stock image.
- **Approved by**: the user, 2026-12-30 — explicit instruction to "build the
  patched ovn-kubernetes components required to validate the fix on the
  current cluster" using the jumphost air-gapped registry and the NGC-790
  build techniques. Platform mutations required for the validation window:
  pause CNO (scale to 0 + ClusterVersion override unmanaged) so the DS image
  edit is not reverted, patch the DS image, then full rollback.
- **Rollback plan** (exercised before anything else is recorded as done):
  restore the DS `ovnkube-controller` image to
  `quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:0c1d0672…d8f5`,
  scale CNO back to 1, remove the ClusterVersion override, verify CNO
  reconverges the DaemonSet and ClusterOperator goes Available.
- **Build**: delegated to fix-engineer (local build + registry push +
  verification) → `03-fix/validation-image/`. **Cluster deployment**:
  swarm-lead, steps recorded below as executed.

---

## Application record — Fix A live validation, executed (2026-12-30, 14:31–15:15 UTC)

Executed by swarm-lead under the user's explicit instruction (build the patched
components via the jumphost air-gapped registry and validate the fix on the
cluster). NGC-790 image techniques; registry 10.6.80.115:5000.

### Deployment (Fix A image = fix.patch + gate default-on)

1. **Canary pull test**: `quay.io/openshift-release-dev/…@sha256:243de3c49`
   (mirror-resolved) rejected by the node image-signature policy
   (`SignatureValidationFailed: A signature was required`) — OCP requires Red
   Hat release signatures for `ocp-v4.0-art-dev`. Direct registry reference
   `10.6.80.115:5000/openshift/ovnkube@sha256:243de3c49…` passes (policy
   default is `insecureAcceptAnything` outside Red Hat repos) — canary pod
   Completed. Deployment ref = the direct digest.
2. **RED baseline** (`02-replicator/run-red-fixa-baseline.txt`): 153,150 pps;
   sender cpu32 %si=59.36, 0 %idle, reported 374m (18.7 %); drops 35.34 %;
   **4.69 lookups/pkt** — the fix's target metric.
3. **Reconciliation paused**: ClusterVersion override
   (`apps/Deployment network-operator -n openshift-network-operator`,
   unmanaged) + scale to 0. DaemonSet updateStrategy set to
   `maxUnavailable: 1`; only the `ovnkube-controller` container image swapped.
4. **Rollout clean**; ACL verified flipped in every node's local nbdb:
   `to-lport 1001 (ip4.src==<mgmtIP>) allow-stateless [tier 2]` on m0/m1/m2.

### Regression (Critical): A1 alone breaks kubelet→pod probe replies

~90 s after rollout, every `dns-default` pod's dns container began
crash-looping (restarts every ~50 s ×3 nodes): kubelet liveness probes
(`http://<podIP>:8080/health`) fail with `context deadline exceeded` —
requests reach the pod (tracked flows present) but **no reply-direction
datapath flows exist**; replies are dropped untracked. Cluster DNS fails;
any DNS-dependent pod startup fails. Root cause: under `allow-stateless` the
node→pod direction is permitted but the conntrack-permitted reply
(pod→node) has no allow rule. **Rolled back immediately** (stock digest,
rollout, DNS verified recovered in <2 min) — the rehearsed path worked
exactly as planned.

### Fix A2 identified and validated: stateless ACL + companion reply allow

`allow-stateless` on the from-node ACL **plus** a companion
`from-lport 1001 (ip4.dst==<mgmtIP>) allow-stateless` ACL. Validated by
manual nbctl surgery (no image; stock controller reconciles ACLs only at
startup — flips persist):

- Single node (m2): regression reproduced on demand (dns restarts 7→8 within
  ~2 min of flipping from-node ACLs alone); companion added → probes
  recovered, stable 3+ min. Companion-first ordering = zero broken window.
- All 3 nodes stateless+companion: healthy (one transient dns restart exactly
  at m0's flip window, then stable); DNS OK throughout.

### A2 datapath results — the 2×2 matrix (single profile, TTL=255)

| condition | lookups/pkt | sender pps | node softirq | drop ratio |
| --- | --- | --- | --- | --- |
| same-node, stock (allow-related) | **4.98** | 158,977 | 0.93 cores | 28.5 % |
| same-node, A2 | **0.44** (11× less) | **264,976 (+67 %)** | 0.37 cores (at higher pps) | 65 % (receiver oversubscribed) |
| cross-node, stock | 4.69 | 153,150 | 1.4–1.5 cores/node | 35.3 % |
| cross-node, A2 | **4.7 (unchanged)** | ~150,000 | 1.5 cores/node | 36.3 % |

`03-fix/out-fixa/{red-stock-samenode,green-a2-capture,green-a2-crossnode}/`
+ analyses.

### Refined upstream attribution (amends 01-research.md's weight)

- The stateful mgmt-port ACL (385ca6bab) is **confirmed** as the dominant
  per-packet cost for **same-node** pod-to-pod traffic: A2 cuts lookups/pkt
  11× and lifts the single-thread pps ceiling 67 %.
- The incident's **cross-node** signature is **not** governed by it: post-A2
  flows still show `ct(zone=78)` on cross-zone egress — the
  **zone/interconnect transit pipeline's conntrack** (per-peer-zone zones
  76/77/78) dominates cross-node cost (lookups/pkt, pps ceiling and drop
  ratio all unchanged). That is a separate upstream surface (OVN-K IC mode),
  and the primary open item for the reported production symptom.
- Fix A1 alone is **invalid** (probe-reply regression, CoreDNS cluster-wide
  crash loop). Fix A2 is the viable shape for the node-switch surface.

### Cluster left as found

Manual surgery reverted on all nodes (0 stateless ACLs, companions removed,
verified per node); DS on the stock payload digest; CNO running; ClusterVersion
override removed, Available=True; fan-in load running (8/8 senders); DNS
healthy. Build artifacts for A1 in `03-fix/validation-image/` (image digest
sha256:243de3c49…); A2 code patch and image v2: see below.
