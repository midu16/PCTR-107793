#!/usr/bin/env bash
# =============================================================================
# PCTR-107793 replicator — incident 2026-12-30-ovnk-softirq-throughput (phase 3)
#
# ONE-COMMAND reproduction of the OVN-Kubernetes single-CPU softirq-saturation
# failure: a pinned, unpaced single-thread cross-node pod-to-pod UDP stream
# makes the OVN-K fast path (ct(zone,nat)+recirc per packet + geneve encap)
# burn the sendto() CPU in softirq while `kubectl top` reports the pod at a
# fraction of its limit, and the CPU-starved single-threaded receiver drops
# >=30% of packets at its socket rcvbuf.
#
# Usage:
#   ./run.sh                    RED reproduction: deploy the minimized load,
#                               capture a fixed 45s window, assert the failure
#                               signature.
#                               exit 1 = signature present (RED)
#                               exit 0 = signature absent  (GREEN)
#                               exit 2 = harness error
#   ./run.sh --counterfactual   Mechanism proof: scale the senders to 0
#                               (pre-approved workload op) and re-measure the
#                               previously-hot CPU. Collapse -> exit 0.
#
# Workload mutations here (ns pctr-107793: ./repro.sh single|fanin, scaling and
# rescheduling deploy/pctr-sender) are EXPLICITLY PRE-APPROVED by the user
# (2026-12-30). Everything else — openshift-ovn-kubernetes, node /sys, OVS
# config — is strictly read-only (environments/private/ngc686.md).
#
# Prerequisites: kubeconfig at $KUBECONFIG (default
# /tmp/opencode/kubeconfig-ngc686), oc + kubectl + python3 on PATH, and the
# repo-root workload driver ($REPO_ROOT/repro.sh, default: this repo).
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="${REPO_ROOT:-$(cd "$HERE/../../.." && pwd)}"
NS="pctr-107793"
KC="${KUBECONFIG:-/tmp/opencode/kubeconfig-ngc686}"
export KUBECONFIG="$KC"

# ------------------------- pinned profile & thresholds ----------------------
# Measured baselines: evidence-single/ + 00-incident.md §Scans / §Root cause
# (single-flow: 58.9 %si + 34.8 %sys, 0 %idle @ 152,185 pps, reported 380m =
# 19 % of the 2-core limit, 36.4 % rcvbuf drop ratio, 4.67 lookups/pkt on the
# sender node). Threshold margins are documented in README.md §Red criteria.
CAPTURE_WINDOW=45          # paired-snapshot window (s)
SETTLE_SECONDS=12          # steady-state settle after sender starts sending
SOFTIRQ_PCT_MIN=40.0       # A1a: pinned-CPU %softirq >= this        (measured 58.9)
BUSY_PCT_MIN=95.0          # A1b: ... OR busy >= this ...           (measured 100.0)
IDLE_PCT_MAX=0.5           #      ... AND idle <= this              (measured 0.0)
SENDER_CPU_LIMIT_MILLI=2000
REPORTED_CPU_MAX_PCT=25    # A2: reported <= 25 % of limit -> milli  (measured 19 %)
DROP_RATIO_MIN=30.0        # A3: rcvbuf drop ratio >= this %         (measured 36.4)
LOOKUPS_PER_PKT_MIN=3.0    # A4: sender-node lookups per packet      (measured 4.67)
PPS_FLOOR=20000            # sanity: sender must reach this pps or the run is void
# counterfactual (load-off floors from 00-incident.md counterfactual table:
# 0.31 softirq-cores cluster-wide, 22k lookups/s, server counters frozen)
CF_SI_MAX=5.0              # previously-hot CPU must collapse below this
CF_OFFERED_MAX=1000        # server offered packets over the whole window
CF_DROPS_MAX=0             # server RcvbufErrors delta must be exactly 0
CF_LOOKUPS_S_MAX=100000    # sender-node lookups/s back to control-plane floor
RESCHEDULE_TRIES=5         # cross-node placement loop bound
DEBUG_BOOT_TIMEOUT=240     # oc debug session boot bound (s)
DEBUG_TOTAL_TIMEOUT=420    # whole node-capture session bound (s)

MODE=red
case "${1:-}" in
  "") MODE=red ;;
  --counterfactual) MODE=cf ;;
  -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
  *) echo "usage: $0 [--counterfactual]" >&2; exit 2 ;;
