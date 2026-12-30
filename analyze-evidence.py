#!/usr/bin/env python3
"""Analyze PCTR-107793 node-snapshot evidence files (ngc686 collector format).

Usage: analyze-evidence.py EVIDENCE_DIR [EVIDENCE_DIR ...]

For each <node>.node-snapshots.txt, computes over the paired window:
  * per-CPU NET_RX / NET_TX softirq rates (from /proc/softirqs deltas)
  * per-CPU %usr / %sys / %softirq / %idle (from /proc/stat deltas)
  * OVS datapath: flow-lookup ("masked_flow_lookup") rate, mask walk per
    packet, upcall (miss) rate, microflow-cache hit rate (from ovs-dpctl show)
  * conntrack entry delta
Prints the top CPUs by NET_RX and by %softirq, cross-references the python
pods' pinned CPUs (PY_PROCS PSR column), and the pod-side UDP deltas when
present (pod-udp-deltas.txt), next to kubectl top (pod-top.txt).
"""
import glob
import os
import re
import sys


def parse_sections(path):
    sections = {}
    cur = None
    buf = []
    with open(path) as f:
        for line in f:
            if line.startswith("=== ") and line.rstrip().endswith(" ==="):
                if cur:
                    sections[cur] = buf
                cur = line.strip("= \n")
                buf = []
            elif cur:
                buf.append(line.rstrip("\n"))
    if cur:
        sections[cur] = buf
    return sections


def parse_softirqs(lines):
    """Return {cpu_idx: {label: count}}."""
    rows = [l.split() for l in lines if l.strip()]
    if not rows:
        return {}
    # Header = leading lines whose tokens (from col 1) are all CPUxx names;
    # wide boxes (96 CPUs) can wrap the header AND the data rows.
    header = []
    idx = 0
    while idx < len(rows) and rows[idx][1:]:
        if all(re.fullmatch(r"CPU\d+", t) for t in rows[idx][1:]):
            header.append(rows[idx][1:])
            idx += 1
        else:
            break
    if not header:
        return {}
    cpus = [t.removeprefix("CPU") for h in header for t in h]
    nper = [len(h) for h in header]  # values per wrapped line
    out = {}
    while idx < len(rows):
        group = rows[idx:idx + len(header)]
        idx += len(header)
        if not group:
            break
        label = group[0][0].rstrip(":")
        vals = []
        vals += group[0][1:]
        for g in group[1:]:
            vals += g  # continuation lines carry no label
        if len(vals) < len(cpus):
            continue  # short/unwrapped row (e.g. fewer CPUs than header)
        for i, c in enumerate(cpus):
            out.setdefault(int(c), {})[label] = int(vals[i])
    return out


def parse_stat(lines):
    """Return {cpu_idx: [user,nice,system,idle,iowait,irq,softirq,steal]}."""
    out = {}
    for l in lines:
        if l.startswith("cpu") and l.strip() != "":
            p = l.split()
            name = p[0]
            if name == "cpu":
                continue
            idx = int(name[3:])
            v = list(map(int, p[1:9]))
            out[idx] = v
    return out


def parse_dp_show(lines):
    txt = "\n".join(lines)
    d = {}
    m = re.search(r"lookups: hit:(\d+) missed:(\d+) lost:(\d+)", txt)
    if m:
        d["hit"], d["missed"], d["lost"] = map(int, m.groups())
    m = re.search(r"masks: hit:(\d+) total:(\d+) hit/pkt:([\d.]+)", txt)
    if m:
        d["mask_hit"], d["mask_total"], d["hit_per_pkt"] = int(m.group(1)), int(m.group(2)), float(m.group(3))
    m = re.search(r"cache: hit:(\d+) hit-rate:([\d.]+)%", txt)
    if m:
        d["cache_hit"], d["cache_rate"] = int(m.group(1)), float(m.group(2))
    m = re.search(r"flows: (\d+)", txt)
    if m:
        d["flows"] = int(m.group(1))
    return d


def ts_key(s):
    return s  # ISO


