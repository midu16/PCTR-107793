#!/usr/bin/env bash
# =============================================================================
# rps-validate.sh — live red->green->rollback validation of the RPS
# environment-amplifier fix (incident 2026-12-30-ovnk-softirq-throughput)
#
# WHAT IT DOES (only with --approved; default is --plan = print the commands):
#   1. RED   : ../02-replicator/run.sh            (pre-approved workload op)
#              -> exit 1 expected; leaves the single-profile workload Running
#                 and out-red/state.env with the live placement
#   2. SCOPE : resolve the two hot host-side veths read-only:
#                sender pod's veth  on the sender node   (egress concentration)
#                server pod's veth  on the receiver node (reply egress)
#              br-int / genev_sys_6081 / uplink are deliberately NOT touched:
#              with the OVS kernel datapath those netdevs are not in the
#              per-packet receive path (steering them is inert), and the uplink
#              is already RSS-spread (blast radius > benefit).
#   3. BASE  : read+save current rps_cpus of every rx queue of both veths
#              (rollback truth; expected all-zero per 00-incident.md)
#   4. APPLY : write rps_cpus = all-online-CPUs EXCEPT the pod's own hot CPU
#              (sender: pinned CPU from state.env; server: live /proc/1/stat)
#   5. VERIFY: read back masks + /proc/net/softnet_stat drop counter
#   6. GREEN : re-measure the SAME 45s window with the SAME assertions as
#              run.sh (A1-A4) WITHOUT touching the workload -> expect GREEN
#   7. ROLLB : write the saved baseline masks back (exact revert)
#   8. VERIFY: read back; confirm all-zero restored
#   9. RED2  : re-measure -> expect RED again (RPS was the only variable)
#  10. FOUND : restore the as-found fan-in load (./repro.sh fanin, pre-approved)
#
# APPROVAL GATE: steps 4 and 7 write /sys/class/net/<veth>/queues/rx-*/rps_cpus
# on two nodes through the ngc686 wrapper. That is a platform configuration
# change: DO NOT pass --approved until the user has explicitly approved exactly
# this command class. Everything else the script does is read-only or
# pre-approved workload operation.
#
# Usage:
#   ./rps-validate.sh            # plan mode: print every command, touch nothing
#   ./rps-validate.sh --approved # execute the full cycle (requires approval)
# =============================================================================
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPL="$HERE/../02-replicator"
REPO_ROOT="${REPO_ROOT:-$(cd "$HERE/../../.." && pwd)}"
NS="pctr-107793"
KC="${KUBECONFIG:-/tmp/opencode/kubeconfig-ngc686}"
export KUBECONFIG="$KC"
OUT="$HERE/out-rps"
STATE="$REPL/out-red/state.env"

# --- same thresholds as 02-replicator/run.sh (A1-A4) -------------------------
CAPTURE_WINDOW=45
SETTLE_SECONDS=12
SOFTIRQ_PCT_MIN=40.0
BUSY_PCT_MIN=95.0
IDLE_PCT_MAX=0.5
SENDER_CPU_LIMIT_MILLI=2000
REPORTED_CPU_MAX_PCT=25
DROP_RATIO_MIN=30.0
LOOKUPS_PER_PKT_MIN=3.0
PPS_FLOOR=20000
DEBUG_BOOT_TIMEOUT=240
DEBUG_TOTAL_TIMEOUT=420

MODE=plan
[ "${1:-}" = "--approved" ] && MODE=approved
[ "${1:-}" = "-h" ] && { sed -n '2,10p' "$0"; exit 0; }

step()  { echo; echo "=== [$(date -u +%H:%M:%S)] $* ==="; }
die()   { echo "!! ERROR: $*" >&2; exit 2; }
ge()    { awk -v th="$1" -v v="$2" 'BEGIN{exit !(v>=th)}'; }
kube()  { timeout 90 env KUBECONFIG="$KC" oc --kubeconfig "$KC" "$@"; }
ktop()  { timeout 60 env KUBECONFIG="$KC" kubectl --kubeconfig "$KC" top pod -n "$NS"; }
node_exec() {  # node_exec NODE 'inner bash snippet' [outfile]
  if [ "$MODE" = plan ]; then echo "PLAN: oc debug node/$1 -- bash -c: $2"; return 0; fi
  if [ -n "${3:-}" ]; then
    timeout "$DEBUG_TOTAL_TIMEOUT" env KUBECONFIG="$KC" oc --kubeconfig "$KC" \
      debug "node/$1" -q -- chroot /host /usr/bin/bash -c "$2" >> "$3" 2>&1
  else
    timeout "$DEBUG_TOTAL_TIMEOUT" env KUBECONFIG="$KC" oc --kubeconfig "$KC" \
      debug "node/$1" -q -- chroot /host /usr/bin/bash -c "$2" 2>&1 | head -c 1048576
  fi
}

