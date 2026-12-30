#!/usr/bin/env python3
"""Parse one 02-replicator capture directory into KEY=VAL metric lines.

Usage: parse-window.py --dir OUTDIR --cpu N [--require-sender]

Understands (all written by run.sh):
  node-window.txt   'oc debug' transcript with === SECTION === markers:
                    NODE_TS_START/END (ISO ts), STAT_SNAP1/2 (/proc/stat),
                    OVS_DP_SHOW_1/2 (ovs-dpctl show)
  pod-snmp.txt      lines: "<ISO-ts> <tag> Udp: InDatagrams NoPorts InErrors
                    OutDatagrams RcvbufErrors SndbufErrors InCsumErrors IgnoredMulti"
                    tags: server-t0/server-t1, sender-t0/sender-t1
  pod-top.txt       raw 'kubectl top pod' blocks ('---' separated samples)

Emits machine-readable KEY=VAL on stdout (consumed/evaled by run.sh).
Exit codes: 0 ok, 3 = missing/inconsistent input.
"""
import argparse
import os
import re
import sys
from datetime import datetime


def die(msg):
    sys.stderr.write(f"parse-window.py: {msg}\n")
    sys.exit(3)


def parse_sections(path):
    if not os.path.exists(path):
        die(f"missing {path}")
    sections, cur, buf = {}, None, []
    for line in open(path, errors="replace"):
        s = line.rstrip("\n")
        if s.startswith("=== ") and s.rstrip().endswith(" ==="):
            if cur:
                sections[cur] = buf
            cur = s.strip("= \n")
            buf = []
        elif cur:
            buf.append(s)
    if cur:
        sections[cur] = buf
    return sections


def iso_secs(a, b):
    try:
        fa = datetime.fromisoformat(a.replace("Z", "+00:00"))
        fb = datetime.fromisoformat(b.replace("Z", "+00:00"))
    except Exception:
        die(f"bad ISO timestamp: {a} / {b}")
    return (fb - fa).total_seconds()


def parse_stat(lines):
    """{cpu_idx: [user,nice,system,idle,iowait,irq,softirq,steal]}"""
    out = {}
    for l in lines:
        if not l.startswith("cpu") or l.strip() == "":
            continue
        p = l.split()
        name = p[0]
        if name == "cpu":
            continue
        try:
            idx = int(name[3:])
        except ValueError:
            continue
        out[idx] = list(map(int, p[1:9]))
    return out


def parse_dp_show(lines):
    txt = "\n".join(lines)
    d = {}
    m = re.search(r"lookups: hit:(\d+) missed:(\d+) lost:(\d+)", txt)
    if m:
        d["hit"], d["missed"], d["lost"] = map(int, m.groups())
    m = re.search(r"masks: hit:(\d+) total:(\d+) hit/pkt:([\d.]+)", txt)
    if m:
        d["mask_hit"], d["mask_total"], d["hit_per_pkt"] = (
            int(m.group(1)), int(m.group(2)), float(m.group(3)))
    m = re.search(r"cache: hit:(\d+) hit-rate:([\d.]+)%", txt)
    if m:
        d["cache_hit"], d["cache_rate"] = int(m.group(1)), float(m.group(2))
    if "hit" not in d or "missed" not in d:
        die("ovs-dpctl show output missing lookups counters")
    return d


def parse_snmp(path, require_sender):
    if not os.path.exists(path):
        die(f"missing {path}")
    recs = {}
    for line in open(path, errors="replace"):
        p = line.split(None, 2)
        if len(p) != 3 or not p[2].startswith("Udp:"):
            continue
        vals = p[2].split()[1:]          # drop the "Udp:" label
        if len(vals) < 6:
            continue
        recs[p[1]] = (p[0], [int(v) for v in vals])
    for tag in ("server-t0", "server-t1"):
        if tag not in recs:
            die(f"pod-snmp.txt missing {tag}")
    if require_sender:
        for tag in ("sender-t0", "sender-t1"):
            if tag not in recs:
                die(f"pod-snmp.txt missing {tag}")
    return recs