def seconds_between(a, b):
    import datetime
    fa = datetime.datetime.fromisoformat(a.replace("Z", "+00:00"))
    fb = datetime.datetime.fromisoformat(b.replace("Z", "+00:00"))
    return (fb - fa).total_seconds()


def pct(d1, d2, i):
    """% time in field i over the window for one CPU."""
    total1 = sum(d1)
    total2 = sum(d2)
    dt = total2 - total1
    if dt <= 0:
        return 0.0
    return 100.0 * (d2[i] - d1[i]) / dt


FIELDS = {"usr": 0, "nice": 1, "sys": 2, "idle": 3, "iowait": 4, "irq": 5, "si": 6, "steal": 7}


def analyze(snaps):
    name = os.path.basename(snaps).replace(".node-snapshots.txt", "")
    s = parse_sections(snaps)
    if "SOFTIRQ_SNAP1" not in s or "SOFTIRQ_SNAP2" not in s:
        print(f"!! {name}: no paired snapshots")
        return
    t0 = s["NODE_TS_START"][0].split()[0] if s.get("NODE_TS_START") else "?"
    t1 = s["NODE_TS_END"][0].split()[0] if s.get("NODE_TS_END") else "?"
    try:
        win = seconds_between(t0, t1)
    except Exception:
        win = 0
    print(f"\n########## {name}  window {t0} -> {t1} ({win:.0f}s) ##########")

    sq1, sq2 = parse_softirqs(s["SOFTIRQ_SNAP1"]), parse_softirqs(s["SOFTIRQ_SNAP2"])
    if sq1 and sq2:
        rx = {c: (sq2[c]["NET_RX"] - sq1[c]["NET_RX"]) / win for c in sq1 if c in sq2}
        tx = {c: (sq2[c]["NET_TX"] - sq1[c]["NET_TX"]) / win for c in sq1 if c in sq2}
        top = sorted(rx.items(), key=lambda kv: -kv[1])[:5]
        print("NET_RX softirq rate, top 5 CPUs (events/s):")
        for c, r in top:
            print(f"  cpu{c:<3d} rx={r:>12,.0f}/s   tx={tx.get(c,0):>12,.0f}/s")
        print(f"  node total NET_RX = {sum(rx.values()):,.0f}/s")

    if "STAT_SNAP1" in s and "STAT_SNAP2" in s:
        st1, st2 = parse_stat(s["STAT_SNAP1"]), parse_stat(s["STAT_SNAP2"])
        rows = []
        tot_si = 0.0
        for c in st1:
            if c in st2:
                si = pct(st1[c], st2[c], FIELDS["si"])
                tot_si += si
                rows.append((si, c,
                             pct(st1[c], st2[c], FIELDS["usr"]),
                             pct(st1[c], st2[c], FIELDS["sys"]),
                             pct(st1[c], st2[c], FIELDS["idle"])))
        rows.sort(reverse=True)
        top10 = sum(r[0] for r in rows[:10]) / min(10, len(rows)) if rows else 0
        print(f"node-wide softirq: {tot_si/100:.2f} CPU-cores ({tot_si/len(rows):.1f}% avg per CPU of {len(rows)}); "
              f"avg %si of 10 hottest = {top10:.1f}%")
        print("%time per CPU (top 5 by %softirq):")
        print("  cpu   %usr   %sys   %softirq   %idle")
        for si, c, usr, sys_, idle in rows[:5]:
            print(f"  cpu{c:<3d} {usr:5.1f} {sys_:6.1f} {si:9.1f} {idle:8.1f}")

    if "OVS_DP_SHOW_1" in s and "OVS_DP_SHOW_2" in s:
        d1, d2 = parse_dp_show(s["OVS_DP_SHOW_1"]), parse_dp_show(s["OVS_DP_SHOW_2"])
        lookups = (d2.get("hit", 0) + d2.get("missed", 0)) - (d1.get("hit", 0) + d1.get("missed", 0))
        upcalls = d2.get("missed", 0) - d1.get("missed", 0)
        print(f"OVS kernel datapath (system@ovs-system):")
        print(f"  flow lookups (masked_flow_lookup): {lookups/win:,.0f}/s  ({lookups:,} in {win:.0f}s)")
        print(f"  masks hit/pkt: {d2.get('hit_per_pkt', 0):.2f}   (mask walks {d2.get('mask_hit',0)-d1.get('mask_hit',0):,} in window)")
        print(f"  upcalls (misses): {upcalls/win:,.1f}/s  ({100.0*upcalls/max(lookups,1):.3f}% of lookups)")
        print(f"  microflow cache hit-rate: {d2.get('cache_rate', 0):.1f}%")
        print(f"  megaflows installed: {d2.get('flows', 0)}")

    if "NF_CT_1" in s and "NF_CT_2" in s:
        try:
            n1 = int(s["NF_CT_1"][0].strip())
            n2 = int(s["NF_CT_2"][0].strip())
            print(f"nf_conntrack_count: {n1:,} -> {n2:,}  (delta {n2-n1:+,})")
        except (ValueError, IndexError):
            pass

    for tag in ("PY_PROCS_1", "PY_PROCS_2"):
        if tag in s and s[tag]:
            print(f"{tag}: " + " | ".join(x.strip() for x in s[tag] if "python" in x or "PID" in x)[:300])


