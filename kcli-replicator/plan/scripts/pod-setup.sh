#!/usr/bin/env bash
# PCTR-107793 — create the "pod": a network namespace attached to br-int
# via a veth pair — exactly the OVN-Kubernetes pod interface model — and
# bind it to an OVN logical port so ovn-controller programs its flows.
#
# Usage: pod-setup.sh <version> <iface_id> <pod_ip/len> <pod_mac> <router_ip> <mtu>
set -euo pipefail
VER=$1; IFACE=$2; POD_CIDR=$3; MAC=$4; ROUTER=$5; MTU=$6
IMG="localhost/ovnkube:${VER}"
# (the image has an ENTRYPOINT; override it with the ovs-vsctl binary)
ovs(){ podman run --rm --privileged --net=host --entrypoint /usr/bin/ovs-vsctl \
  -v /var/lib/openvswitch:/var/lib/openvswitch \
  -v /run/openvswitch:/run/openvswitch \
  -v /var/log/openvswitch:/var/log/openvswitch \
  "$IMG" "$@"; }

ip netns add pod 2>/dev/null || true
ip link del veth-host 2>/dev/null || true
ip link add veth-host type veth peer name veth-pod
ip link set veth-pod netns pod
ovs --if-exists del-port br-int veth-host
ovs add-port br-int veth-host -- set interface veth-host external_ids:iface-id="$IFACE"
ip link set veth-host mtu "$MTU" up
ip netns exec pod ip link set lo up
ip netns exec pod ip link set veth-pod address "$MAC"
ip netns exec pod ip link set veth-pod mtu "$MTU" up
ip netns exec pod ip addr add "$POD_CIDR" dev veth-pod
ip netns exec pod ip route replace default via "$ROUTER"

echo "pod netns ready:"
ip netns exec pod ip -br addr
ovs show | tail -8
