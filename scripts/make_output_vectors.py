#!/usr/bin/env python3
"""Model the whole accelerator on the replay and write the output records software reads.

The parser's records (make_table_vectors.replay_records) go through the order table model,
and its level updates through the price window model (make_window_vectors.Window). The
table's hand-backs and the window's records are merged in seq order (README section 5).

Output files in --out-dir:
  out_words.bin   the output records, 32-bit little-endian words, as software reads them
  out_config.txt  S, then the locate and window base of each stock
"""

import argparse
import struct
from collections import Counter
from pathlib import Path

from make_table_vectors import OrderTable, replay_records
from make_window_vectors import Window, first_prices, read_messages

OPEN_NS = 34200 * 10**9 # 9:30:00


def parse_args():
    """Read command-line options."""
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("replay", help="binary replay from extract_itch.py")
    p.add_argument("--out-dir", default="vectors", help="folder for the output files")
    p.add_argument("--S", type=int, default=2, help="tracked stocks")
    p.add_argument("--W", type=int, default=1024, help="window levels per stock and side")
    p.add_argument("--sets", type=int, default=1024, help="table sets (power of two)")
    p.add_argument("--ways", type=int, default=8, help="entries per set")
    return p.parse_args()


def open_midpoints(path, locs):
    """Midpoint of each stock's best bid and ask at the 9:30 open (the snapshot), to center its window on."""
    orders = {} # ref -> [locate, side, price, shares]
    for m in read_messages(path):
        t = m[:1]
        if t not in (b"A", b"F", b"E", b"C", b"X", b"D", b"U"):
            continue
        if int.from_bytes(m[5:11], "big") > OPEN_NS: # the snapshot is stamped 9:30:00 exactly
            break
        ref = struct.unpack(">Q", m[11:19])[0]
        if t in (b"A", b"F"):
            orders[ref] = [struct.unpack(">H", m[1:3])[0], int(m[19:20] == b"S"),
                           struct.unpack(">I", m[32:36])[0], struct.unpack(">I", m[20:24])[0]]
        elif t in (b"E", b"C", b"X") and ref in orders:
            orders[ref][3] -= struct.unpack(">I", m[19:23])[0]
            if orders[ref][3] <= 0:
                del orders[ref]
        elif t == b"D":
            orders.pop(ref, None)
        elif t == b"U" and ref in orders:
            o = orders.pop(ref)
            orders[struct.unpack(">Q", m[19:27])[0]] = [o[0], o[1], struct.unpack(">I", m[31:35])[0],
                                                       struct.unpack(">I", m[27:31])[0]]
    mid = {}
    for loc in locs:
        bid = max(o[2] for o in orders.values() if o[0] == loc and o[1] == 0)
        ask = min(o[2] for o in orders.values() if o[0] == loc and o[1] == 1)
        mid[loc] = (bid + ask) // 2
    return mid


def words(rtype, flags, tick, stock, side, value, seq, ref=None):
    """One output record as four 32-bit words. An eviction carries ref[54:0] instead of seq."""
    if ref is None:
        return [rtype << 28 | flags << 24 | tick, stock << 24 | side, value & 0xffffffff, seq]
    assert ref < 1 << 55, f"ref {ref:#x} does not fit in 55 bits"
    return [rtype << 28 | flags << 24 | tick, stock << 24 | (ref >> 32) << 1 | side,
            value & 0xffffffff, ref & 0xffffffff]


def main():
    """Run the models over the replay and write the merged output records."""
    a = parse_args()
    locs = list(first_prices(a.replay))[: a.S]
    mid = open_midpoints(a.replay, locs)
    bases = [mid[loc] // 100 - a.W // 2 for loc in locs]
    table, win = OrderTable(a.sets, a.ways), Window(bases, a.W)
    n = Counter()

    out = Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    with open(out / "out_words.bin", "wb") as f:
        for r in replay_records(a.replay, a.S):
            upd, hb = table.apply(r)
            recs = []
            for t, fl, s, st, sd, tk, sh, ref in hb:
                recs.append(words(t, fl, tk, st, sd, sh if t == 4 else 0, s, ref if t == 4 else None))
            for s, st, sd, tk, d in upd:
                w = win.apply(st, sd, tk, d)
                if w:
                    recs.append(words(w[0], w[1], w[2], st, sd, w[3], s))
            for w in recs:
                n[w[0] >> 28] += 1
                f.write(struct.pack(f"<{len(w)}I", *w))

    with open(out / "out_config.txt", "w") as f:
        f.write(f"{a.S}\n" + "".join(f"{loc} {b}\n" for loc, b in zip(locs, bases)))

    print(f"output records: {n[1]} best-price, {n[2]} window hand-back, "
          f"{n[3]} order hand-back, {n[4]} eviction")
    print(f"stocks: " + ", ".join(f"locate {loc} base {b}" for loc, b in zip(locs, bases)))


if __name__ == "__main__":
    main()
