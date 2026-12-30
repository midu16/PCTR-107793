echo "=== TS1 $(date -u +%FT%TZ) ==="
echo "=== NET_IFACES ==="; ls /sys/class/net/
echo "=== STAT_1 ==="; cat /proc/stat
echo "=== SOFTNET_1 ==="; cat /proc/net/softnet_stat
echo "=== SOFTIRQS_1 ==="; cat /proc/softirqs
echo "=== OVS_DP_1 ==="; ovs-dpctl show
echo "=== GENEVE_STATS_1 ==="; cat /sys/class/net/genev_sys_6081/statistics/rx_packets /sys/class/net/genev_sys_6081/statistics/tx_packets
echo "=== NFCT_1 ==="; cat /proc/sys/net/netfilter/nf_conntrack_count
echo "=== PY_PS_1 ==="; ps -eo pid,psr,pcpu,comm | grep -E "PID|python"
sleep 12
echo "=== TS2 $(date -u +%FT%TZ) ==="
echo "=== STAT_2 ==="; cat /proc/stat
echo "=== SOFTNET_2 ==="; cat /proc/net/softnet_stat
echo "=== SOFTIRQS_2 ==="; cat /proc/softirqs
echo "=== OVS_DP_2 ==="; ovs-dpctl show
echo "=== GENEVE_STATS_2 ==="; cat /sys/class/net/genev_sys_6081/statistics/rx_packets /sys/class/net/genev_sys_6081/statistics/tx_packets
echo "=== NFCT_2 ==="; cat /proc/sys/net/netfilter/nf_conntrack_count
echo "=== PY_PS_2 ==="; ps -eo pid,psr,pcpu,comm | grep -E "PID|python"
echo "=== RPS_CPUS ==="; for f in /sys/class/net/*/queues/rx-*/rps_cpus; do echo "$f $(cat $f)"; done
echo "=== RPS_FLOW_CNT ==="; for f in /sys/class/net/*/queues/rx-*/rps_flow_cnt; do echo "$f $(cat $f)"; done
echo "=== NIC_IRQS ==="; head -1 /proc/interrupts; grep -Ei "mlx|eth|eno|ens|bond" /proc/interrupts | head -80
echo "=== IRQ_AFF_LIST ==="; for d in /proc/irq/[0-9]*; do echo "$(basename $d) $(cat $d/smp_affinity_list 2>/dev/null)"; done | head -160
echo "=== GENEVE_LINK ==="; ip -d link show genev_sys_6081 2>/dev/null
echo "=== OVS_VSCTL_SHOW ==="; ovs-vsctl show
echo "=== OVS_OTHER_CONFIG ==="; ovs-vsctl get Open_vSwitch . other_config 2>/dev/null
echo "=== PMD_APPCTL ==="; ovs-appctl dpif-netdev/pmd-stats-show 2>&1 | head -5
echo "=== SNMP_IP_ICMP ==="; grep -E "^Ip:|^Icmp:" /proc/net/snmp | tail -4
echo "=== TRACER_TAIL ==="; tail -60 /var/lib/pctr-107793-tracer/tracer.csv 2>/dev/null
echo "=== CT_ZONE_MEGAFLOW_COUNT ==="; ovs-dpctl dump-flows | grep -c "ct(zone"
echo "=== UDP_MEGAFLOWS_SAMPLE ==="; ovs-dpctl dump-flows | grep "proto=17" | head -30
echo "=== CT_DUMP_SAMPLE ==="; ovs-dpctl dump-conntrack 2>/dev/null | head -15
echo "=== NFT_IPT_SIZE ==="; nft list ruleset 2>/dev/null | wc -l; iptables-save 2>/dev/null | wc -l
echo "=== TS_END $(date -u +%FT%TZ) ==="
