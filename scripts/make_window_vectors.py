#!/usr/bin/env python3

import argparse
import heapq
import struct
from collections import defaultdict
from pathlib import Path


def parse_args():
    """Read command-line options."""
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("replay", help="binary replay from extract_itch.py")
    p.add_argument("--out-dir", default="vectors", help="folder for the output files")
    p.add_argument("--S", type=int, default=8, help="tracked stocks (window parameter S)")
    p.add_argument("--W", type=int, default=1024, help="levels per stock and side (window parameter W)")
    p.add_argument("--max-updates", type=int, default=0, help="stop after this many level updates (0 is no limit)")
    p.add_argument("--open", default="09:30:00", help="market open HH:MM:SS, the window bases and coverage start here")
    return p.parse_args()


def read_messages(path):
    """Yield each message payload (without its length prefix) from the replay file."""
    with open(path, "rb") as f:
        while True:
            head = f.read(2)
            if len(head) < 2:
                return
            n = struct.unpack(">H", head)[0]
            payload = f.read(n)
            if len(payload) < n:
                return
            yield payload


def hms_to_ns(text):
    """Convert HH:MM:SS to nanoseconds after midnight."""
    h, m, s = map(int, text.split(":"))
    return ((h * 60 + m) * 60 + s) * 10**9


def first_prices(path):
    """Stock locates in order of their first add, with that add's price."""
    first = {}
    for m in read_messages(path):
        if m[:1] in (b"A", b"F"):
            loc = struct.unpack(">H", m[1:3])[0]
            first.setdefault(loc, struct.unpack(">I", m[32:36])[0])
    return first


def level_updates(path):
    """Yield (seq, timestamp, locate, side, price, delta) for every level change.
    """
    orders = {} # order ref -> [locate, side, price, shares]
    seq = 0
    for m in read_messages(path):
        t = m[:1]
        if t not in (b"A", b"F", b"E", b"C", b"X", b"D", b"U"):
            continue
        seq += 1
        ts = int.from_bytes(m[5:11], "big")
        ref = struct.unpack(">Q", m[11:19])[0]
        if t in (b"A", b"F"):
            loc = struct.unpack(">H", m[1:3])[0]
            side = 0 if m[19:20] == b"B" else 1
            shares, price = struct.unpack(">I", m[20:24])[0], struct.unpack(">I", m[32:36])[0]
            orders[ref] = [loc, side, price, shares]
            yield seq, ts, loc, side, price, shares
        elif t in (b"E", b"C", b"X") and ref in orders:
            o, n = orders[ref], struct.unpack(">I", m[19:23])[0]
            yield seq, ts, o[0], o[1], o[2], -n
            o[3] -= n
            if o[3] <= 0:
                del orders[ref]
        elif t == b"D" and ref in orders:
            o = orders.pop(ref)
            yield seq, ts, o[0], o[1], o[2], -o[3]
        elif t == b"U" and ref in orders:
            o = orders.pop(ref)
            new_ref = struct.unpack(">Q", m[19:27])[0]
            shares, price = struct.unpack(">I", m[27:31])[0], struct.unpack(">I", m[31:35])[0]
            yield seq, ts, o[0], o[1], o[2], -o[3]
            orders[new_ref] = [o[0], o[1], price, shares]
            yield seq, ts, o[0], o[1], price, shares


class Window:
    """Reference model of price_window: levels inside [base, base + W), best tracking."""

    def __init__(self, bases, W):
        self.base, self.W = bases, W
        self.lvl = defaultdict(dict) # (stock, side) -> {index: shares}
        self.best = {} # (stock, side) -> index of the best level

    def search(self, side_lvl, sd):
        """Index of the best non-empty level of one side, or None."""
        return (min(side_lvl) if sd else max(side_lvl)) if side_lvl else None

    def apply(self, st, sd, tick, delta):
        """Apply one update. Returns the record tuple the window sends, or None."""
        i = tick - self.base[st]
        if i < 0 or i >= self.W:
            return (2, 0, tick, delta)
        
        side_lvl, old_best = self.lvl[(st, sd)], self.best.get((st, sd))
        old_size = side_lvl.get(old_best, 0)
        size_i = max(0, side_lvl.get(i, 0) + delta)
        
        if size_i:
            side_lvl[i] = size_i
        else:
            side_lvl.pop(i, None)
        
        better = old_best is None or (i < old_best if sd else i > old_best)
        
        if size_i and better:
            new_best = i
        elif i == old_best and not size_i:
            new_best = self.search(side_lvl, sd)
        else:
            new_best = old_best
        self.best[(st, sd)] = new_best
        
        return self.record(st, side_lvl, old_best, new_best, old_size)

    def record(self, st, side_lvl, old_best, new_best, old_size):
        """The best-price record for a change from old_best to new_best, or None."""
        if new_best is None:
            return None if old_best is None else (1, 0b0011, 0, 0)
        
        size = side_lvl[new_best]
        
        if new_best != old_best:
            return (1, 0b0001, self.base[st] + new_best, size)
        if size != old_size:
            return (1, 0, self.base[st] + new_best, size)
        
        return None


class FullBook:
    """Unbounded book of every level, with a heap per side for the best price."""

    def __init__(self):
        self.qty = defaultdict(dict) # (stock, side) -> {tick: shares}
        self.heap = defaultdict(list) # (stock, side) -> ticks (negated for bids)

    def apply(self, st, sd, tick, delta):
        """Apply one update to the full book."""
        side_q = self.qty[(st, sd)]
        old = side_q.get(tick, 0)
        
        if old + delta > 0:
            side_q[tick] = old + delta
            if not old:
                heapq.heappush(self.heap[(st, sd)], tick if sd else -tick)
        else:
            side_q.pop(tick, None)

    def best(self, st, sd):
        """Best tick of a side, or None if the side is empty."""
        h, side_q = self.heap[(st, sd)], self.qty[(st, sd)]
        
        while h and (h[0] if sd else -h[0]) not in side_q:
            heapq.heappop(h)
        return (h[0] if sd else -h[0]) if h else None