esac

# ------------------------------- helpers ------------------------------------
kube() { timeout 90 env KUBECONFIG="$KC" oc --kubeconfig "$KC" "$@"; }
ktop() { timeout 60 env KUBECONFIG="$KC" kubectl --kubeconfig "$KC" top pod -n "$NS"; }

step() { echo; echo "=== [$(date -u +%H:%M:%S)] $* ==="; }
die()  { echo "!! HARNESS ERROR: $*" >&2; exit 2; }

snmp_udp_line() {  # POD -> last "Udp:" data line of /proc/net/snmp
  kube -n "$NS" exec "$1" -- awk '/^Udp:/{u=$0} END{print u}' /proc/net/snmp 2>/dev/null
}
snmp_tag() {  # TAG POD -> "<iso-ts> <tag> <Udp line>" (nonzero if read fails)
  local line; line=$(snmp_udp_line "$2")
  case "$line" in Udp:*) echo "$(date -u +%FT%TZ) $1 $line"; return 0 ;;
                   *) return 1 ;; esac
}
wait_exactly_one_sender() {  # wait until 0 (arg=0) or exactly 1 stable Running pod
  local expect="${1:-1}" i out n dt
  for i in $(seq 1 60); do
    out=$(kube -n "$NS" get pods -l app=pctr-sender --no-headers 2>/dev/null)
    n=$(printf '%s' "$out" | grep -c .)
    if [ "$n" = "$expect" ]; then
      [ "$expect" = "0" ] && return 0
      printf '%s' "$out" | grep -q "Running" || { sleep 3; continue; }
      dt=$(kube -n "$NS" get pods -l app=pctr-sender \
             -o jsonpath='{.items[0].metadata.deletionTimestamp}' 2>/dev/null)
      [ -z "$dt" ] && return 0   # not terminating: a stable pod
    fi
    sleep 3
  done
  return 1
}
NODE_PID=""
launch_node_capture() {  # NODE OUTFILE PODNAME("" = counterfactual)
  local inner
  inner=$(sed -e "s/@WIN@/$CAPTURE_WINDOW/" -e "s/@POD@/$3/" "$HERE/inner-node.sh")
  : > "$2"
  ( timeout "$DEBUG_TOTAL_TIMEOUT" env KUBECONFIG="$KC" oc --kubeconfig "$KC" \
      debug "node/$1" -q -- chroot /host /usr/bin/bash -c "$inner" >> "$2" 2>&1 ) &
  NODE_PID=$!
}
wait_marker() {  # OUTFILE MARKER
  local i
  for i in $(seq 1 $((DEBUG_BOOT_TIMEOUT / 4))); do
    grep -q "$2" "$1" 2>/dev/null && return 0
    kill -0 "$NODE_PID" 2>/dev/null || break
    sleep 4
  done
  grep -q "$2" "$1" 2>/dev/null
}
wait_capture_done() {  # OUTFILE
  local i
  for i in $(seq 1 90); do
    grep -q "=== NODE_TS_DONE ===" "$1" 2>/dev/null && return 0
    kill -0 "$NODE_PID" 2>/dev/null || break
    sleep 5
  done
  grep -q "=== NODE_TS_DONE ===" "$1" 2>/dev/null
}
ge() { awk -v th="$1" -v v="$2" 'BEGIN{exit !(v>=th)}'; }
lt() { awk -v th="$1" -v v="$2" 'BEGIN{exit !(v<th)}'; }

