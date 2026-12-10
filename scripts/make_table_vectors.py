#!/usr/bin/env python3
"""Build test vectors for order_table.v and report how often it hands work back.
"""

import argparse
import random
import struct
from collections import defaultdict, namedtuple
from pathlib import Path

from make_window_vectors import first_prices, read_messages

OP_ADD, OP_EXEC, OP_CANCEL, OP_DELETE, OP_REPLACE = range(5)
T_ORDER, T_EVICT = 3, 4
F_REPLACE_NEW = 1
KEY, STOCK, SIDE, TICK, SHARES, USED = range(6) # entry fields

Rec = namedtuple("Rec", "op seq stock side subtick ref new_ref shares tick")


def parse_args():
    """Read command-line options."""
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("replay", nargs="?", help="binary replay from extract_itch.py")
    p.add_argument("--random", type=int, default=0, metavar="N", help="use N random records instead of a replay")
    p.add_argument("--seed", type=int, default=1, help="seed for --random")
    p.add_argument("--out-dir", default="vectors", help="folder for the output files")
    p.add_argument("--S", type=int, default=2, help="tracked stocks")
    p.add_argument("--sets", type=int, default=1024, help="table sets (power of two)")
    p.add_argument("--ways", type=int, default=8, help="entries per set")
    p.add_argument("--max-records", type=int, default=0, help="stop after this many records (0 is no limit)")
    p.add_argument("--no-files", action="store_true", help="only print the statistics")
    a = p.parse_args()
    if not a.replay and not a.random:
        p.error("give a replay file or --random N")
    if a.sets < 2 or a.sets & (a.sets - 1):
        p.error("--sets must be a power of two, 2 or more")
    return a


class OrderTable:
    """Model of order_table.v: sets of ways, low-bit set index, LRU eviction."""

    def __init__(self, sets, ways):
        self.ib = sets.bit_length() - 1
        self.ways = ways
        self.sets = [[None] * ways for _ in range(sets)]
        self.clock = 0 # counts table writes; an entry's USED is the clock at its last write
        self.live = self.peak = 0
        self.n = defaultdict(int)

    def set_of(self, key):
        """The reference's low ib bits."""
        return key & ((1 << self.ib) - 1)

    def write(self, ways, w, entry):
        """Write one way; None empties it."""
        self.clock += 1
        self.live += (entry is not None) - (ways[w] is not None)
        self.peak = max(self.peak, self.live)
        if entry:
            entry[USED] = self.clock
        ways[w] = entry

    def find(self, key):
        """The set and way holding key, or None."""
        ways = self.sets[self.set_of(key)]
        for w, e in enumerate(ways):
            if e and e[KEY] == key:
                return ways, w
        return None

    def apply(self, r):
        """Apply one record. Returns its level updates and hand-backs, in the order the RTL sends them."""
        upd, hb = [], []
        found = self.find(r.ref) if r.op in (OP_EXEC, OP_CANCEL, OP_DELETE, OP_REPLACE) else None

        if r.op == OP_ADD:
            self.place(r, r.ref, r.stock, r.side, 0, upd, hb)
        elif not found:
            self.n["not found" if r.op <= OP_REPLACE else "bad op"] += 1
            hb.append((T_ORDER, 0, r.seq, r.stock, r.side, r.tick, r.shares, r.ref))
        else:
            ways, w = found
            e = ways[w]
            if r.op in (OP_EXEC, OP_CANCEL):
                self.n["overfill"] += r.shares > e[SHARES]
                upd.append((r.seq, e[STOCK], e[SIDE], e[TICK], -r.shares))
                self.write(ways, w, e[:SHARES] + [e[SHARES] - r.shares, 0] if r.shares < e[SHARES] else None)
            else:
                upd.append((r.seq, e[STOCK], e[SIDE], e[TICK], -e[SHARES]))
                self.write(ways, w, None)
                if r.op == OP_REPLACE:
                    self.place(r, r.new_ref, e[STOCK], e[SIDE], F_REPLACE_NEW, upd, hb)
        return upd, hb

    def place(self, r, key, stock, side, flags, upd, hb):
        """Place a new order (an add, or the new order of a replace)."""
        if r.subtick:
            self.n["sub-tick"] += 1
            hb.append((T_ORDER, flags, r.seq, stock, side, r.tick, r.shares, key))
            return

        ways = self.sets[self.set_of(key)]
        free = [w for w, e in enumerate(ways) if e is None]
        if free:
            w = free[0]
        else:
            w = min(range(self.ways), key=lambda i: ways[i][USED])
            v = ways[w]
            self.n["evicted"] += 1
            hb.append((T_EVICT, 0, r.seq, v[STOCK], v[SIDE], v[TICK], v[SHARES], v[KEY]))
            upd.append((r.seq, v[STOCK], v[SIDE], v[TICK], -v[SHARES]))

        self.write(ways, w, [key, stock, side, r.tick, r.shares, 0])
        upd.append((r.seq, stock, side, r.tick, r.shares))


