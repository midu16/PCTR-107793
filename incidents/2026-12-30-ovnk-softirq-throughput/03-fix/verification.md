# Verification — phase 4

Fix-engineer validation record for `03-fix/`. Red evidence is phase 3's
replicator output (quoted, not re-run here — it is reproducible on demand with
one command); green criteria are stated per fix with their current status.
Nothing was applied to the target: the platform stayed read-only throughout
(this phase's hard constraint); the cluster workload is left as found
(fan-in RUNNING).

## Red baseline (quoted from phase 3, `../02-replicator/run-red.txt`)

Reproduced 2026-12-30T09:06:43Z, exit 1 (RED):

    sender pps ceiling             : 145525 pps (single unpaced thread)
    sender pinned CPU cpu32        : %si=58.59  %sys=35.90  %usr=2.49  %idle=0.00  (busy=100.00%)
    sender reported CPU            : 386m = 19.3% of 2000m limit
    receiver delivered / dropped   : 95149/s vs 52145/s at rcvbuf -> drop ratio 35.40% of offered
    sender-node OVS lookups        : 703460/s = 4.83 lookups/packet (upcalls 36.9/s, masks/pkt 5.41)

Anchors: `../02-replicator/run-red.txt:34-38` (metrics),
`:41-44` (assertions A1-A4 all PASS), `:46` (`RESULT: RED … Exit 1`).
Mechanism necessity (counterfactual, load OFF): %si 0.00, lookups 6,134/s,
0 drops — `../02-replicator/run-counterfactual.txt` and README §Counterfactual.

## Fix A — stateless management-port ACL (`fix.patch`)

### Validated locally (all captured in `validation-local.txt`)

| Step | Result | Anchor |
| --- | --- | --- |
| `git apply --check` against pristine `c5a1a1ba` | PASS | `validation-local.txt:8-9` |
| apply + `gofmt -l` (3 touched files) | clean | `:11-13` |
| `go build ./...` (full tree, patched) | PASS, go1.26.5 (go.mod floor 1.26.0) | `:15-16` |
| ginkgo focus `AllowFromNode` | **10 of 523 specs PASS** = 6 pre-existing + 4 new (create-stateless and update-stateful→stateless, ipv4+ipv6) | `:18-20` |
| `pkg/config` tests (flag + gcfg wiring) | PASS | `:22-23` |
| rollback dry-run: `git apply -R --check` → `-R` → pristine → rebuild | PASS; tree byte-identical to pinned defect state | `:25-29` |
| re-apply → final revert (clone left pristine) | PASS | `:31-34` |

What the new specs prove: with the gate on, `addAllowACLFromNode` emits
`allow-stateless` on create **and** flips an existing `allow-related` row in
place (upgrade path; `action` is a mutable ACL field,
`libovsdb/ops/acl.go:27`). With the gate off (default), the 6 pre-existing
specs pin the `allow-related` behavior — the patch is a no-op unless enabled.

### Green criteria and status

- **Code-level (met)**: gate on → verb is `allow-stateless`; gate off →
  behavior byte-identical to upstream. Proven by the unit specs above.
- **Datapath-level (pending approval — not executable here)**: applying
  `fix.patch` requires a rebuilt ovnkube image and a DaemonSet rollout, which
  the user has explicitly excluded. Expected observable on a cluster without
  service LBs on the switch: `ls_in/out_pre_acl` p100 `ip→reg0[0]` hint flows
  and the `acl_hint` p7 commit chain disappear (northd
  `en-ls-stateful.c:471-473` computes `has_stateful_acl` only from
  `allow-related`), node→pod traffic loses its second (out-port-zone) ct, and
  `lookups/pkt` falls from 4.83 toward ≤2 with receiver delivered-rate rising
  at equal offered load.
- **Honest bound (must be stated, per playbook §7)**: on an OpenShift node
  switch the 16 service LBs keep the all-IP `reg0[2]` hint → `ct_lb_mark`
  per packet (`northd.c:6718-6726`; `evidence/sb-lflow-list-m0.txt:724,873`),
  so **on this cluster Fix A alone will not bring `lookups/pkt` to ≤2** — the
  coordination bundle's green criterion is achievable only together with the
  OVN-northd-side change carried in `upstream-pr.md` (ovn-org relationship).
  The A4 collapse is therefore **not established** for this target and is not
  claimed; what Fix A provably removes is the ACL-driven hint/commit work and
  the egress ct for node→pod traffic.
- **Reply-regression check (not established)**: whether pod→node replies under
  default-deny egress policies survive without ct state needs an e2e cluster
  with policies (`01-research.md` §Fix directions flagged this for the
  replicator; it exceeds the local harness's scope). Recorded as the PR's
  open validation item.

## Fix B — RPS steering (`rps-validate.sh`)

### Validated locally

- `bash -n` PASS; plan mode exercised end-to-end (no cluster mutation):
  prints the exact approval-gated commands with the live placement resolved
  from `out-red/state.env` (m2/cpu32 sender, m0 server), computes correct
  96-CPU masks (`ffffffff,fffffffe,ffffffff` excluding cpu32;
  `__bitmap_parse` word order verified against kernel semantics).
- Rollback truth: per-queue `rps_cpus` captured **before** any write and
  restored exactly (phase 3 → 7), verified by readback (phase 8).
- The measurement leg reuses phase 3's own `inner-node.sh` + `parse-window.py`
  with `run.sh`'s exact A1-A4 thresholds — same window, same assertions, no
  workload mutation between windows (pods are NOT recreated, so the veths and
  masks persist across the green and red-again windows).

### Green criteria and status (all **pending approval** — the `/sys` write
class is not approved, so the live cycle has not run)

| Criterion (mirrors `../02-replicator/run.sh` thresholds) | Red value | Green target |
| --- | --- | --- |
| A1 sender pinned-CPU saturation (`%si ≥ 40` OR busy ≥ 95/idle ≤ 0.5) | 58.59 %si, 100 % busy | `%si < 40` on cpu32 — RPS moves the veth softirq off the sendto() CPU |
| A3 receiver rcvbuf drop ratio ≥ 30% | 35.40% | `< 30%` — recv loop reclaims its CPU (server veth steered off it) |
| A2 reported CPU ≤ 25% of limit | 386m (19.3%) | may drift up as the freed CPU raises send rate — either outcome is informative |
| A4 lookups/pkt ≥ 3 | 4.83 | **expected to stay red by design** — RPS does not fix the upstream ct+recirc defect; this is the control that proves Fix B addresses only the placement amplifier |
| sender pps ceiling (floor 20k) | 145,525 | rises (CPU freed) — quantified during the approved run |
| `softnet_stat` dropped delta over green window | 0 (baseline) | captured before/after; > 0 would indicate backlog pressure (netdev_max_backlog) — rollback trigger |

Rollback dry-run shape (script phases 7-9): restore saved baseline → verify
readback all-zero → re-measure expecting RED (exit 1) — proving the mask was
the only variable — then restore the as-found fan-in load. The playbook's
re-apply leg is unnecessary on the cluster: the end state must be as-found.

## Not established / open

- **Live green for both fixes**: pending user approval (Fix B: `/sys`
  rps_cpus writes on m0+m2 via `./rps-validate.sh --approved`; Fix A: requires
  platform rebuild — excluded by constraint, routed upstream instead).
- **Fix A on-cluster datapath effect and reply-regression e2e**: needs a
  rebuilt ovnkube image (not executable here) — see Fix A green criteria.
- **In-softirq CPU split** (ct vs encap vs netfilter): unchanged from phase 3
  (needs `perf`, absent on RHCOS) — not required for either fix's validation.
- **`EnableUDPAggregation` non-engagement** (kernel floor 5.15/RHEL8.5 vs
  target 5.14.0-687.el9_8): lookups/pkt remains the detector; if a future
  kernel/feature change makes aggregation engage, A4 collapses toward ~1/N
  and this incident's signature disappears independently of both fixes.
