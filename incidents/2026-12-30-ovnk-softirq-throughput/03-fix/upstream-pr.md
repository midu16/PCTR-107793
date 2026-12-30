# Upstream PR draft — openshift/ovn-kubernetes (Fix A2)

> Prepared by the troubleshooting swarm (incident
> `incidents/2026-12-30-ovnk-softirq-throughput/`, PCTR-107793) as the
> `upstream-defect` contribution artifact per playbook §8. **Rewritten
> 2026-12-30 around the live A1/A2 validation** — the earlier draft proposed
> the stateless flip alone; live testing proved that shape invalid (see
> "Why the companion is required"). Not submitted — the owning team signs,
> DCO-signs, and opens the PR against `ovn-kubernetes/ovn-kubernetes` master
> (the openshift/ovn-kubernetes fork tracks it; release-4.22 carries the
> pinned ref `c5a1a1ba`).

---

**Title:** Add `--enable-stateless-mgmt-port-acl`: provision the per-node
management-port ACLs stateless, with a companion reply allow

**Type:** Enhancement / performance

## Summary

Every node switch carries an OVN ACL even in a cluster with **zero network
policies**: the management-port ACL created unconditionally by
`addAllowACLFromNode` (`base_network_controller_policy.go:333`, introduced in
`385ca6bab`, 2020) with action **`allow-related`**. That single verb makes the
whole switch *stateful* in OVN northd (`has_stateful_acl` is computed from
`allow-related` actions only — `ovn/northd/en-ls-stateful.c:471-473`), so
northd emits the per-packet hints `ls_in/out_pre_acl` p100 `ip → reg0[0]=1`
and the commit-hint chain (`northd.c:6814-6818`): **every IP packet, in both
directions, on every node switch, goes through conntrack** — one ct lookup per
port-zone visited plus an OVS recirculation/re-lookup per ct, even for
workloads with no policies at all. On OCP there is a second such ACL, the UDN
isolation from-host rule on the tier-0 secondary-pods port group
(`udn_isolation.go:126-142`, `AllowHostPrimaryUDN`, also `allow-related`),
which keeps the same switches stateful for primary-UDN pods.

