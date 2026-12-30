# Upstream PR draft — openshift/ovn-kubernetes

> Prepared by the troubleshooting swarm (incident
> `incidents/2026-12-30-ovnk-softirq-throughput/`, PCTR-107793) as the
> `upstream-defect` contribution artifact per playbook §8. Not submitted —
> the owning team signs, DCO-signs, and opens the PR against
> `ovn-kubernetes/ovn-kubernetes` master (the openshift/ovn-kubernetes fork
> tracks it; release-4.22 carries the pinned ref `c5a1a1ba`).

---

**Title:** Add `--enable-stateless-mgmt-port-acl` to provision the per-node
management-port ACL as `allow-stateless`

**Type:** Enhancement / performance

## Summary

Every node switch carries exactly one OVN ACL even in a cluster with **zero
network policies**: the management-port ACL created unconditionally by
`addAllowACLFromNode` (`base_network_controller_policy.go:333`, introduced in
`385ca6bab`, 2020) with action **`allow-related`**. That single verb makes the
whole switch *stateful* in OVN northd (`has_stateful_acl` is computed from
`allow-related` actions only — `ovn/northd/en-ls-stateful.c:471-473`), so
northd emits the per-packet hints `ls_in/out_pre_acl` p100 `ip → reg0[0]=1`
and the commit-hint chain (`acl_hint` p7 `ct.new && !ct.est` →
`ls_stateful` `ct_commit`): **every IP packet, in both directions, on every
node switch, goes through conntrack** — one ct lookup per port-zone visited
plus an OVS recirculation/re-lookup per ct, even for workloads with no
policies at all.

This PR adds a feature gate, **`--enable-stateless-mgmt-port-acl`**
(`[OVNKubernetesFeature] enable-stateless-mgmt-port-acl`, default **false** =
zero behavior change). When enabled, the management-port ACL is provisioned
with OVN's **`allow-stateless`** action instead. The verb is upstream OVN's
own remedy for exactly this cost — introduced by the ovs-dev series
"ovn-northd: introduce new allow-stateless ACL verb" (Apr 2021), motivated by
*"we still commit 'allow' traffic to conntrack. This unnecessarily hits
performance"* — and this repository already binds it behind a gate for
NetworkPolicies (`EnableStatelessNetPol`, `gress_policy.go:231-234`). This PR
applies the identical, in-repo pattern to the one ACL OVN-K forces onto every
node switch. `allow-stateless` on a switch also removes the egress
(out-port-zone) ct pass for node→pod traffic, and the `action` field is
mutable in our ACL upsert (`libovsdb/ops/acl.go:27`), so a controller restart
+ node resync flips existing rows in place — no migration needed.

## Measured cost this addresses (incident 2026-12-30-ovnk-softirq-throughput)

Single pinned UDP sender, cross-node, OCP 4.22.25 (ovn-k `c5a1a1ba`, OVN
26.03.4, OVS 3.5.2, kernel 5.14.0-687):

- **4.83 OVS megaflow lookups per packet** on the sender node (703,460
  lookups/s at 145,525 pps; 22/22 sampled UDP megaflows carry
  `ct(zone=…,nat),recirc(…)`).
- **~6.6 µs of softirq CPU per packet on the `sendto()` CPU** — one core
  fully saturated (58.6 %si + 35.9 %sys, 0 %idle) while the pod reports
  386m = 19.3 % of its 2-core limit (softirq is never billed to the cgroup).
- The CPU-starved single-threaded receiver drops **35.4 %** of packets at
  socket rcvbuf (87.9 % under 8-way fan-in) while reporting ~13 % of its
  limit.
- All of the above with **zero NetworkPolicies** in the namespace;
  `EnableStatelessNetPol` off; the only ACL on the switch is
  `to-lport 1001 (ip4.src==<node-mgmt-IP>) allow-related`.