def replay_records(path, S):
    """Records the parser sends for the replay: book messages of the first S stocks to add an order."""
    stock = {loc: k for k, loc in enumerate(list(first_prices(path))[:S])}
    seq = -1 # book messages of any stock, from 0, as the parser numbers them
    for m in read_messages(path):
        t = m[:1]
        if t not in (b"A", b"F", b"E", b"C", b"X", b"D", b"U"):
            continue
        seq += 1
        loc = struct.unpack(">H", m[1:3])[0]
        if loc not in stock:
            continue

        ref = struct.unpack(">Q", m[11:19])[0]
        if t in (b"A", b"F"):
            price = struct.unpack(">I", m[32:36])[0]
            yield Rec(OP_ADD, seq, stock[loc], int(m[19:20] == b"S"), int(price % 100 != 0), ref, 0,
                      struct.unpack(">I", m[20:24])[0], price // 100)
        elif t == b"U":
            price = struct.unpack(">I", m[31:35])[0]
            yield Rec(OP_REPLACE, seq, stock[loc], 0, int(price % 100 != 0), ref, struct.unpack(">Q", m[19:27])[0],
                      struct.unpack(">I", m[27:31])[0], price // 100)
        elif t == b"D":
            yield Rec(OP_DELETE, seq, stock[loc], 0, 0, ref, 0, 0, 0)
        else:
            op = OP_CANCEL if t == b"X" else OP_EXEC
            yield Rec(op, seq, stock[loc], 0, 0, ref, 0, struct.unpack(">I", m[19:23])[0], 0)


def random_records(n, S, seed):
    """Random records over a book of a few hundred orders, with every corner case the table handles."""
    rng = random.Random(seed)
    book, keys = {}, [] # ref -> [stock, side, shares]; keys lists the refs for random choice
    next_ref = 1

    def new_ref():
        nonlocal next_ref
        next_ref += rng.randint(1, 4)
        return next_ref | (1 << 63) if rng.random() < 0.02 else next_ref # a few use the top bit, to test all 64

    def remove(ref):
        i = keys.index(ref)
        keys[i] = keys[-1]
        keys.pop()
        del book[ref]

    for seq in range(1, n + 1):
        tick, subtick = 1000 + rng.randint(0, 50), int(rng.random() < 0.02)
        x = rng.random()
        if not keys or x < (0.45 if len(keys) < 200 else 0.25):
            ref, st, sd, sh = new_ref(), rng.randrange(S), rng.randint(0, 1), rng.randint(1, 1000)
            book[ref] = [st, sd, sh]
            keys.append(ref)
            yield Rec(OP_ADD, seq, st, sd, subtick, ref, 0, sh, tick)
        elif x < 0.95:
            ref = rng.choice(keys)
            st, sd, sh = book[ref]
            if x < 0.60:
                op = rng.choice((OP_EXEC, OP_CANCEL))
                y = rng.random()
                n_sh = sh if y < 0.3 else sh + rng.randint(1, 10) if y < 0.33 else rng.randint(1, sh)
                book[ref][2] -= n_sh
                if book[ref][2] <= 0:
                    remove(ref)
                yield Rec(op, seq, st, 0, 0, ref, 0, n_sh, 0)
            elif x < 0.75:
                remove(ref)
                yield Rec(OP_DELETE, seq, st, 0, 0, ref, 0, 0, 0)
            else:
                nr, n_sh = new_ref(), rng.randint(1, 1000)
                remove(ref)
                book[nr] = [st, sd, n_sh]
                keys.append(nr)
                yield Rec(OP_REPLACE, seq, st, 0, subtick, ref, nr, n_sh, tick)
        else:
            # a reference nobody added (0 matches the key of an empty entry), or an op code the parser never sends
            op = rng.choice((OP_EXEC, OP_CANCEL, OP_DELETE, OP_REPLACE, 5, 6, 7))
            ref = 0 if rng.random() < 0.2 else rng.getrandbits(64) | 1
            yield Rec(op, seq, rng.randrange(S), 0, 0, ref, next_ref + 1, rng.randint(1, 9), tick)


def main():
    """Run the model over the records, write the vectors, and print a summary."""
    a = parse_args()
    table = OrderTable(a.sets, a.ways)
    recs = random_records(a.random, a.S, a.seed) if a.random else replay_records(a.replay, a.S)
    out = Path(a.out_dir)
    files = None
    if not a.no_files:
        out.mkdir(parents=True, exist_ok=True)
        files = [open(out / f, "w") for f in ("table_records.hex", "table_updates.hex", "table_handbacks.hex")]

    n_rec = n_upd = n_hb = 0
    for r in recs:
        if a.max_records and n_rec >= a.max_records:
            break
        upd, hb = table.apply(r)
        n_rec, n_upd, n_hb = n_rec + 1, n_upd + len(upd), n_hb + len(hb)
        if files:
            files[0].write(f"{r.op:02x}{r.seq:08x}{r.stock:02x}{r.side:02x}{r.subtick:02x}"
                           f"{r.ref:016x}{r.new_ref:016x}{r.shares:08x}{r.tick:06x}\n")
            files[1].writelines(f"{s:08x}{st:02x}{sd:02x}{tk:06x}{d & 0xffffffff:08x}\n" for s, st, sd, tk, d in upd)
            files[2].writelines(f"{t:01x}{f:01x}{s:08x}{st:02x}{sd:02x}{tk:06x}{sh:08x}{k:016x}\n"
                                for t, f, s, st, sd, tk, sh, k in hb)

    if files:
        for f in files:
            f.close()
        with open(out / "table_counts.hex", "w") as f:
            f.writelines(f"{v:08x}\n" for v in (a.sets, a.ways, n_rec, n_upd, n_hb))

    c = table.n
    order_hb = c["not found"] + c["bad op"] + c["sub-tick"]
    pct = lambda v: f"{v} ({100 * v / max(n_rec, 1):.2f}% of records)"
    print(f"table {a.sets} sets x {a.ways} ways: "
          f"{n_rec} records, {n_upd} level updates, {n_hb} hand-back records")
    print(f"  order hand-backs: {pct(order_hb)}: " + ", ".join(f"{k} {c[k]}" for k in
          ("not found", "sub-tick", "bad op")))
    print(f"  evictions: {pct(c['evicted'])}; overfills: {c['overfill']}")
    print(f"  orders in the table: peak {table.peak}, at the end {table.live}")


if __name__ == "__main__":
    main()