def analyze_pod_side(d):
    f = os.path.join(d, "pod-udp-deltas.txt")
    if not os.path.exists(f):
        return
    print(f"\n########## pod side ({os.path.basename(d)}) ##########")
    snaps = {}
    order = []
    for line in open(f):
        p = line.split(None, 2)
        if len(p) == 3:
            snaps[p[1]] = p[2].split()
            order.append(p[1])
    for a, b in zip(order, order[1:]):
        if not a.endswith("-t0") or not b.startswith(a[:-3]):
            continue
        dt = seconds_between(snaps[a][0], snaps[b][0]) if False else None
        # timestamps: label line already consumed; recompute from file lines
    # simpler: pairwise in order server-t0/sender-t0/server-t1/sender-t1
    lines = [l.split(None, 2) for l in open(f) if l.strip()]
    recs = {}
    for ts, tag, vals in lines:
        recs[tag] = (ts, vals.split())
    if "server-t0" in recs and "server-t1" in recs:
        (t0, v0), (t1, v1) = recs["server-t0"], recs["server-t1"]
        w = seconds_between(t0, t1)
        # Udp: InDatagrams NoPorts InErrors OutDatagrams RcvbufErrors ...
        in0, in1 = int(v0[1]), int(v1[1])
        rb0, rb1 = int(v0[5]), int(v1[5])
        out0, out1 = int(v0[4]), int(v1[4])
        print(f"server Udp over {w:.0f}s: InDatagrams {in1-in0:,} ({(in1-in0)/w:,.0f}/s), "
              f"RcvbufErrors {rb1-rb0:,} ({(rb1-rb0)/w:,.0f}/s), OutDatagrams {(out1-out0):,}")
        offered = (in1 - in0) + (rb1 - rb0)
        print(f"  offered to server socket ≈ {offered:,} ({offered/w:,.0f}/s), "
              f"dropped at rcvbuf = {100.0*(rb1-rb0)/max(offered,1):.1f}%")
    stags = sorted(t for t in recs if t.startswith("sender") and t.endswith("-t0"))
    tot = 0
    for a in stags:
        b = a[:-3] + "-t1"
        if b not in recs:
            continue
        (t0, v0), (t1, v1) = recs[a], recs[b]
        w = seconds_between(t0, t1)
        out0, out1 = int(v0[4]), int(v1[4])
        tot += out1 - out0
        print(f"{a} OutDatagrams over {w:.0f}s: {out1-out0:,} ({(out1-out0)/w:,.0f} pps)")
    if tot:
        print(f"aggregate sender OutDatagrams: {tot:,}")
    top = os.path.join(d, "pod-top.txt")
    if os.path.exists(top):
        print("kubectl top pod:")
        for l in open(top):
            if "pctr-" in l:
                print("  " + l.rstrip())


def main():
    for d in sys.argv[1:]:
        for f in sorted(glob.glob(os.path.join(d, "*.node-snapshots.txt"))):
            analyze(f)
        analyze_pod_side(d)


if __name__ == "__main__":
    main()