# ============================================================================
# RED MODE
# ============================================================================
if [ "$MODE" = red ]; then
  RUN_UTC=$(date -u +%FT%TZ)
  OUT="$HERE/out-red"; rm -rf "$OUT"; mkdir -p "$OUT"
  echo "PCTR-107793 replicator (incident 2026-12-30-ovnk-softirq-throughput)"
  echo "mode: RED reproduction   run: $RUN_UTC"
  echo "thresholds: %si>=${SOFTIRQ_PCT_MIN} OR (busy>=${BUSY_PCT_MIN}% and idle<=${IDLE_PCT_MAX}%);" \
       "reported<=${REPORTED_CPU_MAX_PCT}% of ${SENDER_CPU_LIMIT_MILLI}m; drop>=${DROP_RATIO_MIN}%; lookups/pkt>=${LOOKUPS_PER_PKT_MIN}"
  [ -f "$KC" ] || die "kubeconfig not found: $KC (see environments/private/ngc686.md)"
  [ -x "$REPO_ROOT/repro.sh" ] || die "repo-root workload driver not found: $REPO_ROOT/repro.sh"

  # -- 1. minimized load: 1 sender x 1 thread, unpaced, pinned, TTL=255 -----
  step "switching workload to the minimized 'single' profile (pre-approved)"
  ( cd "$REPO_ROOT" && timeout 600 ./repro.sh single ) || die "./repro.sh single failed"
  step "waiting for exactly one stable Running sender pod"
  wait_exactly_one_sender 1 || die "sender never settled at exactly 1 Running pod"

  # -- 2. deterministic cross-node placement --------------------------------
  server_pod=$(kube -n "$NS" get pods -l app=pctr-server -o jsonpath='{.items[0].metadata.name}')
  server_node=$(kube -n "$NS" get pods -l app=pctr-server -o jsonpath='{.items[0].spec.nodeName}')
  [ -n "$server_pod" ] && [ -n "$server_node" ] || die "server pod/node not resolvable"
  sender_node=""
  for try in $(seq 1 "$RESCHEDULE_TRIES"); do
    sender_pod=$(kube -n "$NS" get pods -l app=pctr-sender -o jsonpath='{.items[0].metadata.name}')
    sender_node=$(kube -n "$NS" get pods -l app=pctr-sender -o jsonpath='{.items[0].spec.nodeName}')
    [ -n "$sender_node" ] || die "sender pod/node not resolvable"
    [ "$sender_node" != "$server_node" ] && break
    step "sender co-located with server on $sender_node; rescheduling (try $try/$RESCHEDULE_TRIES)"
    kube -n "$NS" delete pod "$sender_pod" >/dev/null || die "sender pod delete failed"
    wait_exactly_one_sender 1 || die "replacement sender never became Running"
  done
  [ "$sender_node" != "$server_node" ] || \
    die "could not place the sender cross-node within $RESCHEDULE_TRIES tries"
  step "placement: server $server_pod @ $server_node | sender $sender_pod @ $sender_node (cross-node -> geneve encap)"

  # -- 3. steady state -------------------------------------------------------
  step "waiting for sender steady state"
  pinned=$(kube -n "$NS" logs "$sender_pod" --tail=20 2>/dev/null | grep -m1 "pinned to CPU" | awk '{print $4}')
  case "$pinned" in ''|*[!0-9]*) die "no 'pinned to CPU N' line in sender log (PIN=1 not active?)" ;; esac
  o0=$(snmp_udp_line "$sender_pod" | awk '{print $5}')
  sleep 3
  o1=$(snmp_udp_line "$sender_pod" | awk '{print $5}')
  [ -n "$o0" ] && [ -n "$o1" ] && [ "$o1" -gt "$o0" ] || die "sender is not sending (OutDatagrams frozen)"
  echo "sender pinned to CPU $pinned; OutDatagrams advancing ($o0 -> $o1)"
  sleep "$SETTLE_SECONDS"

  kube -n "$NS" get pods -o wide > "$OUT/placement.txt"
  cat > "$OUT/placement.env" <<EOF