# rps mask: hex words, HIGHEST word first (kernel __bitmap_parse fills word 0
# from the rightmost chunk). All online CPUs except $2 (-1 = none excluded).
rps_mask() {  # rps_mask NCPU EXCLUDE
  python3 - "$1" "$2" <<'PYEOF'
import sys
ncpu, exc = int(sys.argv[1]), int(sys.argv[2])
words = []
for base in range(0, ncpu, 32):
    w = 0
    for b in range(32):
        c = base + b
        if c < ncpu and c != exc:
            w |= 1 << b
    words.append(w)
print(",".join(f"{w:08x}" for w in reversed(words)))
PYEOF
}

snmp_udp_line() { kube -n "$NS" exec "$1" -- awk '/^Udp:/{u=$0} END{print u}' /proc/net/snmp 2>/dev/null; }
snmp_tag() {  # TAG POD -> "<iso-ts> <tag> <Udp line>"
  local line; line=$(snmp_udp_line "$2")
  case "$line" in Udp:*) echo "$(date -u +%FT%TZ) $1 $line"; return 0 ;; *) return 1 ;; esac
}

# measure DIR POD_SERVER POD_SENDER PINNED_CPU NODE_SENDER -> exit 0 GREEN / 1 RED / 2 err
measure() {
  local dir="$1" server_pod="$2" sender_pod="$3" pinned="$4" sender_node="$5"
  mkdir -p "$dir"
  step "measuring 45s window -> $dir (workload untouched)"
  local inner
  inner=$(sed -e "s/@WIN@/$CAPTURE_WINDOW/" -e "s/@POD@/$sender_pod/" "$REPL/inner-node.sh")
  : > "$dir/node-window.txt"
  if [ "$MODE" = approved ]; then
    ( timeout "$DEBUG_TOTAL_TIMEOUT" env KUBECONFIG="$KC" oc --kubeconfig "$KC" \
        debug "node/$sender_node" -q -- chroot /host /usr/bin/bash -c "$inner" >> "$dir/node-window.txt" 2>&1 ) &
    local pid=$!
    for i in $(seq 1 $((DEBUG_BOOT_TIMEOUT / 4))); do
      grep -q "=== NODE_TS_START ===" "$dir/node-window.txt" 2>/dev/null && break
      kill -0 "$pid" 2>/dev/null || break; sleep 4
    done
    grep -q "=== NODE_TS_START ===" "$dir/node-window.txt" || { echo "node capture boot timeout" >&2; return 2; }
    : > "$dir/pod-snmp.txt"; : > "$dir/pod-top.txt"
    snmp_tag server-t0 "$server_pod" >> "$dir/pod-snmp.txt" || return 2
    snmp_tag sender-t0 "$sender_pod" >> "$dir/pod-snmp.txt" || return 2
    ktop >> "$dir/pod-top.txt" 2>/dev/null; echo "---" >> "$dir/pod-top.txt"
    sleep $((CAPTURE_WINDOW - 8))
    snmp_tag server-t1 "$server_pod" >> "$dir/pod-snmp.txt" || return 2
    snmp_tag sender-t1 "$sender_pod" >> "$dir/pod-snmp.txt" || return 2
    ktop >> "$dir/pod-top.txt" 2>/dev/null
    for i in $(seq 1 90); do
      grep -q "=== NODE_TS_DONE ===" "$dir/node-window.txt" 2>/dev/null && break
      kill -0 "$pid" 2>/dev/null || break; sleep 5
    done
    wait "$pid" 2>/dev/null
    grep -q "=== NODE_TS_END ===" "$dir/node-window.txt" || { echo "node capture incomplete" >&2; return 2; }
  fi
  local metrics
  metrics=$(python3 "$REPL/parse-window.py" --dir "$dir" --cpu "$pinned" --require-sender) || return 2
  eval "$metrics"
  [ "$(printf '%.0f' "$SENDER_PPS")" -ge "$PPS_FLOOR" ] || { echo "sender pps $SENDER_PPS < floor (run void)" >&2; return 2; }
  local a1 a2 a3 a4
  a1=$(awk -v si="$CPU_SI_PCT" -v b="$BUSY_PCT_MIN" -v busy="$CPU_BUSY_PCT" -v im="$IDLE_PCT_MAX" -v idle="$CPU_IDLE_PCT" -v s="$SOFTIRQ_PCT_MIN" \
    'BEGIN{print (si>=s || (busy>=b && idle<=im)) ? "PASS" : "FAIL"}')
  a2=$([ "${REPORTED_CPU_MILLI:-0}" -le $((SENDER_CPU_LIMIT_MILLI * REPORTED_CPU_MAX_PCT / 100)) ] && echo PASS || echo FAIL)
  a3=$(ge "$DROP_RATIO_MIN" "$DROP_RATIO_PCT" && echo PASS || echo FAIL)
  a4=$(ge "$LOOKUPS_PER_PKT_MIN" "$LOOKUPS_PER_PKT" && echo PASS || echo FAIL)
  cat <<EOF
  sender pps ceiling           : $(printf '%.0f' "$SENDER_PPS")
  sender pinned CPU cpu$pinned : %si=$CPU_SI_PCT  %sys=$CPU_SYS_PCT  %idle=$CPU_IDLE_PCT  (busy=$CPU_BUSY_PCT%)
  sender reported CPU          : ${REPORTED_CPU_MILLI}m
  receiver delivered / dropped : $(printf '%.0f' "$SRV_DELIVERED_S")/s vs $(printf '%.0f' "$SRV_DROPPED_S")/s -> drop ratio ${DROP_RATIO_PCT}%
  sender-node OVS lookups      : $(printf '%.0f' "$LOOKUPS_S")/s = ${LOOKUPS_PER_PKT} lookups/pkt
  A1 saturation ... $a1 | A2 invisible ... $a2 | A3 rcvbuf drops ... $a3 | A4 lookups/pkt ... $a4
EOF
  if [ "$a1" = PASS ] && [ "$a2" = PASS ] && [ "$a3" = PASS ] && [ "$a4" = PASS ]; then
    echo "RESULT: RED (signature present)"; return 1
  fi
  echo "RESULT: GREEN (signature absent)"; return 0
}

