# Upstream trace: OVN-Kubernetes CNI datapath @ OpenShift 4.22.25

Phase-2 artifact (upstream-research). All clone citations are relative to
`.upstream/` in this repository (gitignored — recreate via §R); all `evidence/`
citations are relative to this incident directory. Target queries were
read-only through the ngc686 environment wrapper.

## T - Target

| Fact | Value | Established how |
| --- | --- | --- |
| Component | OVN-Kubernetes CNI, `ovnkube-node` DaemonSet (`openshift-ovn-kubernetes`), OVS kernel datapath `system@ovs-system` | swarm-lead intake + `evidence/ovnkube-node-inventory.txt:83-93` |
| Payload | OpenShift 4.22.25 (Kubernetes v1.35.10) | `evidence/env-verification.txt:16` |
| ovnkube image | `quay.io/openshift-release-dev/ocp-v4.0-art-dev@sha256:0c1d06726af37e50dc19e741207d8221f7c0700258813eeb40b09c84ecc0d8f5` — identical on all containers (kubecfg-setup, ovn-controller, ovn-acl-logging, northd, nbdb, sbdb, ovnkube-node) | `evidence/ovnkube-node-inventory.txt:118,152,178,235,264,298` |
| ovn-kubernetes source ref | `openshift/ovn-kubernetes` @ `c5a1a1ba2d92defe6245caaa342cb021ba311fd3` (release payload, resolved by swarm-lead via `oc adm release info`) | coordination bundle; verified in clone (§R) |
| OVS userspace/kernel | OVS `3.5.2-72.el9fdp.3` | `evidence/m0.loadoff-node-scan.txt:2634` (`ovs_version`) |
| OVN (northd/controller) | `26.03.4-70.el9fdp-21.8.0-82.14` | `evidence/ovn-version-m0.txt` — `ovn-controller` container log line `OVN internal version is : [...]`, captured read-only this phase via `oc logs … -c ovn-controller` |
| Kernel / OS | `5.14.0-687.69.1.el9_8`, RHCOS 9.8.20261123-0 | `evidence/env-verification.txt:3-5` |
| Architecture | Zone-based OVN-K (each `ovnkube-node` pod runs its own `northd`/`nbdb`/`sbdb`; `--zone m0.ngc686.lab.local`), local gateway mode, geneve 6081, cluster MTU 1400, `EnableStatelessNetPol:false`, `EnableUDPAggregation:true`, `--enable-multicast` | `evidence/ovnkube-node-inventory.txt:235-302,481-482`; `evidence/network-config.txt` |
| cluster-network-operator ref | `openshift/cluster-network-operator` @ `c3e2e335a4d52f4e5f97e35a9428305bd8075a94` (context only; not cloned — CNO's effective output was pinned read-only from the target: Network CR + rendered `ovnkube.conf`, see above) | coordination bundle |

## R - Replication

Clones (`.upstream/` is gitignored; hashes recorded so the substrate is
re-creatable):

    git clone https://github.com/openshift/ovn-kubernetes.git .upstream/ovn-kubernetes
    git -C .upstream/ovn-kubernetes checkout c5a1a1ba2d92defe6245caaa342cb021ba311fd3
    git clone --depth 1 --branch v26.03.3 https://github.com/ovn-org/ovn.git .upstream/ovn
    git clone --depth 1 --branch v3.5.2 https://github.com/openvswitch/ovs.git .upstream/ovs

| Repo | Pinned ref | Verified commit | Relationship |
| --- | --- | --- | --- |
| `.upstream/ovn-kubernetes` | `c5a1a1ba2d92defe6245caaa342cb021ba311fd3` | same (checked out; 2026-11-13, "Merge pull request #3628 from openshift/sync-release-5.0-to-release-4.22-11-11-2026") | on `origin/release-4.22`; `git describe --tags` = `v0.3.11-12117-gc5a1a1ba2`; no upstream tag contains it |
| `.upstream/ovn` | `v26.03.3` | `4c5118fc40d54f2f8d52781bc205ba185808d7d0` (2026-09-18) | **closest upstream tag** to the target's RHEL-internal `26.03.4-70.el9fdp` — upstream `v26.03.4` does not exist (checked `git ls-remote --tags`); one patch-level drift, recorded as approximation |
| `.upstream/ovs` | `v3.5.2` | `774b5c70dd3e25615518333cab8b21da881cf710` (2025-08-29) | matches the target's OVS train `3.5.2-72.el9fdp.3` (RHEL build of the 3.5.2 series) |

github.com was reachable; issue/PR corroboration was performed via web search
(§C). The pinned facts from the live target were re-pinned read-only through
the wrapper this phase, including two new captures (see §A): the zone's NB/SB
DBs are queryable inside the `ovnkube-node` pod (`ovn-nbctl`/`ovn-sbctl`
against the local `nbdb`/`sbdb` containers), which gave ground-truth logical
pipelines and ACL state for the failing switch.

## A - Anchor

### Failure-to-source mapping

Observed datapath megaflows (`evidence/m0.loadon-node-scan.txt:2924-2950`)
→ SB logical flows (captured this phase into `evidence/sb-lflow-list-m0.txt`)
→ OVN/ovn-kubernetes source at the pinned refs:

1. **Every pod-egress packet does `ct(zone=38,nat),recirc(0x1506cb)`**
   [`evidence/m0.loadon-node-scan.txt:2924`, 22.97M packets] = the compiled
   form of `ls_in_pre_stateful` priority 100 `match=(reg0[0] == 1),
   action=(ct_next;)` [`evidence/sb-lflow-list-m0.txt:874`]. The hint
   `reg0[0]` is set for **every IP packet** by `ls_in_pre_acl` priority 100
   `match=(ip), action=(reg0[0] = 1; next;)`
   [`evidence/sb-lflow-list-m0.txt:716`]. OVN northd emits that hint flow
   whenever the logical switch has a stateful ACL: documented upstream at
   `.upstream/ovn/northd/ovn-northd.8.xml:575-600` ("If stateful ACLs are
   used in the logical datapath, a priority-100 flow is added that sets a
   hint … for table Pre-stateful to send IP packets to the connection
   tracker"); the condition is `ls_stateful_rec->has_stateful_acl`
   [`.upstream/ovn/northd/northd.c:6800-6801`] computed in
   `.upstream/ovn/northd/en-ls-stateful.c:414-473`: any ACL with action
   `allow-related` on the switch **or its port groups**.
2. **A second ct with the out-port's zone per switch visit**
   (`recirc_id(0x1506cb),in_port(25)…actions:ct(zone=41,nat),recirc(0x1506cc)`
   [`evidence/m0.loadon-node-scan.txt:2927`] — 22,967,039 packets vs the
   22,967,250 of the first-ct flow at :2924, proving it is the direct
   continuation of the same packets) = `ls_out_pre_acl`
   priority 100 `ip → reg0[0]=1` [`evidence/sb-lflow-list-m0.txt:1341`] +
   `ls_out_pre_stateful` `ct_next` [`evidence/sb-lflow-list-m0.txt:1351`].
   So each packet pays one conntrack invocation in the **in-port's zone**
   and one in the **out-port's zone** — that is the "per-port-pair" zone
   pattern (38 = sender pod's port zone, 41 = pctr-server's port zone;
   MAC↔port mapping from `evidence/nb-show-m0.txt`-era `ovn-nbctl show`
   output captured this phase and the receiver MAC `0a:58:ac:16:00:91` =
   `pctr-107793_pctr-server-58ff88964-klkd7`). Upstream corroboration of the
   dual ingress+egress lookup design: the 2025 ovs-dev series states "before
   v23.03.0 … there was a lookup in ingress and in the egress of all
   packets" (see §C).
3. **The stateful trigger with zero network policies is OVN-Kubernetes'
   management-port ACL.** The failing switch carries exactly one ACL:
   `to-lport 1001 (ip4.src==172.22.0.2) allow-related [tier 2]`
   [`evidence/nb-acl-list-m0.txt`], where `172.22.0.2` is the node's
   `k8s-m0` management-port address. It is created unconditionally on every
   node switch by `addAllowACLFromNode`
   [`.upstream/ovn-kubernetes/go-controller/pkg/ovn/base_network_controller_policy.go:333-347`,
   called from `base_network_controller.go:814`], with action
   `nbdb.ACLActionAllowRelated`. Design intent: allow node→pod traffic and
   implicitly permit pod→node replies without a symmetric rule.
4. **Services make it worse but are not required**: every OCP node switch
   also carries the cluster's service load balancers (16 LB UUIDs attached
   [`evidence/nb-switch-config-m0.txt`]; all cluster services in
   `evidence/nb-lb-list-m0.txt`), so `ls_in_pre_lb` priority 100
   `match=(ip), action=(reg0[2] = 1; next;)`
   [`evidence/sb-lflow-list-m0.txt:724`] also fires for every packet and
   drives `ct_lb_mark` at `ls_in/ls_out_pre_stateful` priority 110
   [`evidence/sb-lflow-list-m0.txt:872-873,1350`]. Upstream rationale for
   sending *all* packets (not just VIP-bound ones) to conntrack when any LB
   exists — the OVN 20.09 decision: invalid reply packets must be un-DNATed
   or backends can reset connections [`.upstream/ovn/northd/ovn-northd.8.xml:620-652`].
   With `reg0[2]` set, pre_stateful priority 110 (`ct_lb_mark`) shadows
   priority 100 (`ct_next`); both compile to the observed `ct(zone=X,nat)`.
5. **Conntrack commits for new connections**: `ls_in_stateful` /
   `ls_out_stateful` priority 100 `match=(reg0[1] == 1), action=(ct_commit …)`
   [`evidence/sb-lflow-list-m0.txt:1204-1205`] — the hint comes from
   `ls_in_acl_hint` priority 7 `match=(ct.new && !ct.est)` with the upstream
   comment "All new traffic should be committed to conntrack if there are
   stateful ACLs present" [`.upstream/ovn/northd/northd.c:6806-6818`]. This
   refines 00-incident.md's "commit per packet": **every packet pays 2 ct
   lookups; only the first packet of a connection additionally pays the
   commit** (measured +11,483 entries/12 s new UDP flows on m1 — consistent).
6. **Per-port conntrack zones come from ovn-controller, not northd**:
   `ct_zone_handle_port_update` assigns each port binding its own zone
   (bitmap scan of 1..65535, "We assume that there are 64K zones and that we
   own them all" [`.upstream/ovn/controller/ct-zone.c:455-460`]), persisted
   as `ct-zone-<port>` in br-int external_ids and in the OVSDB `CT_Zone`
   table with limits [`.upstream/ovn/controller/ct-zone.c:317-344`]. Design
   intent: per-port zone scoping so stateful-ACL state is per logical port
   and stale entries can be flushed per port (OVS/OVN Conf'24 slides:
   "conntrack zones — each VIF gets one (ovn-controller) — used for
   stateful firewalling (ACL)", §C).
7. **Why `recirc` after every ct**: OVS cannot continue translating past an
   action whose effect on the packet (here: `ct_state`, and possibly NAT
   rewriting) is only knowable after execution — translation "freezes",
   assigns a recirculation ID, and the datapath re-looks-up the packet with
   that ID [`.upstream/ovs/ofproto/ofproto-dpif-xlate.c:291-316`]. Hence the
   `recirc(0x…)` + second `masked_flow_lookup` per ct observed as
   3.30M lookups/s for ~745k pps (≈4.4 lookups/packet end-to-end).
8. **Cross-node traffic re-pays ct on every node visit**: conntrack state is
   node-local by design — `ls_out_pre_lb` priority 110 clears it at the
   gateway boundary (`outport == "jtor-GR_…" | "jtor-ovn_cluster_router" |
   "br-ex_…" | "etor-GR_…" → ct_clear`
   [`evidence/sb-lflow-list-m0.txt:527-528,647-648,1786`]), matching the
   observed `ct_clear,check_pkt_len(…),le(set(tunnel(…geneve…)))`
   megaflows [`evidence/m0.loadon-node-scan.txt:2929,2931`]; the decap side
   re-enters the stateful pipeline (`…geneve…, actions: …
   le(ct(zone=41,nat),recirc(…))` [`evidence/m0.loadon-node-scan.txt:2950`]).
9. **Geneve encap is the OVN distributed-routing overlay**: OVN-K defaults to
   geneve (`.upstream/ovn-kubernetes/go-controller/pkg/config/config.go:107,996`)
   because geneve's option space carries the tunnel key (datapath id + logical
   in/out port metadata, >32 bits/packet); with VXLAN the ranges shrink to
   12 bits [`.upstream/ovn/ovn-architecture.7.xml:1180-1240,2820-2823`]. In
   the zone-based local-gateway topology, cross-node pod traffic always
   crosses GR → transit switch → geneve (the tunnel-cost escape hatch
   "no-overlay/BGP" is a separate, newer design — OKEP-5259, §C). Cost is
   acknowledged upstream as ~100 bytes of MTU overhead (cluster MTU 1400;
   `evidence/network-config.txt:81`).
10. **Egress softirq on the sendto() CPU with RPS disabled is a
    kernel+distro default, not an OVN-K choice**: veth xmit → `netif_rx`
    processes on the sending CPU; RPS (software steering at
    `netif_rx`/`netif_receive_skb` time) is off unless `rps_cpus` is written
    (kernel docs, §C). `rps_cpus=0` on all 6,602 queues
    [`evidence/node-scan-analysis.txt:36,75,114`]. grep of the ovn-k clone
    finds **no** `rps_cpus`/RPS/RFS code anywhere — its only steering-adjacent
    code is ethtool channel counts and GRO toggles for the
    `EnableUDPAggregation` feature (below). Red Hat's own docs enable RPS/RFS
    via a hand-written MachineConfig only for special cases (IBM Z, §C) —
    i.e. the OCP/RHCOS default is off.
11. **`EnableUDPAggregation:true` is upstream's own mitigation for exactly
    this workload shape** ("improve the performance of containers that
    transmit lots of small UDP packets … aggregated before passing through
    the kernel network stack"
    [`.upstream/ovn-kubernetes/go-controller/pkg/config/config.go:356-362`]):
    CNI sets `rx-gro`, `rx-udp-gro-forwarding`, `gro_flush_timeout=50µs` and
    RxCount=NumCPU on pod veths
    [`.upstream/ovn-kubernetes/go-controller/pkg/cni/helper_linux.go:71-100`]
    and `rx-udp-gro-forwarding` on the uplink, **disabling the feature
    cluster-wide with only a klog warning if the uplink call fails**
    [`.upstream/ovn-kubernetes/go-controller/pkg/node/gateway.go:359-376,438-447`].
    On the target the feature is enabled (parsed config
    `EnableUDPAggregation:true`; no disable warning in `ovnkube-node` logs —
    checked read-only this phase) yet the measured 4.4 lookups/packet implies
    aggregation did **not** engage on this path — handed to the replicator
    (§Fix directions).
12. **TTL megaflow split (H10) is OVS megaflow mask learning, inert**:
    datapath megaflow masks are computed per installed flow from
    "dependencies that megaflow must match"
    [`.upstream/ovs/ofproto/ofproto-dpif-upcall.c:240`], and ct-bearing flows
    force certain fields unwildcarded
    [`.upstream/ovs/lib/conntrack.c:2216-2228`]. The replicator's TTL=255
    replies hit a different rule-dependency set (own continuation bucket,
    `…,ttl=255,… → ct_clear,set(tunnel…),set(ipv4(ttl=254))`
    [`evidence/m0.loadon-node-scan.txt:2929,2931`]), so their learned mask
    pins `ttl` while sibling flows wildcard it. No behavioral divergence
    (fault-vs-baseline ±2 %, 00-incident.md H10).

### Local vs upstream@ref drift

None found. The DaemonSet/config is stock for OCP 4.22.25 (00-incident.md
"Classification note": stock DS/config, no target drift); the pinned
ovn-kubernetes ref is the release payload itself. Two recorded, bounded
approximations on the *research substrate* (not the target): (a) OVN anchored
at upstream `v26.03.3` vs target's RHEL-internal `26.03.4-70.el9fdp` (patch-
level drift; the anchored functions — `en-ls-stateful.c`, `build_acl_hints`,
`ct-zone.c` — are unchanged in that window to the best of this trace's
knowledge, but this is an approximation, recorded); (b) OVS anchored at
`v3.5.2` vs `3.5.2-72.el9fdp.3` (same series). No version skew between the
components themselves: OVS/OVN/ovn-k all ship in one payload image digest.

### Bisect: introducing commit

Not applicable in the `git bisect` sense: **no known-good ref exists** — the
behavior is the stock fast path at every ref (the load-off counterfactual
already proves necessity; there is no ref where pod-to-pod traffic skips ct
on an OCP-shaped topology). Instead, per the coordination bundle, the
introducing decisions for the key design choices:

| Design decision | Introduced by | Evidence |
| --- | --- | --- |
| Stateful (`allow-related`) management-port ACL on every node switch | ovn-kubernetes commit `385ca6bab` — *"ovn: add allow-from-node ACL when adding management port"*, Dan Williams, 2020-01-26 (`git log -S addAllowACLFromNode`); the `allow-related` verb is already in that commit's `addAllowACLFromNode` | verified in clone via `git show 385ca6bab:go-controller/pkg/ovn/policy_common.go` |
| All packets → conntrack when a switch has any LB (un-DNAT correctness) | OVN 20.09 change, rationale recorded in `ovn-northd.8` ("Prior to OVN 20.09 we were setting the reg0[0] = 1 only if the IP destination matches the load balancer VIP…") | `.upstream/ovn/northd/ovn-northd.8.xml:620-652` |
| Pre-ACL `ip → reg0[0]=1` hint when stateful ACLs exist | same 20.09-era northd pipeline design | `.upstream/ovn/northd/ovn-northd.8.xml:575-600` |
| `allow-stateless` ACL verb (upstream's escape hatch) | ovs-dev patch series "ovn-northd: introduce new allow-stateless ACL verb", Ihar Hrachyshka, Apr 2021 — explicitly motivated by the measured cost ("we still commit 'allow' traffic to conntrack. This unnecessarily hits performance") and ships qperf UDP/TCP numbers | https://mail.openvswitch.org/pipermail/ovs-dev/2021-April/382510.html |
| Per-port ct zones by ovn-controller | `controller/ct-zone.c` (Red Hat, 2024) + OVS/OVN Conf'24 walkthrough | `.upstream/ovn/controller/ct-zone.c:1-19,317-344,406-470` |
| `enable-stateless-acl-with-lb` NB option (stateless ACLs coexisting with LBs) | 2025 ovs-dev series "northd: Make work load balancer with stateless ACL"; present at the pinned OVN train, default **false** [`.upstream/ovn/northd/northd.c:915-922`] | https://mail.openvswitch.org/pipermail/ovs-dev/2025-May/423273.html |
| UDP GRO aggregation feature gate | ovn-k `EnableUDPAggregation` (`--enable-udp-aggregation`), enabled by CNO in current OCP | `.upstream/ovn-kubernetes/go-controller/pkg/config/config.go:356-362` |

### Designed-pattern walk

Pattern name: **stateful logical-switch pipeline with per-port conntrack
zones**, wrapped in a **distributed overlay router** (OVN-K zone-based
architecture).

Hops (seam crossed at each hop):

1. Pod `sendto()` → veth xmit → `netif_rx` on the same CPU (kernel seam;
   RPS decision point — disabled).
2. veth → br-int kernel datapath: megaflow lookup (OVS seam — datapath vs
   flow table).
3. `ls_in_pre_acl`/`ls_in_pre_lb` set per-packet hints because the switch is
   stateful (mgmt ACL) and load-balanced (services) — OVN logical-pipeline
   seam (NB → SB logical flows, generated by northd).
4. `ls_in_pre_stateful`/`ls_out_pre_stateful` execute `ct_next` in the
   in-port/out-port zones (OVN ↔ netfilter conntrack seam); commit happens in
   `ls_in/ls_out_stateful` for `ct.new` packets (hint-driven).
5. Each ct is terminal for the datapath → OVS recirculation seam (re-lookup
   per ct).
6. Egress to another node: `ls_out_pre_lb` `ct_clear` → GR → transit switch →
   geneve encap (OVN-K gateway seam — state is deliberately node-local) →
   peer node decap → full stateful pipeline again.
7. Primitive layer: OVS megaflow mask learning + conntrack zones (per-port,
   allocated by ovn-controller).

The misbehavior originates at hop 3-4: **the default path is stateful by
construction** — OVN-K's own per-node ACL (plus OCP's ever-present service
LBs) forces every packet on every node visit through ≥2 conntrack invocations
+ 1-2 recirculated re-lookups, regardless of network policies. The
single-CPU placement (hop 1) and cgroup accounting invisibility are
environment-level amplifiers that turn a per-packet cost into a
single-threaded workload's outage.

## C - Corroboration

Upstream's own record that this cost is known, designed, and being worked
around:

- **Red Hat FDP-1394** (bug): states the design as a problem precondition —
  "In general, if an OVN logical switch has at least one stateful ACL
  (action=allow-related) … all packets are sent to conntrack (to allow
  proper handling of replies)". https://issues.redhat.com/browse/FDP-1394
- **ovs-dev allow-stateless series (Apr 2021)**: measures the cost of
  stateful-by-default ("unnecessarily hits performance", qperf UDP/TCP/SCTP
  deltas) and introduces `allow-stateless` to bypass ct.
  https://mail.openvswitch.org/pipermail/ovs-dev/2021-April/382510.html
- **ovs-dev "Make work load balancer with stateless ACL" (Mar-May 2025)**:
  confirms the dual ingress+egress ct lookup ("there was a lookup in ingress
  and in the egress of all packages" pre-v23.03) and adds
  `enable-stateless-acl-with-lb`.
  https://mail.openvswitch.org/pipermail/ovs-dev/2025-March/422274.html
- **OVS/OVN Conf 2024 — "(P)sampling kubernetes network policies"** (Red
  Hat): per-VIF ct zones, `in_pre_stateful: action: ct_next(dnat)` /
  `commit(zone=vif1-zone)` stage walkthrough for OVN-K.
  http://openvswitch.org/support/ovscon2024/slides/OVS_OVN%20Conf%2024_%20_(P)sampling%20kubernetes%20network%20policies_%20.pdf
- **NVIDIA GeForce NOW on OVN-Kubernetes** (ovn-kubernetes.io blog,
  2026-12-15): a production high-rate-UDP deployment that *must* opt into
  `k8s.ovn.org/acl-stateless` policies because ordinary stateful policies
  cost too much — direct production corroboration of the stateful-default
  tax on UDP-heavy workloads.
  https://ovn-kubernetes.io/master/blog/2026/12/15/cloud-gaming-on-ovn-kubernetes-how-nvidia-geforce-now-runs-its-data-center-network
- **Red Hat OCP docs (4.18, IBM Z host practices)**: enable RPS/RFS via
  MachineConfig — proving OCP does **not** enable it by default and that
  Red Hat treats softirq steering as a cluster-admin lever.
  https://docs.redhat.com/en/documentation/openshift_container_platform/4.18/html/scalability_and_performance/ibm-z-recommended-host-practices
- **Linux kernel scaling docs**: RPS semantics (`netif_rx`/`netif_receive_skb`
  bottom-half steering; suggested configs; per-flow single-CPU trade-off).
  https://docs.kernel.org/networking/scaling.html
- **David Ahern, "XDP vs OVS"**: OVS kernel datapath softirq saturation on a
  single CPU (~86 % `%soft` at 1.5M pps; saturation earlier with any
  competing process) — same placement behavior as measured here.
  https://people.kernel.org/dsahern/xdp-vs-ovs
- **HotCloud'19 (Lei et al.)**: container overlay networks consume 2-3× CPU
  vs native; single-flow throughput capped by one core — academic
  corroboration of the mechanism.
  https://usenix.org/system/files/hotcloud19-paper-lei.pdf
- **Kube-OVN performance-tuning docs**: "The L2 LB implementation of OVN
  requires calling the kernel's conntrack module and recirculate, resulting
  in a significant CPU overhead … around 20 %" — independent measurement of
  the same ct+recirc cost.
  https://kubeovn.github.io/docs/v1.12.x/en/advance/performance-tuning
- **OVN-K no-overlay OKEP-5259**: names the geneve overlay as the default
  east-west transport and defines the BGP/no-overlay escape hatch.
  https://github.com/ovn-kubernetes/ovn-kubernetes/blob/master/docs/okeps/okep-5259-no-overlay.md
- OpenShift OCPBUGS search did **not** surface a ticket with this exact
  signature (single-CPU softirq saturation at low container-reported CPU
  with UDP rcvbuf drops); nearest Red Hat records are FDP-1394 (design
  statement) and the IBM Z RPS guidance. Recorded as a gap: no existing
  upstream issue found that matches the full signature — this incident
  appears to be an unreported combination.

## E - Trace chain

| Observed | Local artifact | Upstream@ref | Design intent | Divergence point |
| --- | --- | --- | --- | --- |
| Every pod-egress megaflow carries `ct(zone=38,nat),recirc` [m0.loadon-node-scan.txt:2924] | SB `ls_in_pre_acl` p100 `ip→reg0[0]` + `ls_in_pre_stateful` p100 `ct_next` [sb-lflow-list-m0.txt:716,874] | ovn-northd.8.xml:575-600; northd.c:6800-6818 @ ovn v26.03.3 | ct lookup before ACL stage whenever the switch is stateful | none — stock behavior; trigger is OVN-K's own mgmt ACL |
| Only ACL on failing switch is `ip4.src==172.22.0.2 allow-related` [nb-acl-list-m0.txt] | mgmt-port ACL via `addAllowACLFromNode` [base_network_controller_policy.go:333; base_network_controller.go:814] | ovn-k @ c5a1a1ba; introduced 385ca6bab (2020) | allow node→pod traffic with implicit reply tracking | none — stock; the stateful verb is the root design choice |
| Second ct per packet in out-port zone (41) [m0.loadon-node-scan.txt:2927] | `ls_out_pre_acl` p100 + `ls_out_pre_stateful` `ct_next` [sb-lflow-list-m0.txt:1341,1351] | ovn-northd.8.xml Egress Pre-ACLs; dual-direction hints | per-direction ct state for reply/related matching | none |
| ct_commit for new flows; +11,483 entries/12 s churn | `ls_in_stateful` p100 `reg0[1]==1 → ct_commit` [sb-lflow-list-m0.txt:1204] | northd.c:6806-6818 ("All new traffic should be committed…") | allow-related semantics require commit | none |
| LB hint fires too (16 service LBs on switch) [nb-switch-config-m0.txt] | `ls_in_pre_lb` p100 `ip→reg0[2]` [sb-lflow-list-m0.txt:724] | ovn-northd.8.xml:620-652 (OVN 20.09 decision) | un-DNAT invalid reply packets for LB correctness | none — OCP always has services |
| Per-port zone numbers (37/38/39/41; host 64000, masq 64001) | zone per port binding; persisted `ct-zone-<port>` | controller/ct-zone.c:406-470 @ ovn v26.03.3 | per-port state scoping + per-port flushability | none |
| `recirc` + 2nd masked lookup after every ct (4.4 lookups/pkt) | datapath megaflows | ofproto-dpif-xlate.c:291-316 @ ovs v3.5.2 | ct changes packet metadata; pipeline must restart | none |
| `ct_clear` before geneve encap; re-ct after decap [m0.loadon-node-scan.txt:2929,2950] | `ls_out_pre_lb` p110 `ct_clear` for jtor/br-ex/tstor outports [sb-lflow-list-m0.txt:527,647,1786] | OVN-K zone-based design: conntrack state is node-local | correct per-node stateful semantics | none — makes cross-node cost ≥2 node visits |
| Geneve encap/decap per cross-node packet | EncapType geneve default [config.go:107,996] | ovn-architecture.7.xml:1180-1240,2820-2823 | geneve option space carries logical metadata | none; escape hatch exists (OKEP-5259 no-overlay) |
| All work on sendto()/IRQ CPU; `rps_cpus=0` on 6,602 queues [node-scan-analysis.txt] | no RPS code in ovn-k clone (grep); RHCOS default | kernel scaling docs; Red Hat IBM Z MCO pattern | kernel default: same-CPU processing; steering is opt-in | **environment default, not drift** (documented default, no OCP knob) |
| Pod reports 12-19 % CPU while its CPU is 92-100 % busy | kubelet/metrics-server cgroup accounting | kernel cgroup CPU accounting excludes softirq | container accounting contract | **environment/observability gap** |
| TTL=255 replies get own megaflow bucket (perf-inert, ±2 %) | m0.loadon-node-scan.txt:2929,2931 | ofproto-dpif-upcall.c:240; lib/conntrack.c:2216-2228 @ ovs v3.5.2 | megaflow masks = per-flow dependency sets | none |
| `EnableUDPAggregation:true` but 4.4 lookups/pkt (no aggregation benefit) | helper_linux.go:71-100; gateway.go:438-447 | ovn-k @ c5a1a1ba | upstream mitigation for small-packet UDP floods | open — feature enabled but not engaging on this path; replicator to verify (ethtool -k, gro_flush_timeout, GRO conditions) |

## Classification

**Primary: `upstream-defect`** — a design-level performance defect (not a
correctness bug) present at the pinned upstream ref. The dominant cost —
every pod-to-pod packet paying ≥2 per-port-zone conntrack invocations plus
1-2 recirculated megaflow re-lookups on every node visit, at ~6.6 µs/packet —
is intrinsic to the stock OVN-Kubernetes/OVN fast path at `c5a1a1ba` +
OVN `26.03.4`: OVN-K unconditionally provisions a stateful `allow-related`
management-port ACL on every node switch (385ca6bab, 2020), OVN's pipeline
then sends **all** IP packets through conntrack whenever any stateful ACL or
any LB exists (OVN 20.09 decision, ovn-northd.8.xml), and an OpenShift node
switch always has both (mgmt ACL + service LBs). No configuration removes it
at this ref: `EnableStatelessNetPol` only affects actual NetworkPolicies
(zero here), and the mgmt ACL + LB-driven ct hints are independent of
netpols; the `enable-stateless-acl-with-lb` escape hatch exists in OVN but
defaults off and OVN-K does not use it. Upstream's own record treats the
cost as a known limitation (the allow-stateless series was motivated by it;
GeForce NOW works around it in production; FDP-1394 states the behavior).

Rejected alternatives: `version-skew` — no drift; all components ship in one
payload image, stock DS/config, and the anchored OVS/OVN series match.
`local-divergence` — nothing local diverges from upstream (target is stock;
RPS=0 is the documented default). `usage-violation` — a single-threaded
660k pps UDP stream is ordinary traffic; upstream ships a feature gate
explicitly aimed at "containers that transmit lots of small UDP packets",
i.e. this usage is anticipated, and no upstream document states a per-CPU
pps ceiling as a usage constraint.

Two **environment-classified amplifiers** are necessary for the observed
failure shape (single-threaded starvation + invisibility) and are recorded
per the playbook table: (1) kernel/RHCOS softirq placement with RPS/RFS
disabled — concentrates the per-packet cost on the workload's own CPU;
(2) the cgroup-based container CPU accounting gap — softirq time is never
billed to the pod, making the saturation invisible to every standard
dashboard. Without the upstream per-packet cost these amplifiers are inert
(load-off floor: 0.31 softirq-cores), so the upstream defect remains the
root classification; the amplifiers shape the blast radius.

## Fix directions

Inputs for fix-engineer (phase 4). Classification is `upstream-defect`, so
the preferred shapes are upstream remedies / config alignment; environment
mitigations follow for the amplifiers.

1. **Replicator (prerequisite for any fix)**: standalone OVS+OVN replicator
   at the pinned versions reproducing the megaflow signature; then
   counterfactuals, each toggling exactly one variable and measuring
   lookups/packet + µs/packet softirq:
   - drop the mgmt ACL to `allow-stateless` and/or set NB
     `enable-stateless-acl-with-lb=true` on the node switch (verify at OVN
     v26.03.3: northd.c:915-922; this should collapse the ct hints);
   - strip LBs from the switch (isolates the OVN-20.09 LB contribution);
   - enable RPS/RFS on veth+geneve queues (environment counterfactual for
     the single-CPU concentration — the incident's open question);
   - verify UDP aggregation engagement (`ethtool -k` `rx-udp-gro-forwarding`
     on uplink + veths, `gro_flush_timeout` on veths) and whether
     aggregating this traffic shape is expected at all (1200 B payloads,
     50 µs flush timeout) — explains the observed non-engagement.
2. **Upstream-shaped fixes** (upstream-defect): propose to openshift/ovn-kubernetes —
   make the management-port ACL `allow-stateless` behind a feature gate
   (upstream already has `allow-stateless` + `enable-stateless-acl-with-lb`;
   the mgmt ACL is one-way host→pod and its reply path is covered by the
   join/masquerade zones, so statelessness there is plausible — needs the
   replicator to prove no reply regression). Upstream PR draft + OCPBUGS/RFE
   citing this trace.
3. **Environment mitigations** (documented, Red Hat-pattern): RPS/RFS
   MachineConfig for affected nodes (IBM Z doc precedent); workload guidance
   (spread sender/receiver threads — already in 00-incident §Mitigation).
4. **Detectability** (mandatory): per-CPU `%softirq` monitoring + alert when
   node softirq concentration coincides with low container-reported CPU;
   alert on UDP `RcvbufErrors` rate; document the "drops at ~15 % reported
   CPU" signature in the report's action table.

Open questions handed forward: why UDP aggregation did not engage (11);
exact in-softirq split (needs perf — absent on RHCOS; replicator
differential profiles); OVN 26.03.3↔26.03.4-70.el9fdp delta on the anchored
functions (approximation recorded in §R); no matching OCPBUGS ticket found
(§C gap) — the report may propose filing one.
