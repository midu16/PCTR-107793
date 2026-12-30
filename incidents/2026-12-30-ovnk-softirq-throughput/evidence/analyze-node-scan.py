#!/usr/bin/env python3
"""Analyze PCTR-107793 node-scan captures (paired 12s snapshots per node).

Input: <node>.loadon-node-scan.txt files produced by node-scan-inner.sh
(via `oc debug node/<n> -- chroot /host bash -c "$(cat node-scan-inner.sh)"`).

Computes per node:
  * per-CPU %usr/%sys/%irq/%softirq/%idle deltas from /proc/stat
  * softirq CPU-cores node-wide (sum of %si over 96 CPUs / 100)
  * /proc/net/softnet_stat per-CPU processed/dropped/squeeze rates (hex!)
  * /proc/softirqs NET_RX/NET_TX event rates per CPU
  * ovs-dpctl lookup/upcall/miss/lost/mask-walk/cache deltas
  * genev_sys_6081 rx/tx pps, nf_conntrack delta
  * RPS config summary, conntrack-zone histogram over the megaflow sample

Usage: analyze-node-scan.py <file.loadon-node-scan.txt> [...] > analysis.txt
"""
import re
import sys

CLK = 100  # USER_HZ


def sections(path):
    sec, name = {}, None
    for line in open(path, encoding="utf-8", errors="replace"):
        m = re.match(r"^=== (.*?) ===", line.rstrip("\n"))
        if m:
            parts = m.group(1).split(None, 1)
            name = parts[0]
            # keep any inline payload (e.g. the TS timestamps) as first content
            sec[name] = parts[1:] and [parts[1]] or []
        elif name:
            sec[name].append(line.rstrip("\n"))
    return sec


def ts(s):
    import datetime
    return datetime.datetime.strptime(s.strip(), "%Y-%m-%dT%H:%M:%SZ").timestamp()


def parse_stat(lines):
    out = {}
    for line in lines:
        p = line.split()
        if p and p[0].startswith("cpu"):
            try:
                out[p[0]] = list(map(int, p[1:9]))
            except ValueError:
                pass
    return out


def parse_softnet(lines):
    out = []
    for line in lines:
        p = line.split()
        if len(p) >= 3:
            try:
                out.append([int(x, 16) for x in p])  # hex on this kernel
            except ValueError:
                pass
    return out


def parse_softirqs(lines):
    rows = [l.split() for l in lines if l.strip()]
    if not rows:
        return {}
    header = [h.lower() for h in rows[0]]
    out = {}
    for row in rows[1:]:
        label = row[0].rstrip(":").upper()
        vals = [int(v) for v in row[1:]]
        out[label] = vals
    return out


def parse_ovsdp(lines):
    txt = "\n".join(lines)
    d = {}
    m = re.search(r"lookups: hit:(\d+) missed:(\d+) lost:(\d+)", txt)
    if m:
        d["hit"], d["missed"], d["lost"] = map(int, m.groups())
    m = re.search(r"masks: hit:(\d+) total:(\d+)(?: hit/pkt:([\d.]+))?", txt)
    if m:
        d["mask_hit"], d["mask_total"] = int(m.group(1)), int(m.group(2))
    m = re.search(r"cache: hit:(\d+) hit-rate:([\d.]+)%", txt)
    if m:
        d["cache_hit"], d["cache_rate"] = int(m.group(1)), float(m.group(2))
    return d


def pct(dv, dtot):
    return 100.0 * dv / dtot if dtot > 0 else 0.0