def parse_top(path):
    """{pod-prefix: max_milliseconds}; prefix in {sender,server}."""
    out = {"sender": [], "server": []}
    if not os.path.exists(path):
        return out
    for line in open(path, errors="replace"):
        m = re.match(r"^(pctr-(sender|server)-\S+)\s+(\d+)(m?)\s", line)
        if m:
            v = int(m.group(3))
            if m.group(4) != "m":
                v *= 1000
            out[m.group(2)].append(v)
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--dir", required=True)
    ap.add_argument("--cpu", type=int, required=True)
    ap.add_argument("--require-sender", action="store_true")
    a = ap.parse_args()

    secs = parse_sections(os.path.join(a.dir, "node-window.txt"))
    for s in ("NODE_TS_START", "STAT_SNAP1", "STAT_SNAP2",
              "OVS_DP_SHOW_1", "OVS_DP_SHOW_2", "NODE_TS_END"):
        if s not in secs or not secs[s]:
            die(f"node-window.txt missing section {s}")

    win = iso_secs(secs["NODE_TS_START"][0].split()[0],
                   secs["NODE_TS_END"][0].split()[0])
    if win < 10:
        die(f"node window implausibly short: {win}s")
    print(f"NODE_WIN_S={win:.1f}")

    # --- per-CPU /proc/stat deltas ---
    st1, st2 = parse_stat(secs["STAT_SNAP1"]), parse_stat(secs["STAT_SNAP2"])
    if a.cpu not in st1 or a.cpu not in st2:
        die(f"cpu{a.cpu} missing from /proc_stat snapshots")

    def pct(i):
        d1, d2 = st1[a.cpu], st2[a.cpu]
        dt = sum(d2) - sum(d1)
        if dt <= 0:
            die("non-positive /proc/stat delta")
        return 100.0 * (d2[i] - d1[i]) / dt

    print(f"CPU_USR_PCT={pct(0):.2f}")
    print(f"CPU_SYS_PCT={pct(2):.2f}")
    print(f"CPU_IDLE_PCT={pct(3):.2f}")
    print(f"CPU_IOWAIT_PCT={pct(4):.2f}")
    print(f"CPU_SI_PCT={pct(6):.2f}")
    print(f"CPU_BUSY_PCT={(100.0 - pct(3) - pct(4)):.2f}")

    # hottest CPU node-wide (context / counterfactual evidence)
    hot_si, hot_cpu = 0.0, -1
    for c in st1:
        if c in st2:
            d1, d2 = st1[c], st2[c]
            dt = sum(d2) - sum(d1)
            if dt > 0:
                si = 100.0 * (d2[6] - d1[6]) / dt
                if si > hot_si:
                    hot_si, hot_cpu = si, c
    print(f"MAX_SI_PCT={hot_si:.2f}")
    print(f"MAX_SI_CPU={hot_cpu}")

    # --- OVS datapath deltas ---
    d1, d2 = parse_dp_show(secs["OVS_DP_SHOW_1"]), parse_dp_show(secs["OVS_DP_SHOW_2"])
    lookups = (d2["hit"] + d2["missed"]) - (d1["hit"] + d1["missed"])
    upcalls = d2["missed"] - d1["missed"]
    print(f"LOOKUPS_S={lookups / win:.1f}")
    print(f"UPCALLS_S={upcalls / win:.1f}")
    if "hit_per_pkt" in d2:
        print(f"MASKS_HIT_PER_PKT={d2['hit_per_pkt']:.2f}")

    # --- pod-side snmp deltas ---
    recs = parse_snmp(os.path.join(a.dir, "pod-snmp.txt"), a.require_sender)

    def delta(tag, idx):
        (t0, v0), (t1, v1) = recs[tag.replace("-t1", "-t0")], recs[tag]
        w = iso_secs(t0, t1)
        if w <= 0:
            die(f"non-positive pod window for {tag}")
        return v1[idx] - v0[idx], w

    srv_in, swin = delta("server-t1", 0)     # InDatagrams (delivered)
    srv_out, _ = delta("server-t1", 3)       # OutDatagrams (replies)
    srv_rbe, _ = delta("server-t1", 4)       # RcvbufErrors (drops)
    offered = srv_in + srv_rbe
    print(f"POD_WIN_S={swin:.1f}")
    print(f"SRV_DELIVERED_S={srv_in / swin:.1f}")
    print(f"SRV_DROPPED_S={srv_rbe / swin:.1f}")
    print(f"SRV_OUT_S={srv_out / swin:.1f}")
    print(f"SRV_OFFERED_TOTAL={offered}")
    print(f"SRV_DROPS_TOTAL={srv_rbe}")
    ratio = 100.0 * srv_rbe / offered if offered > 0 else 0.0
    print(f"DROP_RATIO_PCT={ratio:.2f}")

    # --- sender metrics (red mode only) ---
    if a.require_sender:
        s_out, pwin = delta("sender-t1", 3)  # OutDatagrams
        pps = s_out / pwin
        if pps < 1000:
            die(f"sender pps implausibly low: {pps:.0f}")
        print(f"SENDER_PPS={pps:.1f}")
        print(f"LOOKUPS_PER_PKT={(lookups / win) / max(pps, 1.0):.2f}")

    # --- reported container CPU (kubectl top) ---
    top = parse_top(os.path.join(a.dir, "pod-top.txt"))
    if a.require_sender and not top["sender"]:
        die("pod-top.txt has no pctr-sender row")
    if top["sender"]:
        print(f"REPORTED_CPU_MILLI={max(top['sender'])}")
    if top["server"]:
        print(f"SERVER_REPORTED_MILLI={max(top['server'])}")


if __name__ == "__main__":
    main()
