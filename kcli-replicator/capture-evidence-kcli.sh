#!/usr/bin/env bash
# PCTR-107793 — capture evidence-kcli/ for the kcli 2-VM environment,
# following the section-delimited layout of evidence-single/ (the OCP
# single-node run). Runs both profiles: fault (TTL=255) and baseline
# (TTL=64), each with a warm-up plus a 60 s paired-snapshot window.
#
# Usage: kcli-replicator/capture-evidence-kcli.sh   (environment must be up:
#       kcli-replicator/deploy.sh completed)
set -euo pipefail
KDIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(dirname "$KDIR")"
OUT="$REPO/evidence-kcli"
NODE1=192.168.126.11
NODE2=192.168.126.12
WINDOW=${WINDOW:-60}

vssh(){ ssh -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8 root@"$1" "${@:2}" || true; }

# capture_stage <ip> <stage 1|2> <snapfile> <snmp-slot-file>
capture_stage(){
  local ip=$1 stage=$2 file=$3 snmpfile=$4
  local ts; ts=$(date -u +%Y-%m-%dT%H:%M:%SZ)
  {
    if [ "$stage" = 1 ]; then
      printf '=== NODE_TS_START ===\n%s\n' "$ts"
    else
      printf '=== NODE_TS_END ===\n%s\n' "$ts"
    fi
    printf '=== OVS_DP_SHOW_%s ===\n' "$stage"
    vssh "$ip" 'podman exec pctr-ovs ovs-dpctl show'
    printf '=== SOFTIRQ_SNAP%s ===\n' "$stage"
    vssh "$ip" 'cat /proc/softirqs'
    printf '=== STAT_SNAP%s ===\n' "$stage"
    vssh "$ip" 'grep -E "^cpu" /proc/stat'
    printf '=== NF_CT_%s ===\n' "$stage"
    vssh "$ip" 'cat /proc/sys/net/netfilter/nf_conntrack_count'
    printf '=== PY_PROCS_%s ===\n' "$stage"
    vssh "$ip" 'ps -eo pid,psr,pcpu,args | grep -E "python3 /root/pctr/traffic_gen" | grep -v grep'
    if [ "$stage" = 1 ]; then
      printf '=== RPS_CPUS ===\n'
      vssh "$ip" 'for f in /sys/class/net/*/queues/*/rps_cpus; do echo "$f $(cat "$f")"; done'
    fi
    if [ "$stage" = 2 ]; then
      printf '=== UDP_FLOWS ===\n'
      vssh "$ip" 'podman exec pctr-ovs ovs-dpctl dump-flows'
    fi
  } >> "$file"
  vssh "$ip" 'ip netns exec pod cat /proc/net/snmp | grep "^Udp:"' > "$snmpfile" 2>/dev/null || true
}

rm -rf "$OUT"; mkdir -p "$OUT"

for profile in fault baseline; do
  case $profile in
    fault)    TTL=255 ;;
    baseline) TTL=64 ;;
  esac
  echo "== profile $profile (TTL=$TTL), window ${WINDOW}s =="
  N1="$OUT/node1-snapshots-$profile.txt"; : > "$N1"
  N2="$OUT/node2-snapshots-$profile.txt"; : > "$N2"

  # start the load: server on node2 (TTL knob = its replies), sender on node1
  vssh "$NODE2" "ip netns exec pod env MODE=server TTL=$TTL PKT_SIZE=1200 LISTEN_PORT=5000 PIN=1 DURATION=0 nohup python3 /root/pctr/traffic_gen.py > /root/pctr/server-$profile.log 2>&1 &"
  sleep 2
  vssh "$NODE1" "ip netns exec pod env MODE=sender TARGET=10.128.2.5 RATE_PPS=0 SEND_THREADS=1 SRC_PORT_COUNT=21 PIN=1 DURATION=0 nohup python3 /root/pctr/traffic_gen.py > /root/pctr/sender-$profile.log 2>&1 &"
  sleep 10   # warm-up: megaflows installed, conntrack entries created

  capture_stage "$NODE1" 1 "$N1" "/tmp/snmp-node1-1-$profile"
  capture_stage "$NODE2" 1 "$N2" "/tmp/snmp-node2-1-$profile"
  sleep "$WINDOW"
  capture_stage "$NODE1" 2 "$N1" "/tmp/snmp-node1-2-$profile"
  capture_stage "$NODE2" 2 "$N2" "/tmp/snmp-node2-2-$profile"

  # pod-top (VM equivalent of `kubectl top pod`: the two apps' process view)
  {
    echo "sender (node1 pod netns):"
    vssh "$NODE1" 'ps -eo pid,psr,pcpu,rss,args | grep -E "python3 /root/pctr/traffic_gen" | grep -v grep'
    echo "server (node2 pod netns):"
    vssh "$NODE2" 'ps -eo pid,psr,pcpu,rss,args | grep -E "python3 /root/pctr/traffic_gen" | grep -v grep'
  } > "$OUT/pod-top-$profile.txt"

  # pod-udp-deltas (same format as evidence-single/pod-udp-deltas*.txt)
  {
    echo "sender t0: $(sed -n 2p "/tmp/snmp-node1-1-$profile")"
    echo "sender t1: $(sed -n 2p "/tmp/snmp-node1-2-$profile")"
    echo "server t0: $(sed -n 2p "/tmp/snmp-node2-1-$profile")"
    echo "server t1: $(sed -n 2p "/tmp/snmp-node2-2-$profile")"
  } > "$OUT/pod-udp-deltas-$profile.txt"

  # stop the load and pull the logs
  vssh "$NODE1" 'pkill -f "[t]raffic_gen" || true'
  vssh "$NODE2" 'pkill -f "[t]raffic_gen" || true'
  sleep 2
  vssh "$NODE1" "tail -2 /root/pctr/sender-$profile.log" > "$OUT/sender-$profile.log"
  vssh "$NODE2" "tail -2 /root/pctr/server-$profile.log" > "$OUT/server-$profile.log"
done

echo "== evidence-kcli captured in $OUT =="
ls -la "$OUT"
