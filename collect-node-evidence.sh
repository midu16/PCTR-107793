#!/usr/bin/env bash
# Collect full PCTR-107793 evidence from the ngc686 (multi-node) cluster.
#
#   ./collect-node-evidence.sh OUTDIR [WINDOW_SECONDS]
#
# Per node that runs a pctr server/sender pod, one paired-snapshot capture
# (default 60 s window) via `oc debug`:
#   * ovs-dpctl show + dump-flows   (masked_flow_lookup rates, megaflows, geneve)
#   * /proc/softirqs + /proc/stat   (per-CPU NET_RX rates + %softirq deltas)
#   * nf_conntrack_count            (conntrack entries created by the fan-in)
#   * ps PSR of the python pods     (which CPU each pinned pod runs on)
#   * RPS settings + geneve iface stats
#   * the node-tracer CSV tail      (per-CPU %softirq time series)
# Plus pod-side: Udp: snmp deltas (server + one sender), kubectl top pod,
# pod placement, and the server log tail.
#
# Mirrors the evidence format of the dev branch (evidence-*/node-snapshots*.txt).
set -uo pipefail

NS="pctr-107793"
OC="${OC:-oc}"
KC="${KC:-kubectl}"
OUT="${1:?usage: $0 OUTDIR [WINDOW_SECONDS]}"
WIN="${2:-60}"
mkdir -p "$OUT"

date -u +"%Y-%m-%dT%H:%M:%SZ" > "$OUT/fault-start-utc.txt"

echo "== pod placement =="
"$OC" -n "$NS" get pods -o wide | tee "$OUT/pods.txt"

SERVER_NODE=$("$OC" -n "$NS" get pods -l app=pctr-server -o jsonpath='{.items[0].spec.nodeName}')
SERVER_POD=$("$OC" -n "$NS" get pods -l app=pctr-server -o jsonpath='{.items[0].metadata.name}')
mapfile -t SENDER_PODS < <("$OC" -n "$NS" get pods -l app=pctr-sender -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')
SENDER_POD="${SENDER_PODS[0]}"
echo "server $SERVER_POD on $SERVER_NODE / senders: ${SENDER_PODS[*]}"

# every node that runs a pctr server/sender pod
mapfile -t NODES < <("$OC" -n "$NS" get pods -l 'app in (pctr-server,pctr-sender)' \
  -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u)
printf '%s\n' "${NODES[@]}" > "$OUT/nodes.txt"

short() { echo "$1" | cut -d. -f1; }

# --- per-node paired-snapshot capture (runs concurrently, node sleeps internally)
node_capture() {  # node_capture NODE OUTFILE
  local node="$1" out="$2"
  "$OC" debug "node/$node" -q -- chroot /host /usr/bin/bash -c "
    set -u
    echo '=== NODE_TS_START ==='
    date -u +%FT%TZ
    echo '=== OVS_DP_SHOW_1 ==='
    ovs-dpctl show
    echo '=== SOFTIRQ_SNAP1 ==='
    cat /proc/softirqs
    echo '=== STAT_SNAP1 ==='
    cat /proc/stat
    echo '=== NF_CT_1 ==='
    cat /proc/sys/net/netfilter/nf_conntrack_count
    echo '=== PY_PROCS_1 ==='
    ps -eo pid,psr,pcpu,comm | grep -E 'PID|python'
    echo '=== RPS_CPUS ==='
    for f in /sys/class/net/*/queues/rx-*/rps_cpus; do echo \"\$f \$(cat \$f)\"; done
    echo '=== GENEVE_IF ==='
    ip -d link show genev_sys_6081 2>/dev/null; ip -s link show genev_sys_6081 2>/dev/null
    sleep $WIN
    echo '=== NODE_TS_END ==='
    date -u +%FT%TZ
    echo '=== OVS_DP_SHOW_2 ==='
    ovs-dpctl show
    echo '=== SOFTIRQ_SNAP2 ==='
    cat /proc/softirqs
    echo '=== STAT_SNAP2 ==='
    cat /proc/stat
    echo '=== NF_CT_2 ==='
    cat /proc/sys/net/netfilter/nf_conntrack_count
    echo '=== PY_PROCS_2 ==='
    ps -eo pid,psr,pcpu,comm | grep -E 'PID|python'
    echo '=== TRACER_CSV_TAIL ==='
    tail -4000 /var/lib/pctr-107793-tracer/tracer.csv 2>/dev/null
    echo '=== UDP_FLOWS ==='
    ovs-dpctl dump-flows
  " > "$out" 2>&1 || echo "(node capture failed on $node)"
}

for node in "${NODES[@]}"; do
  echo "starting node capture on $node (window ${WIN}s)"
  node_capture "$node" "$OUT/$(short "$node").node-snapshots.txt" &
done

# --- pod-side capture in parallel with the node window
snmp_udp() {  # snmp_udp POD LABEL
  local v
  v=$("$OC" -n "$NS" exec "$2" -- awk '/^Udp:/{u=$0} END{print u}' /proc/net/snmp 2>/dev/null)
  echo "$(date -u +%FT%TZ) $1 $v"
}

snmp_udp "server-t0" "$SERVER_POD" > "$OUT/pod-udp-deltas.txt"
for sp in "${SENDER_PODS[@]}"; do snmp_udp "sender-$sp-t0" "$sp" >> "$OUT/pod-udp-deltas.txt"; done
"$OC" -n "$NS" exec "$SERVER_POD" -- awk '/^Udp:/{u=$0} END{print u}' /proc/net/snmp \
  > "$OUT/server-udp-snmp.txt" 2>&1 || true

sleep "$WIN"

snmp_udp "server-t1" "$SERVER_POD" >> "$OUT/pod-udp-deltas.txt"
for sp in "${SENDER_PODS[@]}"; do snmp_udp "sender-$sp-t1" "$sp" >> "$OUT/pod-udp-deltas.txt"; done
echo "--- t1 ---" >> "$OUT/server-udp-snmp.txt"
"$OC" -n "$NS" exec "$SERVER_POD" -- awk '/^Udp:/{u=$0} END{print u}' /proc/net/snmp \
  >> "$OUT/server-udp-snmp.txt" 2>&1 || true

"$KC" top pod -n "$NS" > "$OUT/pod-top.txt" 2>&1 || true
"$OC" -n "$NS" logs "$SERVER_POD" --tail=5 > "$OUT/server.log" 2>&1 || true
"$OC" -n "$NS" logs "$SENDER_POD" --tail=5 > "$OUT/sender.log" 2>&1 || true

wait

# --- full tracer CSVs (one per captured node, via the tracer DaemonSet pods)
for node in "${NODES[@]}"; do
  tp=$("$OC" -n "$NS" get pods -l app=pctr-node-tracer -o jsonpath="{range .items[*]}{.metadata.name}{'\t'}{.spec.nodeName}{'\n'}{end}" \
       | awk -v n="$node" '$2==n{print $1}')
  [ -n "$tp" ] && "$OC" -n "$NS" cp "$tp:/data/tracer.csv" "$OUT/$(short "$node").tracer.csv" >/dev/null 2>&1 \
    || echo "(no tracer.csv from $node)"
done

echo; echo "== evidence written to $OUT =="
ls -la "$OUT"
