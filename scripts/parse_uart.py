#!/usr/bin/env python3
"""Summarize the demo's UART logs (software/demo, demo_main.cpp) for the report.

  python3 scripts/parse_uart.py results/demo_snap_uart.txt results/profile_uart.txt \\
      --csv results/board_summary.csv
"""
import argparse
import csv
import re

NS_PER_CYCLE = 10

RUN_RE = re.compile(r"^(SW|LITE|STREAM|LITE\+x)\s+(\d+) msgs,\s+(\d+) changes,\s+hash ([0-9a-f]{16})"
                    r"\s+(\d+) cycles\s+[\d.]+ cyc/msg\s+(.*)$")
RECORDS_RE = re.compile(r"records: (\d+) best, (\d+) window hb, (\d+) order hb, (\d+) evict")
BURST_RE = re.compile(r"burst: (\d+) msgs in (\d+) cycles \(budget (\d+) cyc/msg\)")
IMAGE_RE = re.compile(r"^image (\d+) bytes \(([^)]*)\)")
STAGE_RE = re.compile(r"^PROFILE (parse|lookup|levels|total)\s+(\d+) cycles")
STAGE_CHECK_RE = re.compile(r"^(\d+) msgs,\s+software book (.+?),\s+order table (\w+)")


def read_logs(paths):
    """Return the mode runs found in the logs, in order, and the last profile of each image."""
    demo, profiles = [], {}
    for path in paths:
        image = "?"
        last = None
        with open(path, errors="replace") as f:
            for line in f:
                line = line.strip()
                m = IMAGE_RE.match(line)
                if m:
                    image = m.group(2) if m.group(2) != "no expected values" else m.group(1) + " bytes"
                    continue
                m = RUN_RE.match(line)
                if m:
                    last = {"source": path, "image": image, "mode": m.group(1),
                            "book_msgs": int(m.group(2)), "changes": int(m.group(3)),
                            "hash": m.group(4), "cycles": int(m.group(5)),
                            "verdict": m.group(6).strip()}
                    demo.append(last)
                    continue
                m = RECORDS_RE.search(line)
                if m and last:
                    last["records"] = [int(x) for x in m.groups()]
                    continue
                m = BURST_RE.search(line)
                if m and last:
                    last["burst_msgs"], last["burst_cycles"], last["burst_budget"] = map(int, m.groups())
                    continue
                m = STAGE_RE.match(line)
                if m:
                    if m.group(1) == "parse":
                        profiles[image] = {}
                    profiles.setdefault(image, {})[m.group(1)] = int(m.group(2))
                    continue
                m = STAGE_CHECK_RE.match(line)
                if m and image in profiles:
                    profiles[image]["msgs"] = int(m.group(1))
                    profiles[image]["checks"] = (m.group(2), m.group(3))
    return demo, {k: v for k, v in profiles.items() if "total" in v and "msgs" in v}


def ns_per_msg(cycles, msgs):
    return cycles * NS_PER_CYCLE / msgs


def print_demo(demo):
    """One table per image, using the last run of each mode."""
    images = []
    for r in demo:
        if r["image"] not in images:
            images.append(r["image"])
    rows = []
    for image in images:
        last = {}
        for r in demo:
            if r["image"] == image:
                last[r["mode"]] = r
        sw = last.get("SW")
        print(f"\n## Demo: {image}\n")
        print("| Mode | Book msgs | Changes | Hash | Check | ns/msg | Speedup over SW |")
        print("|---|---|---|---|---|---|---|")
        for mode in ("SW", "LITE", "STREAM", "LITE+x"):
            r = last.get(mode)
            if not r:
                continue
            ns = ns_per_msg(r["cycles"], r["book_msgs"])
            speedup = sw["cycles"] / r["cycles"] if sw and r is not sw else None
            r["ns_per_msg"], r["speedup"] = ns, speedup
            sp = f"{speedup:.2f}x" if speedup else "-"
            print(f"| {mode} | {r['book_msgs']:,} | {r['changes']:,} | `{r['hash']}` | {r['verdict']} "
                  f"| {ns:,.1f} | {sp} |")
            rows.append(r)
        hashes = {last[m]["hash"] for m in ("SW", "LITE", "STREAM") if m in last}
        print("\nSW, LITE and STREAM hashes " + ("agree." if len(hashes) == 1 else "DISAGREE."))
        for mode in ("LITE", "STREAM"):
            r = last.get(mode)
            if r and "records" in r:
                b, w, o, e = r["records"]
                print(f"{mode} records: {b:,} best price, {w:,} window hand-back, {o:,} order hand-back, "
                      f"{e:,} eviction")
        for mode in ("SW", "LITE", "STREAM"):
            r = last.get(mode)
            if r and r.get("burst_msgs"):
                per = r["burst_cycles"] / r["burst_msgs"]
                ok = "keeps up" if r["burst_cycles"] <= 100_000_000 else "falls behind"
                print(f"{mode} 09:30:49 burst: {r['burst_msgs']:,} msgs, {per:,.1f} cycles/msg "
                      f"(budget {r['burst_budget']:,}), {ok}")
    return rows


def print_profile(image, p, demo):
    """Stage split, and the best speedup each HW/SW partition could reach (Amdahl)."""
    total = p["total"]
    print(f"\n## Software profile: {image}\n")
    print("| Stage | cycles/msg | ns/msg | Share |\n|---|---|---|---|")
    for name, label in (("parse", "Parse"), ("lookup", "Order lookup"),
                        ("levels", "Price levels and best price"), ("total", "Total")):
        print(f"| {label} | {p[name] / p['msgs']:,.1f} | {ns_per_msg(p[name], p['msgs']):,.1f} "
              f"| {p[name] / total:.1%} |")
    book, table = p["checks"]
    print(f"\nChecks: software book {book}, order table {table}")

    print("\n| In hardware | Accelerated share | Amdahl bound |\n|---|---|---|")
    for label, left in (("Price levels", p["parse"] + p["lookup"]),
                        ("Order table + price levels", p["parse"]), ("All three stages", 0)):
        bound = f"{total / left:.2f}x" if left else "none from these stages"
        print(f"| {label} | {1 - left / total:.1%} | {bound} |")
    for mode in ("LITE", "STREAM"):
        runs = [r for r in demo if r["image"] == image and r["mode"] == mode]
        if runs:
            cyc = runs[-1]["cycles"] / runs[-1]["book_msgs"]
            print(f"\nMeasured {mode}, all three in hardware: {cyc:,.1f} cycles/msg left, "
                  f"{total / p['msgs'] / cyc:.2f}x")


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("logs", nargs="+", help="UART logs from the demo")
    ap.add_argument("--csv", help="also write the demo runs to this CSV file")
    a = ap.parse_args()

    demo, profiles = read_logs(a.logs)
    if not demo and not profiles:
        raise SystemExit("No demo results found in the logs.")
    rows = print_demo(demo)
    for image, p in profiles.items():
        print_profile(image, p, demo)

    if a.csv and rows:
        keys = ["image", "mode", "book_msgs", "changes", "hash", "verdict", "cycles", "ns_per_msg", "speedup",
                "burst_msgs", "burst_cycles"]
        with open(a.csv, "w", newline="") as f:
            w = csv.DictWriter(f, fieldnames=keys, extrasaction="ignore")
            w.writeheader()
            w.writerows(rows)
        print(f"\nWrote {a.csv}")


if __name__ == "__main__":
    main()
