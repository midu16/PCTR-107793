#!/usr/bin/env bash
# Collect PCTR-107793 evidence while the replicator runs.
#
#   ./collect.sh [OUTDIR]
#
# Gathers, per node that runs a pctr pod:
#   * the node-tracer CSV (per-CPU %softirq + NET_RX/NET_TX rates)  [if deployed]
#   * a 5s `perf top` snapshot (masked_flow_lookup / nft_do_chain / __nf_conntrack_find_get)
#   * /proc/softirqs and a per-CPU top line
# Plus the server/sender pod logs (throughput).
set -uo pipefail

NS="pctr-107793"
OC="${OC:-oc}"
OUT="${1:-./evidence-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$OUT"

echo "== nodes running pctr pods =="
mapfile -t NODES < <("$OC" get pods -n "$NS" -l 'app in (pctr-server,pctr-sender)' \
                      -o jsonpath='{range .items[*]}{.spec.nodeName}{"\n"}{end}' | sort -u)
echo "${NODES[@]}" | tee "$OUT/nodes.txt"

for node in "${NODES[@]}"; do
  echo; echo "== node: $node =="
  # perf top (needs a privileged debug shell; best-effort)
  "$OC" debug "node/$node" -q --image=registry.access.redhat.com/ubi9/ubi-init:latest \
    -- chroot /host /usr/bin/bash -lc '
      command -v perf >/dev/null 2>&1 && perf top -n 25 --no-children -d 5 > /tmp/perf-top.txt 2>/dev/null || echo "perf not available" > /tmp/perf-top.txt
      cp /proc/softirqs /tmp/softirqs.txt 2>/dev/null || true
      top -bn1 | grep -E "^%Cpu" > /tmp/top-cpu.txt 2>/dev/null || true
    ' >/dev/null 2>&1 || echo "  (oc debug perf failed on $node)"
  # pull the artifacts back via a copy
  "$OC" cp "node/$node":/tmp/perf-top.txt "$OUT/$node.perf-top.txt" 2>/dev/null || true
  "$OC" cp "node/$node":/tmp/softirqs.txt "$OUT/$node.softirqs.txt" 2>/dev/null || true
  "$OC" cp "node/$node":/tmp/top-cpu.txt "$OUT/$node.top-cpu.txt" 2>/dev/null || true
  # node-tracer CSV (written to hostPath by the DaemonSet)
  "$OC" cp "node/$node":/var/lib/pctr-107793-tracer/tracer.csv "$OUT/$node.tracer.csv" 2>/dev/null \
    || echo "  (no tracer.csv on $node — did you run '$0' tracer?) "
done

echo; echo "== pod logs (throughput) =="
"$OC" logs -n "$NS" deploy/pctr-server --tail=5  > "$OUT/server.log"   2>&1 || true
"$OC" logs -n "$NS" -l app=pctr-sender --limit=1 --tail=5 > "$OUT/sender.log" 2>&1 || true
cat "$OUT/server.log"; cat "$OUT/sender.log"

echo; echo "== per-CPU softirq summary (from tracer.csv) =="
for node in "${NODES[@]}"; do
  f="$OUT/$node.tracer.csv"
  [ -f "$f" ] || continue
  echo "-- $node --"
  # average %softirq per CPU over the capture, top 5 hottest CPUs
  awk -F, 'NR>1{sum[$2]+=$3; n[$2]++} END{for(c in sum) printf "%s avg_pct_softirq=%.1f\n", c, sum[c]/n[c]}' "$f" \
    | sort -t= -k2 -rn | head -5
done

echo; echo "Evidence written to: $OUT"
