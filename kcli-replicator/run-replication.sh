#!/usr/bin/env bash
# PCTR-107793 — run the replication profiles on the 2-VM environment and
# collect evidence (same methodology as the OpenShift run documented in
# docs/replication-report.md: paired 60 s node snapshots + ovs-dpctl +
# per-netns UDP SNMP deltas + process CPU accounting).
#
# Usage: run-replication.sh <single|baseline|fanin> [window_seconds]
#   single    TTL=255 (FAULT):     1 sender thread, unpaced, pinned — the
#             concentrated per-CPU softirq saturation signature
#   baseline  TTL=64 (BASELINE):   identical load, common megaflow — the
#             TTL comparison the single-node run could not exercise
#   fanin     6 sender threads @150k pps target (aggregate headroom)
#
# Evidence lands in kcli-replicator/evidence-vm-<profile>/.
set -euo pipefail
PROFILE=$1; DUR=${2:-60}
case $PROFILE in
  single)   TTL=255; THREADS=1; RATE=0 ;;
  baseline) TTL=64;  THREADS=1; RATE=0 ;;
  fanin)    TTL=255; THREADS=6; RATE=150000 ;;
  *) echo "profile must be single|baseline|fanin" >&2; exit 1 ;;
esac
KDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OUT="$KDIR/evidence-vm-$PROFILE"; rm -rf "$OUT"; mkdir -p "$OUT"
NODE1=192.168.126.11
NODE2=192.168.126.12
vssh(){ ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=8 root@"$1" "${@:2}"; }
snap(){ vssh "$1" "$2" > "$3"; }

echo "== $PROFILE: TTL=$TTL threads=$THREADS rate=${RATE:-unlimited} window=${DUR}s =="

# 1. server on node2 (the TTL knob applies to its replies)
vssh "$NODE2" "ip netns exec pod env MODE=server TTL=$TTL PKT_SIZE=1200 LISTEN_PORT=5000 PIN=1 DURATION=0 nohup python3 /root/pctr/traffic_gen.py > /root/pctr/server-$PROFILE.log 2>&1 &"
sleep 2

# 2. sender on node1 (pinned; softirq for its egress lands on the same CPU)
vssh "$NODE1" "ip netns exec pod env MODE=sender TARGET=10.128.2.5 RATE_PPS=$RATE SEND_THREADS=$THREADS SRC_PORT_COUNT=21 PIN=1 DURATION=0 nohup python3 /root/pctr/traffic_gen.py > /root/pctr/sender-$PROFILE.log 2>&1 & echo \$! > /root/pctr/sender.pid"
sleep 10   # warm-up: megaflows installed, conntrack entries created

# 3. paired snapshots on both nodes
for n in 1 2; do
  ip=$(eval echo "\$NODE$n")
  snap "$ip" 'cat /proc/softirqs; echo; grep -E "^cpu" /proc/stat' "$OUT/node$n.softirqs-before.stat"
  snap "$ip" 'ip netns exec pod cat /proc/net/snmp | grep -A1 "^Udp:"' "$OUT/node$n.snmp-before"
  snap "$ip" 'podman exec pctr-ovs ovs-dpctl show' "$OUT/node$n.dpctl-before"
done
sleep "$DUR"
for n in 1 2; do
  ip=$(eval echo "\$NODE$n")
  snap "$ip" 'cat /proc/softirqs; echo; grep -E "^cpu" /proc/stat' "$OUT/node$n.softirqs-after.stat"
  snap "$ip" 'ip netns exec pod cat /proc/net/snmp | grep -A1 "^Udp:"' "$OUT/node$n.snmp-after"
  snap "$ip" 'podman exec pctr-ovs ovs-dpctl show' "$OUT/node$n.dpctl-after"
  snap "$ip" 'podman exec pctr-ovs ovs-dpctl dump-flows' "$OUT/node$n.dump-flows"
  snap "$ip" 'top -bn1 | head -20' "$OUT/node$n.top"
done

# 4. sender CPU accounting (reported CPU vs the actual state of its CPU)
SENDER_PID=$(vssh "$NODE1" 'cat /root/pctr/sender.pid')
snap "$NODE1" "ps -o pid,comm,pcpu,psr -p $SENDER_PID || true; grep -E '^cpu' /proc/stat | head -6" "$OUT/node1.sender-cpu"

# 5. stop the load and pull the logs
vssh "$NODE1" 'pkill -f traffic_gen.py || true'
vssh "$NODE2" 'pkill -f traffic_gen.py || true'
sleep 2
vssh "$NODE1" "tail -3 /root/pctr/sender-$PROFILE.log" > "$OUT/sender.log" || true
vssh "$NODE2" "tail -3 /root/pctr/server-$PROFILE.log" > "$OUT/server.log" || true

# 6. summarize the deltas
python3 "$KDIR/summarize.py" "$OUT" | tee "$OUT/summary.txt"
echo "evidence in $OUT"