# ============================================================================
step "phase 0: preconditions"
[ -f "$KC" ] || die "kubeconfig not found: $KC"
[ -x "$REPL/run.sh" ] || die "replicator not found: $REPL/run.sh"
[ -x "$REPO_ROOT/repro.sh" ] || die "workload driver not found: $REPO_ROOT/repro.sh"
echo "mode: $MODE (plan prints commands only; --approved executes the /sys writes)"
if [ "$MODE" != plan ]; then mkdir -p "$OUT"; fi

if [ "$MODE" = approved ]; then
  step "phase 1: RED baseline via the replicator (pre-approved workload op)"
  ( cd "$REPL" && ./run.sh ) > "$OUT/red-transcript.txt" 2>&1 || true
  tail -3 "$OUT/red-transcript.txt"
  grep -q "RESULT: RED" "$OUT/red-transcript.txt" || die "replicator did not reproduce RED — aborting before any /sys write"
else
  step "phase 1: RED baseline (PLAN)"
  echo "PLAN: ( cd $REPL && ./run.sh )  # pre-approved; exit 1 = RED expected; writes fresh out-red/state.env"
fi
[ -f "$STATE" ] || die "no $STATE — run the replicator red pass first (phase 1)"
# shellcheck disable=SC1090
. "$STATE"

step "phase 2: scope — resolve the two hot host-side veths (read-only)"
if [ "$MODE" = plan ]; then
  echo "PLAN: verify live placement matches the red run, then resolve each pod's host-side veth:"
  echo "PLAN:   oc debug node/$SENDER_NODE -- ovs-vsctl --format=csv --columns=name,external_ids list interface | grep -F '$SENDER_POD'"
  echo "PLAN:   oc debug node/$SERVER_NODE -- ovs-vsctl --format=csv --columns=name,external_ids list interface | grep -F '$SERVER_POD'"
  echo "PLAN:   oc -n $NS exec $SERVER_POD -- awk '{print \$39}' /proc/1/stat   # server's current CPU"
  VETH_SN="PLAN-VETH-SENDER"; VETH_SV="PLAN-VETH-SERVER"; SRV_CPU=-1
  NCPU_SN=96; NCPU_SV=96