server_pod=$server_pod
server_node=$server_node
sender_pod=$sender_pod
sender_node=$sender_node
sender_pinned_cpu=$pinned
EOF

  # -- 4. capture window: node-side (bg) + pod-side (aligned) ----------------
  step "launching node capture on $sender_node (${CAPTURE_WINDOW}s window; oc debug boots in ~30-60s)"
  launch_node_capture "$sender_node" "$OUT/node-window.txt" "$sender_pod"
  NODE_OUT="$OUT/node-window.txt"
  wait_marker "$NODE_OUT" "=== NODE_TS_START ===" \
    || die "node capture never reached its window (oc debug boot timeout)"

  step "capturing pod-side window aligned to the node window"
  : > "$OUT/pod-snmp.txt"; : > "$OUT/pod-top.txt"
  snmp_tag server-t0 "$server_pod" >> "$OUT/pod-snmp.txt" || die "server snmp t0 read failed"
  snmp_tag sender-t0 "$sender_pod" >> "$OUT/pod-snmp.txt" || die "sender snmp t0 read failed"
  ktop >> "$OUT/pod-top.txt" 2>/dev/null
  echo "---" >> "$OUT/pod-top.txt"
  sleep $((CAPTURE_WINDOW - 8))
  snmp_tag server-t1 "$server_pod" >> "$OUT/pod-snmp.txt" || die "server snmp t1 read failed"
  snmp_tag sender-t1 "$sender_pod" >> "$OUT/pod-snmp.txt" || die "sender snmp t1 read failed"
  ktop >> "$OUT/pod-top.txt" 2>/dev/null

  step "waiting for node capture to complete"
  wait_capture_done "$NODE_OUT" || die "node capture incomplete (no NODE_TS_DONE)"
  wait "$NODE_PID" 2>/dev/null
  grep -q "=== NODE_TS_END ===" "$NODE_OUT" || die "node capture missing second snapshot"

  # -- 5. parse + assert -----------------------------------------------------
  step "parsing captured window"
  metrics=$(python3 "$HERE/parse-window.py" --dir "$OUT" --cpu "$pinned" --require-sender) \
    || die "metrics parsing failed"
  eval "$metrics"
  sed -n '/=== GRO_CHECK_START ===/,/=== GRO_CHECK_END ===/p' "$NODE_OUT" \
    > "$OUT/gro-check.txt" 2>/dev/null || true

  reported_max_milli=$(( SENDER_CPU_LIMIT_MILLI * REPORTED_CPU_MAX_PCT / 100 ))
  a1=$(awk -v si="$CPU_SI_PCT" -v b="$BUSY_PCT_MIN" -v busy="$CPU_BUSY_PCT" \
             -v im="$IDLE_PCT_MAX" -v idle="$CPU_IDLE_PCT" -v s="$SOFTIRQ_PCT_MIN" \
       'BEGIN{print (si>=s || (busy>=b && idle<=im)) ? "PASS" : "FAIL"}')
  a2=$([ "${REPORTED_CPU_MILLI:-0}" -le "$reported_max_milli" ] && echo PASS || echo FAIL)
  a3=$(ge "$DROP_RATIO_MIN" "$DROP_RATIO_PCT" && echo PASS || echo FAIL)
  a4=$(ge "$LOOKUPS_PER_PKT_MIN" "$LOOKUPS_PER_PKT" && echo PASS || echo FAIL)
  [ "$(printf '%.0f' "$SENDER_PPS")" -ge "$PPS_FLOOR" ] \
    || die "sender pps $SENDER_PPS below sanity floor $PPS_FLOOR (run void)"

  cat > "$OUT/state.env" <<EOF
RUN_UTC=$RUN_UTC
SERVER_POD=$server_pod
SERVER_NODE=$server_node
SENDER_POD=$sender_pod
SENDER_NODE=$sender_node
PINNED_CPU=$pinned
SENDER_PPS=$SENDER_PPS
SOFTIRQ_PCT=$CPU_SI_PCT
SYS_PCT=$CPU_SYS_PCT
USR_PCT=$CPU_USR_PCT
IDLE_PCT=$CPU_IDLE_PCT
BUSY_PCT=$CPU_BUSY_PCT
REPORTED_CPU_MILLI=$REPORTED_CPU_MILLI
SRV_DELIVERED_S=$SRV_DELIVERED_S
SRV_DROPPED_S=$SRV_DROPPED_S
DROP_RATIO_PCT=$DROP_RATIO_PCT
LOOKUPS_S=$LOOKUPS_S
LOOKUPS_PER_PKT=$LOOKUPS_PER_PKT
EOF

  step "mechanism metrics (phase-4 fix targets)"
  cat <<EOF
  sender pps ceiling             : $(printf '%.0f' "$SENDER_PPS") pps (single unpaced thread)
  sender pinned CPU cpu$pinned   : %si=$CPU_SI_PCT  %sys=$CPU_SYS_PCT  %usr=$CPU_USR_PCT  %idle=$CPU_IDLE_PCT  (busy=$CPU_BUSY_PCT%)
  sender reported CPU            : ${REPORTED_CPU_MILLI}m = $(awk -v v="$REPORTED_CPU_MILLI" -v l="$SENDER_CPU_LIMIT_MILLI" 'BEGIN{printf "%.1f", 100*v/l}')% of ${SENDER_CPU_LIMIT_MILLI}m limit
  receiver delivered / dropped   : $(printf '%.0f' "$SRV_DELIVERED_S")/s vs $(printf '%.0f' "$SRV_DROPPED_S")/s at rcvbuf -> drop ratio ${DROP_RATIO_PCT}% of offered
  sender-node OVS lookups        : $(printf '%.0f' "$LOOKUPS_S")/s = ${LOOKUPS_PER_PKT} lookups/packet (upcalls ${UPCALLS_S}/s, masks/pkt ${MASKS_HIT_PER_PKT:-n/a})
