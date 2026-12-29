#!/usr/bin/env bash
# PCTR-107793 — deploy the 2-VM kcli/OVN replication environment.
#
# Usage (on the kcli hypervisor): kcli-replicator/deploy.sh
#
# Steps:
#   0. verifies the OpenShift 4.20.52 image artifact (ovnkube-image-prep.sh)
#   1. assembles plan/files/ (traffic_gen.py from the repository root)
#   2. serves kcli-replicator/artifacts/ over HTTP on the underlay gateway
#      (opens the port in the firewalld zone of the underlay bridge)
#   3. kcli create plan -f plan/plan.yml  (network + 2 VMs + node prep)
#   4. waits for both nodes' /root/.pctr-ready marker
#   5. programs the OVN topology and creates the pod namespaces
#   6. verifies the pod-to-pod (geneve) datapath with a UDP probe
set -euo pipefail
KDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$KDIR")"
V=4.20.52
PLAN=pctr107793
NODE1=192.168.126.11
NODE2=192.168.126.12

[ -f "$KDIR/artifacts/ovnkube-$V.tar" ] || "$KDIR/ovnkube-image-prep.sh"
mkdir -p "$KDIR/plan/files"
cp "$REPO/traffic_gen.py" "$KDIR/plan/files/traffic_gen.py"

# temporary HTTP server for the VMs (image tar + payload)
cd "$KDIR/artifacts"
python3 -m http.server 8000 >/tmp/pctr-http.log 2>&1 &
HTTP_PID=$!

# firewalld: the underlay bridge sits in a dedicated zone (usually 'libvirt');
# open the artifact-server port there for the VMs, and close it on exit.
FW_ZONE=""
if command -v firewall-cmd >/dev/null 2>&1 && sudo -n firewall-cmd --state >/dev/null 2>&1; then
  BR=$(sudo virsh net-info pctr-underlay 2>/dev/null | awk -F': *' '/Bridge:/{print $2}')
  FW_ZONE=$(sudo firewall-cmd --get-zone-of-interface "$BR" 2>/dev/null || true)
  FW_ZONE=${FW_ZONE:-public}
  sudo firewall-cmd --zone="$FW_ZONE" --add-port=8000/tcp >/dev/null
fi
cleanup(){
  kill "$HTTP_PID" 2>/dev/null || true
  [ -n "$FW_ZONE" ] && sudo firewall-cmd --zone="$FW_ZONE" --remove-port=8000/tcp >/dev/null 2>&1 || true
  return 0
}
trap cleanup EXIT

echo "== creating kcli plan $PLAN =="
kcli delete plan "$PLAN" -y >/dev/null 2>&1 || true
cd "$KDIR/plan" && kcli create plan -f "$KDIR/plan/plan.yml" "$PLAN"

vssh(){ ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 root@"$1" "${@:2}"; }

for ip in $NODE1 $NODE2; do
  echo "== waiting for node $ip =="
  ok=0
  for i in $(seq 1 144); do   # ~12 min: cloud-init + image download + podman load
    if vssh "$ip" 'test -f /root/.pctr-ready' 2>/dev/null; then ok=1; break; fi
    sleep 5
  done
  [ "$ok" = 1 ] || { echo "FATAL: node $ip did not become ready (check /var/log/pctr-setup.log in the VM)"; exit 1; }
done

echo "== programming OVN topology =="
vssh "$NODE1" "bash /root/pctr/ovn-topology.sh $NODE1 $V"
vssh "$NODE1" "bash /root/pctr/pod-setup.sh $V pod-a 10.128.1.5/24 02:ac:10:01:00:05 10.128.1.1 1400"
vssh "$NODE2" "bash /root/pctr/pod-setup.sh $V pod-b 10.128.2.5/24 02:ac:10:02:00:05 10.128.2.1 1400"
sleep 5   # let ovn-controller bind the ports

echo "== verifying pod-to-pod datapath (UDP through geneve) =="
vssh "$NODE2" 'timeout 30 ip netns exec pod python3 -c "import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.bind((\"\",5000));s.settimeout(25);d,a=s.recvfrom(2048);s.sendto(b\"pong\",a);print(\"SERVER-GOT\",len(d),\"bytes from\",a)"' &
sleep 2
vssh "$NODE1" 'ip netns exec pod python3 -c "import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.settimeout(25);s.sendto(b\"ping\",(\"10.128.2.5\",5000));d,a=s.recvfrom(2048);print(\"CLIENT-GOT\",len(d),\"bytes from\",a)"'
wait
echo "== environment ready =="