else
  # guard: the placement recorded at red time must still be live
  live_sender_node=$(kube -n "$NS" get pods -l app=pctr-sender -o jsonpath='{.items[0].spec.nodeName}')
  live_server_node=$(kube -n "$NS" get pods -l app=pctr-server -o jsonpath='{.items[0].spec.nodeName}')
  [ "$live_sender_node" = "$SENDER_NODE" ] && [ "$live_server_node" = "$SERVER_NODE" ] \
    || die "live placement ($live_sender_node/$live_server_node) differs from red run ($SENDER_NODE/$SERVER_NODE) — re-run phase 1"
  VETH_SN=$(node_exec "$SENDER_NODE" "ovs-vsctl --format=csv --columns=name,external_ids list interface 2>/dev/null | grep -F '$SENDER_POD' | head -1 | cut -d, -f1 | tr -d '\"'")
  VETH_SV=$(node_exec "$SERVER_NODE" "ovs-vsctl --format=csv --columns=name,external_ids list interface 2>/dev/null | grep -F '$SERVER_POD' | head -1 | cut -d, -f1 | tr -d '\"'")
  [ -n "$VETH_SN" ] && [ -n "$VETH_SV" ] || die "could not resolve pod veth(s): sender='$VETH_SN' server='$VETH_SV'"
  # the server is not pinned; discover its current CPU to steer softirq away from it
  SRV_CPU=$(kube -n "$NS" exec "$SERVER_POD" -- awk '{print $39}' /proc/1/stat 2>/dev/null | head -1)
  case "$SRV_CPU" in ''|*[!0-9]*) SRV_CPU=-1; echo "NOTE: server CPU discovery failed — using full mask on the receiver node" ;; esac
  NCPU_SN=$(node_exec "$SENDER_NODE" "getconf _NPROCESSORS_ONLN")
  NCPU_SV=$(node_exec "$SERVER_NODE" "getconf _NPROCESSORS_ONLN")
fi
echo "sender veth: $VETH_SN @ $SENDER_NODE (hot CPU $PINNED_CPU)"
echo "server veth: $VETH_SV @ $SERVER_NODE (hot CPU ${SRV_CPU}; -1 = full mask)"
MASK_SN=$(rps_mask "${NCPU_SN:-96}" "$PINNED_CPU")
MASK_SV=$(rps_mask "${NCPU_SV:-96}" "$SRV_CPU")
echo "sender-node mask: $MASK_SN (excludes cpu$PINNED_CPU of ${NCPU_SN:-?})"
echo "server-node mask: $MASK_SV (excludes cpu${SRV_CPU} of ${NCPU_SV:-?})"

step "phase 3: baseline rps_cpus capture (rollback truth)"
if [ "$MODE" = plan ]; then
  echo "PLAN: for each of the two veths: read /sys/class/net/<veth>/queues/rx-*/rps_cpus and save to $OUT/rps-baseline.env"
  echo "PLAN: (expected all-zero per 00-incident.md resource scan: rps_cpus=0 on all 6,602 queues)"
else
  : > "$OUT/rps-baseline.env"
  for pair in "$SENDER_NODE:$VETH_SN" "$SERVER_NODE:$VETH_SV"; do
    node="${pair%%:*}"; veth="${pair##*:}"
    node_exec "$node" "for q in /sys/class/net/$veth/queues/rx-*; do printf '%s %s\n' \$q \$(cat \$q/rps_cpus); done" | \
      awk -v n="$node" -v v="$veth" '{print n"|"v"|"$1"|"$2}' >> "$OUT/rps-baseline.env"
  done
  [ -s "$OUT/rps-baseline.env" ] || die "baseline capture empty"
  wc -l "$OUT/rps-baseline.env"
fi

