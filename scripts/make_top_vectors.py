#!/usr/bin/env python3
"""Build the expected output records of order_book_top from the order_front vectors."""

import argparse
from pathlib import Path

from make_window_vectors import Window


def read_hex(path):
    """Read every line of the hex vector file as an integer."""
    return [int(line, 16) for line in Path(path).read_text().split()]


def parse_args():
    """Read the command line options."""
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--vec-dir", default="vectors", help="folder with the front_*.hex files")
    parser.add_argument("--W", type=int, default=1024, help="window levels per stock and side")
    parser.add_argument("--bases", default="600,1010", help="window base tick per stock (comma separated)")
    return parser.parse_args()


def window_records(updates, win):
    """Get (seq, words) for each record the window sends."""
    out = []
    for line in updates:
        seq = line >> 72
        st = (line >> 64) & 0xFF 
        sd =(line >> 56) & 0xFF
        tick = (line >> 32) & 0xFFFFFF
        delta = line & 0xFFFFFFFF
        rec = win.apply(st, sd, tick, delta - (1 << 32) if delta >> 31 else delta)
        if rec: 
            rtype, flags, rtick, data = rec
            out.append((seq, [rtype << 28 | flags << 24 | rtick, st << 24 | sd, data & 0xFFFFFFFF, seq]))
    return out 


def handback_records(handbacks):
    """Get (seq, words) for each order hand-back or eviction"""
    out = []
    for line in handbacks:
        ref = line & (2**64 - 1)
        shares = (line >> 64) & 0xFFFFFFFF
        tick = (line >> 96) & 0xFFFFFF
        sd = (line >> 120) & 0xFF
        st = (line >> 128) & 0xFF
        seq =(line >> 136) & 0xFFFFFFFF
        rtype = (line >> 172) & 0xF 
        flags = (line >> 168) & 0xF
        evict = rtype == 4
        out.append((seq, [rtype << 28 | flags << 24 | tick, st << 24 | ((ref >> 32) & 0x7FFFFF if evict else 0) << 1 | sd,
                          shares, ref & 0xFFFFFFFF if evict else seq]))
    return out


def merge(win_recs, hb_recs):
    """Merge the record lists in seq order, window records are first within a seq."""
    out = []
    win_idx = 0
    for seq, words in hb_recs:
        while win_idx < len(win_recs) and win_recs[win_idx][0] <= seq:
            out.append(win_recs[win_idx][1])
            win_idx += 1
        out.append(words) 
    return out + [words for _, words in win_recs[win_idx:]]


def main():
    """Write top_bases.hex, top_expected.hex, and top_counts.hex next to the front vectors."""
    args = parse_args()
    vec = Path(args.vec_dir)
    n_stocks = read_hex(vec / "front_counts.hex")[0]
    bases = [int(base) for base in args.bases.split(",")][:n_stocks]
    if len(bases) != n_stocks:
        raise SystemExit(f"--bases needs {n_stocks} values")
    win = Window(bases, args.W)
    win_recs = window_records(read_hex(vec / "front_updates.hex"), win)
    hb_recs = handback_records(read_hex(vec / "front_handbacks.hex"))
    records = merge(win_recs, hb_recs)
    (vec / "top_bases.hex").write_text("".join(f"{base:06x}\n" for base in bases))
    (vec / "top_expected.hex").write_text("".join("".join(f"{word:08x}" for word in rec) + "\n" for rec in records))
    (vec / "top_counts.hex").write_text(f"{args.W:08x}\n{len(records):08x}\n")
    n_type = [sum(rec[0] >> 28 == rec_type for rec in records) for rec_type in range(1, 5)]
    print(f"{len(records)} records: {n_type[0]} best price, {n_type[1]} window hand-backs, "
          f"{n_type[2]} order hand-backs, {n_type[3]} evictions")


if __name__ == "__main__":
    main()