EOF

  step "failure-signature assertions"
  echo "  A1 sender pinned-CPU saturation    : %si=$CPU_SI_PCT >= $SOFTIRQ_PCT_MIN OR busy=$CPU_BUSY_PCT >= $BUSY_PCT_MIN with idle=$CPU_IDLE_PCT <= $IDLE_PCT_MAX ... $a1"
  echo "  A2 invisible to container metrics  : reported ${REPORTED_CPU_MILLI}m <= $reported_max_milli (25% of limit) ... $a2"
  echo "  A3 receiver starved -> rcvbuf drops: ${DROP_RATIO_PCT}% >= $DROP_RATIO_MIN ... $a3"
  echo "  A4 per-packet datapath work        : ${LOOKUPS_PER_PKT} lookups/pkt >= $LOOKUPS_PER_PKT_MIN ... $a4"

  if [ "$a1" = PASS ] && [ "$a2" = PASS ] && [ "$a3" = PASS ] && [ "$a4" = PASS ]; then
    echo
    echo "RESULT: RED — failure signature reproduced (all assertions hold). Exit 1."
    exit 1
  fi
  echo
  echo "RESULT: GREEN — failure signature NOT reproduced. Exit 0."
  exit 0
fi

# ============================================================================
# COUNTERFACTUAL MODE — remove the trigger, the failure must disappear
# ============================================================================
OUT="$HERE/out-counterfactual"; rm -rf "$OUT"; mkdir -p "$OUT"
STATE="$HERE/out-red/state.env"
[ -f "$STATE" ] || die "no $STATE — run './run.sh' (red) first"
# shellcheck disable=SC1090
. "$STATE"
# Red-run references under RED_* names: parse-window.py output below reuses
# some of the same keys (LOOKUPS_S, SRV_DELIVERED_S, ...) for the load-off run.
RED_RUN_UTC=$RUN_UTC
RED_SI_PCT=$SOFTIRQ_PCT
RED_LOOKUPS_S=$LOOKUPS_S
RED_DELIVERED_S=$SRV_DELIVERED_S
RED_DROPPED_S=$SRV_DROPPED_S
RED_DROP_RATIO=$DROP_RATIO_PCT
RED_PPS=$SENDER_PPS
RED_LPP=$LOOKUPS_PER_PKT
RED_REPORTED_MILLI=$REPORTED_CPU_MILLI
RUN_UTC=$(date -u +%FT%TZ)

echo "PCTR-107793 replicator (incident 2026-12-30-ovnk-softirq-throughput)"
echo "mode: COUNTERFACTUAL (load OFF)   run: $RUN_UTC"
echo "previously-hot CPU: cpu$PINNED_CPU on $SENDER_NODE (red run $RED_RUN_UTC)"
echo "red-run reference: %si=$RED_SI_PCT, drop ratio=$RED_DROP_RATIO%, $(printf '%.0f' "$RED_PPS") pps, $RED_LPP lookups/pkt"

step "scaling deploy/pctr-sender to 0 (pre-approved workload op — removes the trigger)"
kube -n "$NS" scale deploy/pctr-sender --replicas=0 >/dev/null || die "scale to 0 failed"
wait_exactly_one_sender 0 || die "sender pods never terminated"
sleep 15   # drain in-flight packets and replies

step "launching node capture on $SENDER_NODE (same ${CAPTURE_WINDOW}s window shape)"
launch_node_capture "$SENDER_NODE" "$OUT/node-window.txt" ""
NODE_OUT="$OUT/node-window.txt"
wait_marker "$NODE_OUT" "=== NODE_TS_START ===" \
  || die "node capture never reached its window (oc debug boot timeout)"

