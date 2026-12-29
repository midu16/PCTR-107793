#!/usr/bin/env python3
"""PCTR-107793 — summarize evidence-vm-* snapshots into human deltas.

Reads the before/after files produced by run-replication.sh and prints:
  * per-CPU NET_RX softirq deltas (events/s)
  * per-CPU %softirq from /proc/stat deltas
  * ovs-dpctl lookup / mask-walk / upcall(miss) deltas
  * per-netns UDP InDatagrams / RcvbufErrors / OutDatagrams deltas

Usage: summarize.py <evidence-dir>
"""
import os
import re
import sys

WINDOW = 60  # snapshot window used by run-replication.sh (default)

def num(s):
    return float(s.replace(",", ""))

def parse_softirqs(text):
    out = {}
    for line in text.splitlines():
        m = re.match(r"\s*(NET_RX|NET_TX):\s+(.*)", line)
        if m:
            out[m.group(1)] = [int(x) for x in m.group(2).split()]
    return out

def parse_stat(text):
    out = {}
    for line in text.splitlines():
        m = re.match(r"(cpu\d+|\*?)\s+(.*)", line)
        if m and m.group(1):
            out[m.group(1)] = [int(x) for x in m.group(2).split()]
    return out

def parse_dpctl(text):
    out = {}
    m = re.search(r"lookups:\s*hit:([\d,.]+)\s*missed:([\d,.]+)\s*lost:([\d,.]+)", text)
    if m:
        out["lookups_hit"] = num(m.group(1))
        out["upcalls"] = num(m.group(2))      # missed = upcalls to ovs-vswitchd
        out["lost"] = num(m.group(3))
    m = re.search(r"masks:\s*hit:([\d,.]+)\s*total:([\d,.]+)\s*hit/pkt:([\d.]+)", text)
    if m:
        out["mask_hit"] = num(m.group(1))
        out["hit_per_pkt"] = float(m.group(3))
    m = re.search(r"cache:\s*hit:([\d,.]+)\s*hit-rate:([\d.]+)%", text)
    if m:
        out["cache_hit"] = num(m.group(1))
        out["cache_rate"] = float(m.group(2))
    return out

def parse_snmp(text):
    lines = [l for l in text.splitlines() if l.startswith("Udp:")]
    if len(lines) < 2:
        return {}
    keys = lines[0].split()[1:]
    vals = [int(x) for x in lines[1].split()[1:]]
    return dict(zip(keys, vals))

def main(d):
    print(f"== summary of {d} ==")
    for node in ("node1", "node2"):
        b = os.path.join(d, f"{node}.softirqs-before.stat")
        a = os.path.join(d, f"{node}.softirqs-after.stat")
        if not (os.path.exists(b) and os.path.exists(a)):
            continue
        bt, at = open(b).read(), open(a).read()
        sb, sa = parse_softirqs(bt), parse_softirqs(at)
        cb, ca = parse_stat(bt), parse_stat(at)

        if "NET_RX" in sb and "NET_RX" in sa:
            deltas = [(y - x) for x, y in zip(sb["NET_RX"], sa["NET_RX"])]
            hot = sorted(range(len(deltas)), key=lambda i: -deltas[i])[:3]
            print(f"\n[{node}] NET_RX softirq delta over {WINDOW}s (top CPUs):")
            for i in hot:
                print(f"    cpu{i}: {deltas[i]:,} events (~{deltas[i]/WINDOW:,.0f}/s)")
            total = sum(deltas)
            print(f"    total: {total:,} (~{total/WINDOW:,.0f}/s) across {len(deltas)} CPUs")

        si = []
        for cpu, v in ca.items():
            if cpu in cb:
                dtot = sum(v) - sum(cb[cpu]) or 1
                dsi = v[6] - cb[cpu][6]   # /proc/stat: user nice system idle iowair irq SOFTIRQ steal
                si.append((cpu, 100.0 * dsi / dtot))
        si.sort(key=lambda x: -x[1])
        print(f"[{node}] %softirq (top CPUs): " + ", ".join(f"{c}={p:.1f}%" for c, p in si[:3]))

        db_f, da_f = os.path.join(d, f"{node}.dpctl-before"), os.path.join(d, f"{node}.dpctl-after")
        if os.path.exists(db_f) and os.path.exists(da_f):
            db, da = parse_dpctl(open(db_f).read()), parse_dpctl(open(da_f).read())
            if db and da:
                dlu = da.get("lookups_hit", 0) - db.get("lookups_hit", 0)
                dmask = da.get("mask_hit", 0) - db.get("mask_hit", 0)
                dup = da.get("upcalls", 0) - db.get("upcalls", 0)
                dcache = da.get("cache_hit", 0) - db.get("cache_hit", 0)
                print(f"[{node}] dpctl: flow lookups +{dlu:,.0f} (~{dlu/WINDOW:,.0f}/s), "
                      f"mask-cache hits +{dcache:,.0f} ({100.0*dcache/max(dlu,1):.1f}% of lookups), "
                      f"upcalls(missed) +{dup:,.0f}")

        sb_f, sa_f = os.path.join(d, f"{node}.snmp-before"), os.path.join(d, f"{node}.snmp-after")
        if os.path.exists(sb_f) and os.path.exists(sa_f):
            ub, ua = parse_snmp(open(sb_f).read()), parse_snmp(open(sa_f).read())
            if ub and ua:
                parts = []
                for k in ("InDatagrams", "OutDatagrams", "RcvbufErrors"):
                    if k in ub and k in ua:
                        parts.append(f"{k} {ub[k]:,} -> {ua[k]:,} (delta +{ua[k]-ub[k]:,})")
                print(f"[{node}] Udp: " + "; ".join(parts))

if __name__ == "__main__":
    main(sys.argv[1])