def analyze(path):
    sec = sections(path)
    node = path.split("/")[-1].split(".")[0]
    t1 = ts(sec["TS1"][-1]) if sec.get("TS1") else 0
    t2 = ts(sec["TS2"][-1]) if sec.get("TS2") else 0
    dt = max(t2 - t1, 1e-6) if t1 else 0
    print(f"\n{'='*78}\nNODE {node}   window TS1..TS2 = {dt:.0f}s\n{'='*78}")

    # --- /proc/stat per-CPU deltas ---
    s1, s2 = parse_stat(sec["STAT_1"]), parse_stat(sec["STAT_2"])
    cpus = sorted([c for c in s2 if c != "cpu" and c in s1],
                  key=lambda c: int(c[3:]))
    rows = []
    tot_si = 0
    for c in cpus:
        d = [b - a for a, b in zip(s1[c][:8], s2[c][:8])]
        dtot = sum(d)
        si_pct = pct(d[6], dtot)
        tot_si += d[6]
        rows.append((c, pct(d[0] + d[1], dtot), pct(d[2], dtot),
                     pct(d[5], dtot), si_pct, pct(d[3] + d[4], dtot)))
    print(f"softirq total: {tot_si/CLK/dt:.2f} CPU-cores node-wide "
          f"(sum %si/100 over {len(cpus)} CPUs)")
    print(f"top CPUs by %softirq (usr/sys/irq/si/idle %):")
    for c, u, sy, ir, si, idl in sorted(rows, key=lambda r: -r[4])[:12]:
        print(f"  {c:>6}: {u:5.1f} {sy:5.1f} {ir:4.1f} {si:6.1f} {idl:6.1f}")

    # --- softnet_stat deltas ---
    n1, n2 = parse_softnet(sec["SOFTNET_1"]), parse_softnet(sec["SOFTNET_2"])
    n = min(len(n1), len(n2))
    proc = [(i, n2[i][0] - n1[i][0], n2[i][1] - n1[i][1],
             n2[i][2] - n1[i][2]) for i in range(n)]
    tp = sum(p[1] for p in proc) / dt
    td = sum(p[2] for p in proc) / dt
    tsq = sum(p[3] for p in proc) / dt
    print(f"\nsoftnet_stat: processed={tp:,.0f}/s dropped={td:,.0f}/s "
          f"time_squeeze={tsq:,.0f}/s  top CPUs by processed (rate/s):")
    for i, p_, dr, sq in sorted(proc, key=lambda r: -r[1])[:8]:
        print(f"  cpu{i:<3} processed={p_/dt:>10,.0f}/s dropped={dr/dt:>8,.0f}/s "
              f"squeeze={sq/dt:>6,.0f}/s")

    # --- /proc/softirqs NET_RX / NET_TX ---
    q1, q2 = parse_softirqs(sec["SOFTIRQS_1"]), parse_softirqs(sec["SOFTIRQS_2"])
    for lbl in ("NET_RX", "NET_TX"):
        if lbl in q1 and lbl in q2:
            deltas = [b - a for a, b in zip(q1[lbl], q2[lbl])]
            tot = sum(deltas)
            top = sorted(range(len(deltas)), key=lambda i: -deltas[i])[:6]
            topstr = ", ".join(f"cpu{i}={deltas[i]/dt:,.0f}/s" for i in top)
            print(f"{lbl}: total={tot/dt:,.0f}/s  hot: {topstr}")

    # --- ovs-dpctl ---
    o1, o2 = parse_ovsdp(sec["OVS_DP_1"]), parse_ovsdp(sec["OVS_DP_2"])
    if o1 and o2:
        look = (o2["hit"] + o2["missed"]) - (o1["hit"] + o1["missed"])
        hit = o2["hit"] - o1["hit"]
        up = o2["missed"] - o1["missed"]
        lost = o2["lost"] - o1["lost"]
        mh = o2["mask_hit"] - o1["mask_hit"]
        ch = o2["cache_hit"] - o1["cache_hit"]
        print(f"\novs-dpctl: lookups={look/dt:,.0f}/s (hit {hit/dt:,.0f}/s) "
              f"upcalls={up/dt:,.1f}/s ({100.0*up/max(look,1):.3f}% of lookups) lost={lost}")
        print(f"           masks walked/lookup={mh/max(hit,1):.2f}  "
              f"microflow-cache hit-rate over window={100.0*ch/max(hit,1):.1f}%")

    # --- geneve + conntrack ---
    if "GENEVE_STATS_1" in sec and "GENEVE_STATS_2" in sec:
        g1 = [int(x) for x in " ".join(sec["GENEVE_STATS_1"]).split()]
        g2 = [int(x) for x in " ".join(sec["GENEVE_STATS_2"]).split()]
        if len(g1) == len(g2) == 2:
            print(f"genev_sys_6081: rx=(decap inbound) {(g2[0]-g1[0])/dt:,.0f}/s  "
                  f"tx=(encap outbound) {(g2[1]-g1[1])/dt:,.0f}/s")
    if "NFCT_1" in sec and "NFCT_2" in sec:
        try:
            c1 = int(sec["NFCT_1"][0])
            c2 = int(sec["NFCT_2"][0])
            print(f"nf_conntrack_count: {c1} -> {c2} (delta {c2-c1} over {dt:.0f}s)")
        except (ValueError, IndexError):
            pass

    # --- RPS summary ---
    if "RPS_CPUS" in sec:
        vals = set()
        nq = 0
        for line in sec["RPS_CPUS"]:
            parts = line.split()
            if len(parts) == 2:
                nq += 1
                vals.add(parts[1])
        print(f"RPS rps_cpus: {nq} queues, distinct values: {sorted(vals)}")

    # --- megaflow ct zones ---
    if "UDP_MEGAFLOWS_SAMPLE" in sec:
        zones = {}
        n_ct = 0
        for line in sec["UDP_MEGAFLOWS_SAMPLE"]:
            for z in re.findall(r"ct(?:\(commit)?(?:,[^)]*)?\(zone=(\d+)", line):
                zones[z] = zones.get(z, 0) + 1
            if "ct(zone" in line or "ct(commit" in line:
                n_ct += 1
        print(f"megaflow sample: {len(sec['UDP_MEGAFLOWS_SAMPLE'])} flows, "
              f"{n_ct} with ct(), zones seen: {dict(sorted(zones.items(), key=lambda kv: -kv[1]))}")
    for extra in ("CT_ZONE_MEGAFLOW_COUNT", "NFT_IPT_SIZE"):
        if extra in sec:
            print(f"{extra}: {' | '.join(sec[extra][:2])}")


if __name__ == "__main__":
    for p in sys.argv[1:]:
        analyze(p)