step "phase 4: APPLY rps_cpus masks (THE APPROVAL-GATED /sys WRITE)"
for pair in "$SENDER_NODE:$VETH_SN:$MASK_SN" "$SERVER_NODE:$VETH_SV:$MASK_SV"; do
  node="${pair%%:*}"; rest="${pair#*:}"; veth="${rest%%:*}"; mask="${rest##*:}"
  node_exec "$node" "for q in /sys/class/net/$veth/queues/rx-*; do echo $mask > \$q/rps_cpus; done && echo APPLIED $veth $mask"
done

step "phase 5: VERIFY applied"
node_exec "$SENDER_NODE" "cat /sys/class/net/$VETH_SN/queues/rx-*/rps_cpus | sort -u; awk '{d+=\$2} END{print \"softnet_dropped_total=\"d}' /proc/net/softnet_stat"
node_exec "$SERVER_NODE" "cat /sys/class/net/$VETH_SV/queues/rx-*/rps_cpus | sort -u"

step "phase 6: GREEN measurement (same assertions as run.sh)"
if [ "$MODE" = approved ]; then
  measure "$OUT/apply" "$SERVER_POD" "$SENDER_POD" "$PINNED_CPU" "$SENDER_NODE"
  green_rc=$?
  [ "$green_rc" -eq 0 ] || echo "!! WARNING: expected GREEN (exit 0), got $green_rc — recorded honestly"
  echo "GREEN_RC=$green_rc" >> "$OUT/state.env"
  node_exec "$SENDER_NODE" "awk '{d+=\$2} END{print \"softnet_dropped_total_after=\"d}' /proc/net/softnet_stat"
else
  echo "PLAN: 45s window capture on $SENDER_NODE (inner-node.sh) + pod snmp/top, parsed by parse-window.py"
  echo "PLAN: assertions A1-A4 identical to run.sh; GREEN = any assertion fails while sender >= ${PPS_FLOOR} pps"
  echo "PLAN: expected GREEN via A1 (%si on cpu$PINNED_CPU falls below ${SOFTIRQ_PCT_MIN}%) and likely A3 (drop ratio below ${DROP_RATIO_MIN}%);"
  echo "PLAN: A4 lookups/pkt is EXPECTED TO STAY RED — RPS does not fix the upstream ct+recirc defect"
fi

step "phase 7: ROLLBACK — restore saved baseline masks (approval-gated /sys write)"
if [ "$MODE" = approved ]; then
  while IFS='|' read -r node veth qpath val; do
    q="${qpath%% *}"; [ "$q" = "$qpath" ] || val="${qpath#* }"
    node_exec "$node" "echo ${val:-0} > $q/rps_cpus"
  done < "$OUT/rps-baseline.env"
else
  echo "PLAN: restore each queue's saved value from $OUT/rps-baseline.env (all-zero expected)"
fi

step "phase 8: VERIFY rolled back"
node_exec "$SENDER_NODE" "cat /sys/class/net/$VETH_SN/queues/rx-*/rps_cpus | sort -u"
node_exec "$SERVER_NODE" "cat /sys/class/net/$VETH_SV/queues/rx-*/rps_cpus | sort -u"

step "phase 9: RED-AGAIN measurement (mechanism proof: RPS was the only variable)"
if [ "$MODE" = approved ]; then
  measure "$OUT/rollback" "$SERVER_POD" "$SENDER_POD" "$PINNED_CPU" "$SENDER_NODE"
  red2_rc=$?
  [ "$red2_rc" -eq 1 ] || echo "!! WARNING: expected RED (exit 1) after rollback, got $red2_rc — recorded honestly"
  echo "RED2_RC=$red2_rc" >> "$OUT/state.env"
else
  echo "PLAN: identical measurement after rollback -> expect RED again (exit 1): the RPS mask was the only variable"
fi

step "phase 10: restore as-found fan-in load (pre-approved) and finish"
if [ "$MODE" = approved ]; then
  ( cd "$REPO_ROOT" && timeout 600 ./repro.sh fanin ) | tail -3
  kube -n "$NS" get pods -o wide | head -12
  echo
  echo "done. rps_cpus restored to baseline; workload back to fan-in (as found)."
  echo "artifacts: $OUT/ (rps-baseline.env, apply/, rollback/, state.env)"
else
  echo "PLAN: ( cd $REPO_ROOT && ./repro.sh fanin )"
  echo "plan complete — re-run with --approved after the user approves the /sys writes."
fi