This PR adds a feature gate, **`--enable-stateless-mgmt-port-acl`**
(`[OVNKubernetesFeature] enable-stateless-mgmt-port-acl`, default **false** =
zero behavior change). When enabled, both from-node forms are provisioned with
OVN's **`allow-stateless`** action instead — the verb is upstream OVN's own
remedy for exactly this cost (ovs-dev series "ovn-northd: introduce new
allow-stateless ACL verb", Apr 2021, motivated by *"we still commit 'allow'
traffic to conntrack. This unnecessarily hits performance"*), already bound
behind a gate in this repository for NetworkPolicies (`EnableStatelessNetPol`,
`gress_policy.go:231-234`).

**Crucially, the stateless verb alone is not shippable: it must ship with a
companion reply allow.** `allow-related` is what let pod→node replies
(kubelet probe responses, node-access replies) back through the switch: the
node→pod flow committed a conntrack entry, and northd's
`ct.est && ct_mark.allow_established==1` bypass at priority 65532
(`northd.c:8099-8110`) permitted the reply in both ACL stages. With
`allow-stateless` there is no commit and no bypass — the reply is dropped
untracked. This PR therefore provisions, **in the same transaction**:

1. the from-node ACL as today, with action `allow-stateless`:
   `to-lport 1001 ip{4,6}.src==<mgmtPortIP> allow-stateless` (tier 2), plus
2. a **companion reply ACL** on the same switch:
   `from-lport 1001 ip{4,6}.dst==<mgmtPortIP> allow-stateless` (tier 2) —
   its own dbIDs (`ACLNetpolNodeReply`, mirroring `getAllowFromNodeACLDbIDs`)
   so it is idempotently created/updated and explicitly removed when the gate
   is off, and
3. for the UDN isolation surface, the same flip on `AllowHostPrimaryUDN` plus
   its own tier-0 egress companion
   `inport == @SecondaryPods && (ip.dst==<mgmtPortIP>) allow-stateless`
   (`AllowHostPrimaryUDNReply`) — required because the tier-0 egress deny
   (`DenyPrimaryUDN`, pri 1000) drops primary-UDN pod replies *before* the
   tier-2 switch companion could allow it; tiers evaluate in order.

## Live validation (why the companion is required — and what it buys)

Both halves were validated on a live OCP 4.22.25 cluster (ovn-k `c5a1a1ba`,
OVN 26.03.x, single pinned-CPU UDP sender workload), recorded in
`03-fix/fix.md` §Application records:

**The flip alone (A1) is INVALID.** ~90 s after rolling out an image with
only the verb flip, every `dns-default` pod's dns container began
crash-looping on all 3 nodes (restarts every ~50 s): kubelet liveness probes
(`http://<podIP>:8080/health`) timed out — requests reached the pod (tracked
flows present) but **no reply-direction datapath flows existed; replies were
dropped untracked**. Reproduced on demand on a single node (dns restarts
7→8 within ~2 min of flipping only the from-node ACLs); adding the
`ip4.dst==<mgmtIP>` companion restored probes and they stayed stable 3+ min;
companion-first ordering = zero broken window. With stateless+companion on
all 3 nodes the cluster was healthy throughout.

**The full shape (A2) buys, same-node pod↔pod (the surface this ACL governs):**

| condition | lookups/pkt | sender pps ceiling | node softirq | drop ratio |
| --- | --- | --- | --- | --- |
| same-node, stock (`allow-related`) | **4.98** | 158,977 | 0.93 cores | 28.5 % |
| same-node, A2 | **0.44 (11× less)** | **264,976 (+67 %)** | **0.37 cores (−60 %, at 67 % higher throughput)** | 65 % (receiver oversubscribed) |
| cross-node, stock | 4.69 | 153,150 | 1.4–1.5 cores/node | 35.3 % |
| cross-node, A2 | **4.7 (unchanged)** | ~150,000 | 1.5 cores/node | 36.3 % |

Captures: `03-fix/out-fixa/{red-stock-samenode,green-a2-capture,green-a2-crossnode}/`
+ analyses. The 11× lookups/pkt reduction confirms the stateful mgmt-port ACL
as the dominant per-packet cost on the *same-node* path: with the gate on,
the ACL-driven `pre_acl` hint chain and the per-port-zone ct passes vanish
from the hot megaflows.

## What this PR does NOT fix (the cross-node surface)

Cross-node numbers are **unchanged** by A2, and that is diagnostic: post-fix
megaflows for cross-zone traffic still show **`ct(zone=78,nat),recirc(…)`** on
the tunnel-ingress hot path (8.98 M packets on one megaflow,
`03-fix/out-fixa/green-a2-crossnode/m2.node-snapshots.txt:6688`; per-peer-zone
ct zones 76/77/78). That conntrack is emitted by the **OVN-K interconnect /
per-peer-zone transit pipeline** (`ls_...` transit switch ct zones, distinct
from the node-switch ACL machinery this PR removes), and it — not the mgmt-port
ACL — dominates cross-node per-packet cost on this OCP topology. We consider
that a separate upstream surface (OVN-K IC mode, plus the LB-hint behavior
below) and the **primary open item** for the reported production symptom
(single-CPU softirq saturation on cross-node UDP fan-in). This PR is the
OVN-K-side half OVN-K owns outright — its own unconditional stateful ACLs —
and is a strict improvement in every topology:

- With service load balancers present (every OpenShift node switch), northd
  independently emits `ls_in/out_pre_lb` p100 `ip → reg0[2]=1` →
  `pre_stateful` p110 `ct_lb_mark` for all IP packets — unconditional on ACL
  actions per the OVN 20.09 un-DNAT correctness decision
  (`ovn-northd.8.xml:620-652`; `northd.c:6718-6726`; the
  `enable-stateless-acl-with-lb` option only adds flows, `northd.c:8759-8779`).
  Pod-to-pod *service* traffic still pays that ct until **ovn-org/ovn**
  revisits the LB hint.
- Direct pod↔pod traffic on the same node switch (probes, node access,
  same-node workloads) gets the full effect measured above.

## Change

```
go-controller/pkg/config/config.go                      | feature field + CLI flag (EnableStatelessNetPol pattern)
go-controller/pkg/libovsdb/ops/db_object_types.go       | ACLNetpolNodeReply dbIDs type (mirrors ACLNetpolNode)
go-controller/pkg/libovsdb/ops/sample.go                | NetpolNodeReply → NetworkPolicySample (ACL observability parity)
go-controller/pkg/ovn/base_network_controller_policy.go | verb selection + companion create/update/delete in addAllowACLFromNode
go-controller/pkg/ovn/udn_isolation.go                  | AllowHostPrimaryUDN verb selection + AllowHostPrimaryUDNReply companion
go-controller/pkg/ovn/policy_test.go                    | companion expected-ACL helper; 6 new/extended specs (ipv4+ipv6)
go-controller/pkg/ovn/udn_isolation_test.go             | 2 new specs (gate on/off, full-DB assertions)
```

Behavior matrix (per node switch, no netpols; UDN surface analogous on the
secondary-pods port group):

| Gate | from-node ACL | companion reply ACL | Switch stateful? (northd) |
| --- | --- | --- | --- |
| off (default) | `allow-related` | absent (stale rows removed) | yes — identical to current |
| on | `allow-stateless` | `from-lport 1001 ip.dst==<mgmtIP> allow-stateless` | no (absent other stateful ACLs/netpols) |

Upgrade/rollback: `action` is in `getACLMutableFields`
(`libovsdb/ops/acl.go:26-30`), so a controller restart + node resync flips
existing rows in place; toggling the gate off re-runs `addAllowACLFromNode`
per node and removes the companion rows (strong-reference GC). Both
transitions are covered by unit specs.

## Known behavioral trade-off (why it is gated)

With the gate on, a pod under a default-deny **egress** NetworkPolicy no
longer gets its replies to node→pod flows via conntrack permitting — it gets
them via the companion ACL for the *node* only; replies to other peers still
need explicit egress allows, the same trade `k8s.ovn.org/acl-stateless`
netpol annotations make. **Open e2e items:** (a) default-deny-egress netpol +
node→pod reply flow, (b) primary-UDN pod probe replies (tier-0 companion),
(c) a datapath check that `ls_in_pre_acl` p100 hint flows disappear when the
gate is on (`ovn-sbctl lflow-list`).

## Test plan

- Unit (in this PR): ginkgo `AllowFromNode` — companion present+stateless and
  attached to the switch when gated; absent when not; in-place update of
  stale tier-0 rows when gated; gate-off rollback reverts the action and
  removes the companion (proves the removal path incl. strong-reference GC).
  ginkgo `UDN Isolation` — gate-on provisions stateless from-host + tier-0
  egress companion; gate-off reverts and removes. All ipv4+ipv6.
- Suggested e2e: the three scenarios above, plus the kubelet-probe regression
  that motivated the companion (deploy gate-on to a node, watch
  `dns-default`/health probes).

## Appendix: OpenShift deployment mechanics (for reviewers / backport consumers)

Findings from the live A1 rollout (full record in `03-fix/fix.md` §Application
records; validation image v2 = this patch with the gate defaulted on,
`03-fix/validation-image/v2/`):

- **Image-signature policy**: nodes reject quay-prefixed mirror references
  for Red Hat release payloads (`SignatureValidationFailed: A signature was
  required` for `quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:…`).
  A custom payload must be referenced by the **direct registry digest**
  (`<registry>/openshift/ovnkube@sha256:…`); policy default is
  `insecureAcceptAnything` outside Red Hat repos. The identical manifest was
  also pushed to the `openshift/release` mirror repo so registries.conf
  digest-resolution works, but the DaemonSet must reference the direct repo.
- **CNO reconciliation must be paused for the edit window**: ClusterVersion
  override unmanaged + scale `network-operator` to 0; patch only the
  `ovnkube-controller` container image of the `ovnkube-node` DaemonSet
  (that container owns `addAllowACLFromNode`/`setupUDNACLs`; master and
  ConfigMaps stay stock — an `ovnkube.conf` key would crash the stock master
  sharing the ConfigMap under strict gcfg parsing, which is why the
  validation build defaults the gate in the binary instead).
  `updateStrategy.maxUnavailable: 1` for a controlled rollout; full rollback
  = stock digest + restore CNO, verified to reconverge.
- **Post-rollout check**: every node's local nbdb must show BOTH
  `to-lport 1001 (ip4.src==<mgmtIP>) allow-stateless` AND its
  `from-lport 1001 (ip4.dst==<mgmtIP>) allow-stateless` companion — and
  CoreDNS must stay healthy (the A1 failure signature appears within ~90 s if
  the companion is missing).

## Related work & references

- ovs-dev "ovn-northd: introduce new allow-stateless ACL verb" (Apr 2021):
  https://mail.openvswitch.org/pipermail/ovs-dev/2021-April/382510.html
- ovs-dev "northd: Make work load balancer with stateless ACL" (2025):
  https://mail.openvswitch.org/pipermail/ovs-dev/2025-March/422274.html
- OVN 20.09 all-packets LB hint rationale: `ovn-northd.8.xml` (Egress
  Pre-ACLs / Ingress Pre-LB sections)
- northd allow-related reply bypass (the mechanism the companion replaces):
  `northd.c:8099-8110` (`ct.est && ct_mark.allow_established == 1` @ 65532)
- Red Hat FDP-1394: https://issues.redhat.com/browse/FDP-1394
- GeForce NOW on OVN-Kubernetes (production use of stateless ACLs for
  high-rate UDP):
  https://ovn-kubernetes.io/master/blog/2026/12/15/cloud-gaming-on-ovn-kubernetes-how-nvidia-geforce-now-runs-its-data-center-network
- Open item for the reported cross-node symptom: OVN-K interconnect
  per-peer-zone transit conntrack (zones 76/77/78 on this cluster;
  `ct(zone=78)` on the post-fix hot path) — separate surface, tracked in the
  incident's `01-research.md`/`report.md` follow-ups.
- Incident TRACE with live NB/SB captures anchoring every claim:
  `incidents/2026-12-30-ovnk-softirq-throughput/01-research.md` and
  `03-fix/fix.md` §Application records (evidence pack available to reviewers
  on request).

## OpenShift consumption notes

- The flag parses from both CLI and the CNO-rendered `ovnkube.conf`
  (`gcfg` tag), like every `OVNKubernetesFeature` gate; CNO exposure would be
  a cluster-network-operator follow-up.
- At the pinned release-4.22 ref, `dist/images/ovnkube.sh` builds an
  `--enable-stateless-netpol` flag variable but never passes it to a binary
  invocation (pre-existing quirk, lines 1256-1260/1722-1724) — this PR does
  not touch that script; OpenShift delivers feature gates via `ovnkube.conf`.