step "capturing server-side window (load off)"
: > "$OUT/pod-snmp.txt"; : > "$OUT/pod-top.txt"
snmp_tag server-t0 "$SERVER_POD" >> "$OUT/pod-snmp.txt" || die "server snmp t0 read failed"
ktop >> "$OUT/pod-top.txt" 2>/dev/null
sleep $((CAPTURE_WINDOW - 8))
snmp_tag server-t1 "$SERVER_POD" >> "$OUT/pod-snmp.txt" || die "server snmp t1 read failed"
ktop >> "$OUT/pod-top.txt" 2>/dev/null

step "waiting for node capture to complete"
wait_capture_done "$NODE_OUT" || die "node capture incomplete (no NODE_TS_DONE)"
wait "$NODE_PID" 2>/dev/null
grep -q "=== NODE_TS_END ===" "$NODE_OUT" || die "node capture missing second snapshot"

step "parsing captured window"
metrics=$(python3 "$HERE/parse-window.py" --dir "$OUT" --cpu "$PINNED_CPU") \
  || die "metrics parsing failed"
eval "$metrics"

step "mechanism-necessity assertions (all must HOLD to prove the mechanism)"
c1=$(lt "$CF_SI_MAX" "$CPU_SI_PCT" && echo PASS || echo FAIL)
c2=$([ "${SRV_DROPS_TOTAL:-1}" -le "$CF_DROPS_MAX" ] && [ "${SRV_OFFERED_TOTAL:-1}" -le "$CF_OFFERED_MAX" ] && echo PASS || echo FAIL)
c3=$(lt "$CF_LOOKUPS_S_MAX" "$LOOKUPS_S" && echo PASS || echo FAIL)

cat <<EOF
  CF1 previously-hot CPU cpu$PINNED_CPU collapsed: %si=$CPU_SI_PCT < $CF_SI_MAX (was $RED_SI_PCT under load) ... $c1
  CF2 drops stopped at the receiver            : offered=$SRV_OFFERED_TOTAL pkt (<= $CF_OFFERED_MAX), RcvbufErrors delta=$SRV_DROPS_TOTAL (<= $CF_DROPS_MAX) ... $c2
  CF3 sender-node OVS lookups at floor         : $(printf '%.0f' "$LOOKUPS_S")/s < $CF_LOOKUPS_S_MAX (was $(printf '%.0f' "$RED_LOOKUPS_S")/s under load) ... $c3
  (context: hottest CPU node-wide is cpu$MAX_SI_CPU at ${MAX_SI_PCT}%si)
EOF

cat > "$OUT/state.env" <<EOF
RUN_UTC=$RUN_UTC
CF_SI_PCT=$CPU_SI_PCT
CF_LOOKUPS_S=$LOOKUPS_S
CF_OFFERED_TOTAL=$SRV_OFFERED_TOTAL
CF_DROPS_TOTAL=$SRV_DROPS_TOTAL
EOF

step "red vs load-off comparison"
cat <<EOF
  metric                       | red (load ON)                | load OFF
  -----------------------------+------------------------------+--------------------------
  sender pinned CPU %softirq   | $RED_SI_PCT %                | $CPU_SI_PCT %
  sender-node OVS lookups/s    | $(printf '%.0f' "$RED_LOOKUPS_S")                      | $(printf '%.0f' "$LOOKUPS_S")
  sender pps                   | $(printf '%.0f' "$RED_PPS")                      | (senders scaled to 0)
  receiver delivered / dropped | $(printf '%.0f' "$RED_DELIVERED_S")/s / $(printf '%.0f' "$RED_DROPPED_S")/s          | $SRV_OFFERED_TOTAL pkt / $SRV_DROPS_TOTAL pkt
  sender reported CPU          | ${RED_REPORTED_MILLI}m                  | (pod deleted)
EOF

if [ "$c1" = PASS ] && [ "$c2" = PASS ] && [ "$c3" = PASS ]; then
  echo
  echo "RESULT: mechanism PROVEN — removing the workload collapses the whole signature. Exit 0."
  exit 0
fi
echo
echo "RESULT: mechanism NOT confirmed by counterfactual — investigate. Exit 1."
exit 1