Independent corroboration that this cost is known and designed-around
upstream: FDP-1394 (states the all-packets-to-ct precondition), the
allow-stateless series' qperf numbers, Kube-OVN's tuning docs ("L2 LB …
requires calling the kernel's conntrack module and recirculate, resulting in
significant CPU overhead"), and NVIDIA GeForce NOW's production deployment
opting into `k8s.ovn.org/acl-stateless` policies because ordinary stateful
policies cost too much for high-rate UDP.

## What this PR deliberately does NOT fix (and why)

With service load balancers present — every OpenShift node switch — OVN
northd independently emits `ls_in/out_pre_lb` p100 `ip → reg0[2]=1`
→ `pre_stateful` p110 `ct_lb_mark` for **all** IP packets, per the OVN 20.09
un-DNAT correctness decision (`ovn-northd.8.xml:620-652`;
`northd.c:6718-6726` — unconditional on ACL actions, and unchanged by the
`enable-stateless-acl-with-lb` switch option, which only adds VIP-directed
and egress stateless flows, `northd.c:8341-8376, 8759-8779`). So on an
OCP-shaped cluster this PR removes the ACL-driven hints and the node→pod
egress ct, but pod-to-pod traffic still pays one ct per direction through
`ct_lb_mark` until **ovn-org/ovn** revisits the LB hint. We consider that a
separate, upstream-OVN discussion; this PR is the OVN-K-side half (the half
OVN-K owns outright: its own unconditional stateful ACL) and is a strict
improvement in every topology, with full effect on switches without LB VIPs.

## Change

```
go-controller/pkg/config/config.go                    | feature field + CLI flag (EnableStatelessNetPol pattern)
go-controller/pkg/ovn/base_network_controller_policy.go | addAllowACLFromNode verb selection (gress_policy.go pattern)
go-controller/pkg/ovn/policy_test.go                  | expected-ACL helper parameterized by action; 4 new specs
```

Behavior matrix:

| Gate | ACL action | Switch stateful? (northd) |
| --- | --- | --- |
| off (default) | `allow-related` | yes — identical to current |
| on | `allow-stateless` | no (absent other stateful ACLs/netpols) |

## Known behavioral trade-off (why it is gated)

`allow-related` on this ACL is what lets pod→node **replies** through
default-deny **egress** policies without a symmetric rule. With the gate on,
clusters relying on that implicit path for node→pod flows (health probes,
node access) under such policies must add explicit egress allows. This is the
same trade `k8s.ovn.org/acl-stateless` netpol annotations already make, opt-in
per cluster. **Open e2e item:** a default-deny-egress netpol + node→pod flow
regression test must accompany the gate before it is enabled by default
anywhere (it is off by default in this PR).

## Test plan

- Unit (in this PR): ginkgo specs in `pkg/ovn` — create with
  `allow-stateless` when gated; in-place update of an existing
  `allow-related` row when gated (upgrade path); both ipv4+ipv6; the 6
  pre-existing specs pin the ungated behavior.
- Suggested e2e (follow-up): node→pod connectivity and reply flow with (a) no
  policies, (b) default-deny ingress, (c) default-deny egress — the (c)
  reply case is the documented trade-off; plus a datapath-level check that
  `ls_in_pre_acl` p100 hint flows disappear when the gate is on
  (`ovn-sbctl lflow-list`).
- Perf: the incident's replicator harness (single pinned UDP sender) measures
  lookups/packet and per-CPU softirq before/after; on switches without LB
  VIPs expect lookups/packet 4.8 → ≤2 and the sender core's %si to collapse.

## Related work & references

- ovs-dev "ovn-northd: introduce new allow-stateless ACL verb" (Apr 2021):
  https://mail.openvswitch.org/pipermail/ovs-dev/2021-April/382510.html
- ovs-dev "northd: Make work load balancer with stateless ACL" (2025):
  https://mail.openvswitch.org/pipermail/ovs-dev/2025-March/422274.html
- OVN 20.09 all-packets LB hint rationale: `ovn-northd.8.xml` (Egress
  Pre-ACLs / Ingress Pre-LB sections)
- Red Hat FDP-1394: https://issues.redhat.com/browse/FDP-1394
- GeForce NOW on OVN-Kubernetes (production workaround via stateless ACLs):
  https://ovn-kubernetes.io/master/blog/2026/12/15/cloud-gaming-on-ovn-kubernetes-how-nvidia-geforce-now-runs-its-data-center-network
- Incident TRACE with live NB/SB captures anchoring every claim:
  `incidents/2026-12-30-ovnk-softirq-throughput/01-research.md` (this repo's
  evidence pack is available to reviewers on request)

## OpenShift consumption notes

- The flag parses from both CLI and the CNO-rendered `ovnkube.conf`
  (`gcfg` tag), like every `OVNKubernetesFeature` gate; CNO exposure would be
  a cluster-network-operator follow-up.
- At the pinned release-4.22 ref, `dist/images/ovnkube.sh` builds an
  `--enable-stateless-netpol` flag variable but never passes it to a binary
  invocation (pre-existing quirk, lines 1256-1260/1722-1724) — this PR does
  not touch that script; OpenShift delivers feature gates via `ovnkube.conf`.
