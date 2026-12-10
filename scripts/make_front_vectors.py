#!/usr/bin/env python3
"""Build test vectors for order_front.v, the ITCH parser feeding the order table.
"""

import argparse
import random
import struct
from pathlib import Path

from make_parser_vectors import BOOK_LEN, OTHER_LEN, parse, words
from make_table_vectors import (OP_ADD, OP_CANCEL, OP_DELETE, OP_EXEC, OP_REPLACE, OrderTable, Rec,
                                random_records)


def message(r, loc, rng):
    """The ITCH message the parser turns into record r, or None if r's op has no message."""
    t = {OP_ADD: rng.choice([b"A", b"F"]), OP_EXEC: rng.choice([b"E", b"C"]), OP_CANCEL: b"X",
         OP_DELETE: b"D", OP_REPLACE: b"U"}.get(r.op)
    if t is None:
        return None
    m = bytearray(rng.getrandbits(8) for _ in range(BOOK_LEN[t]))
    m[0] = t[0]
    m[1:3] = struct.pack(">H", loc)
    m[11:19] = struct.pack(">Q", r.ref)
    price = r.tick * 100 + (rng.randint(1, 99) if r.subtick else 0)
    if r.op == OP_ADD:
        m[19:20] = b"S" if r.side else b"B"
        m[20:24] = struct.pack(">I", r.shares)
        m[32:36] = struct.pack(">I", price)
    elif r.op == OP_REPLACE:
        m[19:27] = struct.pack(">Q", r.new_ref)
        m[27:31] = struct.pack(">I", r.shares)
        m[31:35] = struct.pack(">I", price)
    elif r.op != OP_DELETE:
        m[19:23] = struct.pack(">I", r.shares)
    return bytes(m)


def other_message(rng, loc):
    """A message the parser drops: another type, any locate."""
    t = rng.choice(list(OTHER_LEN))
    m = bytearray(rng.getrandbits(8) for _ in range(OTHER_LEN[t]))
    m[0] = t[0]
    m[1:3] = struct.pack(">H", loc)
    return bytes(m)


def main():
    p = argparse.ArgumentParser(description=__doc__,
                                formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--random", type=int, required=True, metavar="N",
                   help="records in the order flow")
    p.add_argument("--seed", type=int, default=1)
    p.add_argument("--out-dir", default="vectors")
    p.add_argument("--S", type=int, default=2, help="tracked stocks")
    p.add_argument("--TB", type=int, default=24, help="bits for a price in ticks")
    p.add_argument("--sets", type=int, default=1024, help="table sets (power of two)")
    p.add_argument("--ways", type=int, default=8, help="entries per set")
    a = p.parse_args()

    rng = random.Random(a.seed + 1000)
    locs = rng.sample(range(1, 1 << 16), a.S + 10)
    mapped, unmapped = locs[:a.S], locs[a.S:]
    stock = {loc: k for k, loc in enumerate(mapped)}
    writes = [(1, k, loc) for k, loc in enumerate(mapped)]

    msgs = []
    for r in random_records(a.random, a.S, a.seed):
        if rng.random() < 0.15: # something the parser must drop
            if rng.random() < 0.5:
                msgs.append(other_message(rng, rng.choice(locs)))
            else:
                fake = Rec(rng.choice([OP_ADD, OP_EXEC, OP_DELETE]), 0, 0, 0, 0,
                           rng.getrandbits(64), 0, rng.randint(1, 100), 1000)
                msgs.append(message(fake, rng.choice(unmapped), rng))
        m = message(r, mapped[r.stock], rng)
        msgs.append(m if m else other_message(rng, mapped[r.stock])) # ops 5-7 have no message

    table = OrderTable(a.sets, a.ways)
    out = Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    n_word = n_rec = n_upd = n_hb = 0
    with open(out / "front_map.hex", "w") as f_map, \
            open(out / "front_words.hex", "w") as f_word, \
            open(out / "front_updates.hex", "w") as f_upd, \
            open(out / "front_handbacks.hex", "w") as f_hb:
        f_map.writelines(f"{e:02x}{k:02x}{loc:04x}\n" for e, k, loc in writes)
        seq = -1 # number of the latest book message (A F E C X D U, any stock), from 0
        for m in msgs:
            seq += m[:1] in BOOK_LEN
            w = words(m)
            f_word.writelines(f"{int(i == len(w) - 1):01x}{x:08x}\n" for i, x in enumerate(w))
            n_word += len(w)
            r = parse(m, stock, seq, a.TB)
            if not r:
                continue
            n_rec += 1
            upd, hb = table.apply(Rec(*r))
            n_upd, n_hb = n_upd + len(upd), n_hb + len(hb)
            f_upd.writelines(f"{s:08x}{st:02x}{sd:02x}{tk:06x}{d & 0xffffffff:08x}\n"
                             for s, st, sd, tk, d in upd)
            f_hb.writelines(f"{t:01x}{f:01x}{s:08x}{st:02x}{sd:02x}{tk:06x}{sh:08x}{k:016x}\n"
                            for t, f, s, st, sd, tk, sh, k in hb)
    with open(out / "front_counts.hex", "w") as f:
        counts = (a.S, a.TB, a.sets, a.ways, len(writes), n_word, n_upd, n_hb)
        f.writelines(f"{v:08x}\n" for v in counts)
    print(f"{len(msgs)} messages, {n_word} words, {n_rec} records, {n_upd} level updates, "
          f"{n_hb} hand-backs ({table.n['evicted']} evictions)")


if __name__ == "__main__":
    main()
