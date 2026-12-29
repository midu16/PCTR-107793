#!/usr/bin/env python3
"""
Dependency-free node datapath-load probe (PCTR-107793).

The signature of the OVN heavy datapath is a SINGLE CPU burning softirq
(masked_flow_lookup + conntrack + geneve all run in softirq), which standard
container CPU metrics understate. This probe measures exactly that from
/proc, no perf needed:

  * per-CPU %softirq over each sample interval  (from /proc/stat)
  * per-CPU NET_RX / NET_TX softirq rates        (from /proc/softirqs)

Run with hostPID:true so the pod sees the host /proc. Output is CSV:
  ts,cpu,pct_softirq,net_rx_rate,net_tx_rate
Look for one CPU with a large pct_softirq while others are ~0.
"""
import os
import time
import csv
import signal

INTERVAL = int(os.getenv("SAMPLE_INTERVAL", "5"))
OUT = os.getenv("OUT_FILE", "/data/tracer.csv")
_running = True
def _stop(signum, frame):
    global _running
    _running = False
signal.signal(signal.SIGTERM, _stop)
signal.signal(signal.SIGINT, _stop)


def read_cpu():
    """Return {cpu_name: [user,nice,system,idle,iowait,irq,softirq,steal,total]}."""
    out = {}
    with open("/proc/stat") as f:
        for line in f:
            if line.startswith("cpu"):
                p = line.split()
                name = p[0]
                v = list(map(int, p[1:9]))
                v.append(sum(v))
                out[name] = v
    return out


def read_softirqs():
    """Return {cpu_name: {label: value}} from /proc/softirqs.

    Keys are normalized to lowercase: /proc/softirqs spells the per-CPU
    columns "CPU0 CPU1 ..." while /proc/stat uses "cpu0 cpu1 ...", and both
    are consumed by the same loop in main().
    """
    out = {}
    with open("/proc/softirqs") as f:
        rows = [l.split() for l in f if l.strip()]
    if not rows:
        return out
    header = [h.lower() for h in rows[0]]  # CPU0 -> cpu0
    for row in rows[1:]:
        label = row[0].rstrip(":")
        vals = row[1:]
        for i, cpu in enumerate(header):
            out.setdefault(cpu, {})[label] = int(vals[i]) if i < len(vals) else 0
    return out


def main():
    os.makedirs(os.path.dirname(OUT) or ".", exist_ok=True)
    new = not os.path.exists(OUT)
    with open(OUT, "a", newline="") as f:
        w = csv.writer(f)
        if new:
            w.writerow(["ts", "cpu", "pct_softirq", "net_rx_rate", "net_tx_rate"])
        prev_cpu = read_cpu()
        prev_si = read_softirqs()
        prev_t = time.time()
        while _running:
            time.sleep(INTERVAL)
            try:
                cur_cpu = read_cpu()
                cur_si = read_softirqs()
            except (OSError, ValueError):
                continue
            now = time.time()
            dt = max(now - prev_t, 1e-6)
            ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime(now))
            for cpu, cur in cur_cpu.items():
                if cpu == "cpu" or cpu not in prev_cpu:
                    continue
                prev = prev_cpu[cpu]
                dtotal = cur[8] - prev[8]
                dsoft = cur[6] - prev[6]
                pct = (100.0 * dsoft / dtotal) if dtotal > 0 else 0.0
                rx0 = prev_si.get(cpu, {}).get("NET_RX", 0)
                rx1 = cur_si.get(cpu, {}).get("NET_RX", 0)
                tx0 = prev_si.get(cpu, {}).get("NET_TX", 0)
                tx1 = cur_si.get(cpu, {}).get("NET_TX", 0)
                rx_rate = (rx1 - rx0) / dt
                tx_rate = (tx1 - tx0) / dt
                w.writerow([ts, cpu, f"{pct:.1f}", f"{rx_rate:.0f}", f"{tx_rate:.0f}"])
            f.flush()
            prev_cpu, prev_si, prev_t = cur_cpu, cur_si, now
    print("[tracer] done", flush=True)


if __name__ == "__main__":
    main()
