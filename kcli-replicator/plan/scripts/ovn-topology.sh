#!/usr/bin/env bash
# PCTR-107793 — OVN logical topology. Runs on the central node once both
# chassis are registered, and builds an OVN-Kubernetes-shaped fabric:
#
# ```mermaid
# flowchart LR
#     podA["pod-a<br/>10.128.1.5"] --- lsA["ls-a<br/>10.128.1.0/24 (node1)"]
#     podB["pod-b<br/>10.128.2.5"] --- lsB["ls-b<br/>10.128.2.0/24 (node2)"]
#     router["pctr-router<br/>10.128.1.1 / 10.128.2.1"]
#     lsA --- router --- lsB
#     lsA x geneve x lsB
# ```
#
# Stateful ACLs (allow-related) mirror OVN-Kubernetes' default per-port
# ACLs, so every packet walks ct(commit) -> recirc -> masked lookup.
# Cross-chassis traffic is geneve-encapsulated and ROUTED (TTL decremented),
# which makes the TTL fault/baseline knob meaningful (it is inert on a
# single node — see ../docs/replication-report.md).
#
# Usage: ovn-topology.sh <central_ip> <version>
set -euo pipefail
CENTRAL=$1; VER=$2
IMG="localhost/ovnkube:${VER}"
# (the image has an ENTRYPOINT; override it with the ovn ctl binaries,
#  and run privileged: SELinux enforcing + the ovnkube-node pod model)
nb(){ podman run --rm --privileged --net=host --entrypoint /usr/bin/ovn-nbctl "$IMG" --db=tcp:${CENTRAL}:6641 "$@"; }
sb(){ podman run --rm --privileged --net=host --entrypoint /usr/bin/ovn-sbctl "$IMG" --db=tcp:${CENTRAL}:6642 "$@"; }

# wait until BOTH chassis are registered in the SB
N=0
for i in $(seq 1 90); do
  N=$(sb show 2>/dev/null | grep -c "^Chassis ") || N=0
  [ "$N" -ge 2 ] && break
  sleep 2
done
[ "$N" -ge 2 ] || { echo "FATAL: expected 2 chassis in SB, saw $N"; sb show; exit 1; }

nb lr-add pctr-router 2>/dev/null || true
nb ls-add ls-a 2>/dev/null || true
nb ls-add ls-b 2>/dev/null || true
nb --may-exist lrp-add pctr-router rtoa 02:ac:10:01:00:01 10.128.1.1/24
nb --may-exist lrp-add pctr-router rtob 02:ac:10:02:00:01 10.128.2.1/24

nb --may-exist lsp-add ls-a rtoa-p
nb lsp-set-type rtoa-p router
nb lsp-set-options rtoa-p router-port=rtoa
nb lsp-set-addresses rtoa-p router

nb --may-exist lsp-add ls-b rtob-p
nb lsp-set-type rtob-p router
nb lsp-set-options rtob-p router-port=rtob
nb lsp-set-addresses rtob-p router

nb --may-exist lsp-add ls-a pod-a
nb lsp-set-addresses pod-a "02:ac:10:01:00:05 10.128.1.5"
nb --may-exist lsp-add ls-b pod-b
nb lsp-set-addresses pod-b "02:ac:10:02:00:05 10.128.2.5"

# stateful ACLs on both switches, both directions (=> ct in the datapath)
for sw in ls-a ls-b; do
  nb acl-add "$sw" from-lport 1002 "ip4" allow-related 2>/dev/null || true
  nb acl-add "$sw" to-lport   1002 "ip4" allow-related 2>/dev/null || true
done

echo "== ovn-nbctl show =="
nb show
echo "== ovn-sbctl show =="
sb show
