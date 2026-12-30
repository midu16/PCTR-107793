# Runs INSIDE 'oc debug node/<n> -q -- chroot /host /usr/bin/bash -c' on the
# SENDER NODE (run.sh substitutes the placeholders before shipping it):
#   @WIN@ = capture window in seconds
#   @POD@ = sender pod name ("" in counterfactual mode -> veth section skipped)
#
# Strictly read-only: /proc reads, ovs-dpctl show, ovs-vsctl list, ethtool -k/-l,
# sysfs reads. Paired snapshots around `sleep @WIN@`; all deltas are computed
# offline by parse-window.py. Emits === SECTION === markers like the incident's
# collect-node-evidence.sh so the same section parser applies.
set -u

echo "=== NODE_TS_START ==="
date -u +%FT%TZ
echo "=== STAT_SNAP1 ==="
cat /proc/stat
echo "=== OVS_DP_SHOW_1 ==="
ovs-dpctl show

sleep @WIN@

echo "=== NODE_TS_END ==="
date -u +%FT%TZ
echo "=== STAT_SNAP2 ==="
cat /proc/stat
echo "=== OVS_DP_SHOW_2 ==="
ovs-dpctl show

# --- GRO / EnableUDPAggregation verification (informational; after the window
# so it can never disturb the paired snapshots). Mirrors what upstream's
# setupVethUDPAggregationHost() (helper_linux.go:72-102) configures. ---
POD="@POD@"
if [ -n "$POD" ]; then
  echo "=== GRO_CHECK_START ==="
  # OVS interface name == host-side veth name (OVN-K plugs the veth into br-int)
  V=$(ovs-vsctl --format=csv --columns=name,external_ids list interface 2>/dev/null \
        | grep -F "$POD" | head -1 | cut -d, -f1 | tr -d '"')
  echo "=== VETH_NAME ==="
  echo "$V"
  if [ -n "$V" ]; then
    echo "=== VETH_ETHTOOL_K ==="
    ethtool -k "$V" 2>&1
    echo "=== VETH_GRO_FLUSH_TIMEOUT ==="
    cat "/sys/class/net/$V/gro_flush_timeout" 2>&1
    echo "=== VETH_CHANNELS ==="
    ethtool -l "$V" 2>&1
  fi
  echo "=== GRO_CHECK_END ==="
fi

echo "=== GENEVE_ETHTOOL_K ==="
ethtool -k genev_sys_6081 2>&1
UP=$(ovs-vsctl list-ports br-ex 2>/dev/null | grep -v "^patch" | head -1)
echo "=== UPLINK_NAME ==="
echo "$UP"
echo "=== UPLINK_ETHTOOL_K ==="
ethtool -k "$UP" 2>&1

echo "=== NODE_TS_DONE ==="
date -u +%FT%TZ