def agrees(book, win, st, sd):
    """True if the window's best matches the full book whenever the true best is in range."""
    true_best, wb = book.best(st, sd), win.best.get((st, sd))
    in_range = true_best is not None and 0 <= true_best - win.base[st] < win.W
    return not in_range or (wb is not None and win.base[st] + wb == true_best)


def book_at_open(path, open_ns):
    """Full book as it stands just before the first update at or after the open."""
    book = FullBook()
    for seq, ts, loc, sd, price, delta in level_updates(path):
        if ts >= open_ns:
            break
        if price % 100 == 0:
            book.apply(loc, sd, price // 100, delta)
    return book


def window_base(book, loc, first_price, W):
    """The base that centers the window on the midpoint at the open. If a side is empty, it is centered on the first add."""
    bid, ask = book.best(loc, 0), book.best(loc, 1)
    center = (bid + ask) // 2 if bid is not None and ask is not None else first_price // 100
    return center - W // 2


def open_outputs(out, bases, S, W):
    """Write the bases file, open the update and expected-record files."""
    out.mkdir(parents=True, exist_ok=True)
    with open(out / "window_bases.hex", "w") as f:
        f.writelines(f"{b:06x}\n" for b in bases + [0] * (S - len(bases)))
    return open(out / "window_updates.hex", "w"), open(out / "window_expected.hex", "w")


def write_counts(out, S, W, n_upd, n_exp):
    """Write S, W, and the line counts, which the testbench checks before it starts."""
    with open(out / "window_counts.hex", "w") as f:
        f.writelines(f"{v:08x}\n" for v in (S, W, n_upd, n_exp))


def note(st_stats, sd, tick, best, W, handback):
    """Record one update in a stock's statistics: best range, hand-backs, distance from best."""
    st_stats["upd"] += 1
    st_stats["handback"] += handback
    if best is not None:
        lo, hi = st_stats.get(sd, (best, best))
        st_stats[sd] = (min(lo, best), max(hi, best))
        st_stats["near"] += abs(tick - best) < W // 2


def replay(a, stock, win, fu, fe):
    """Send every tracked update through the model, writing updates and records as it goes."""
    book, n = FullBook(), defaultdict(int)
    stats = {k: defaultdict(int) for k in stock.values()}
    open_ns = hms_to_ns(a.open)
    for seq, ts, loc, sd, price, delta in level_updates(a.replay):
        if loc not in stock or price % 100:
            n["skipped"] += 1 # untracked stock or sub-tick price: not sent
            continue
        if a.max_updates and n["upd"] >= a.max_updates:
            print(f"stopped at {a.max_updates} updates (--max-updates)")
            break
        
        st, tick = stock[loc], price // 100
        book.apply(st, sd, tick, delta)
        fu.write(f"{seq:08x}{st:02x}{sd:02x}{tick:06x}{delta & 0xffffffff:08x}\n")
        n["upd"] += 1
        rec = win.apply(st, sd, tick, delta)
        
        if rec:
            fe.write(f"{rec[0]:01x}{rec[1]:01x}{rec[2]:06x}{st:02x}{sd:02x}{rec[3] & 0xffffffff:08x}{seq:08x}\n")
            n["exp"] += 1
            n["handback"] += rec[0] == 2
        n["disagree"] += not agrees(book, win, st, sd)
        if ts >= open_ns:
            note(stats[st], sd, tick, book.best(st, sd), a.W, bool(rec) and rec[0] == 2)
    return n, stats


def print_stock(st, loc, base, s, W):
    """Print one stock's window coverage."""
    bid, ask = s.get(0, (0, 0)), s.get(1, (0, 0))
    u = max(s["upd"], 1)
    print(f"  stock {st} (locate {loc}): window {base}..{base + W - 1}, best bid {bid[0]}..{bid[1]}, best ask {ask[0]}..{ask[1]}")
    print(f"      {s['upd']} updates, {100 * s['handback'] / u:.1f}% handed back, {100 * s['near'] / u:.1f}% within W/2 of the best price")


def main():
    """Build the vectors, cross-check against the full book, and print a summary."""
    a = parse_args()
    first = first_prices(a.replay)
    locs = list(first)[: a.S]
    stock = {loc: k for k, loc in enumerate(locs)}
    book = book_at_open(a.replay, hms_to_ns(a.open))
    bases = [window_base(book, loc, first[loc], a.W) for loc in locs]
    out = Path(a.out_dir)
    fu, fe = open_outputs(out, bases, a.S, a.W)
    
    with fu, fe:
        n, stats = replay(a, stock, Window(bases, a.W), fu, fe)
    
    write_counts(out, a.S, a.W, n["upd"], n["exp"])
    print(f"{n['upd']} level updates, {n['exp']} expected records, {n['skipped']} skipped")
    print(f"hand-backs: {n['handback']}; disagreements with full book: {n['disagree']}")
    print(f"coverage from {a.open} on (window centered on the midpoint at {a.open}):")
    
    for loc in locs:
        print_stock(stock[loc], loc, bases[stock[loc]], stats[stock[loc]], a.W)


if __name__ == "__main__":
    main()
