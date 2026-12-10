#!/usr/bin/env python3
"""Build test vectors for itch_parser.v
"""

import argparse
import random
import struct
from pathlib import Path

from make_window_vectors import first_prices, read_messages

OP_ADD, OP_EXEC, OP_CANCEL, OP_DELETE, OP_REPLACE = range(5)
BOOK_LEN = {b"A": 36, b"F": 40, b"E": 31, b"C": 36, b"X": 23, b"D": 19, b"U": 35}
OTHER_LEN = {b"S": 12, b"R": 39, b"H": 25, b"Y": 20, b"L": 26, b"V": 35, b"W": 12, b"K": 28,
             b"J": 35, b"h": 21, b"P": 44, b"Q": 40, b"B": 19, b"I": 50, b"N": 20, b"O": 48}


def parse(m, stock, seq, TB):
    """The record the parser sends for message m, or None if it drops it."""
    t = m[:1]
    loc = struct.unpack(">H", m[1:3])[0]
    if t not in BOOK_LEN or loc not in stock:
        return None
    u32 = lambda at: struct.unpack(">I", m[at:at + 4])[0]
    ref = struct.unpack(">Q", m[11:19])[0]
    side, new_ref, shares, price = 0, 0, 0, 0
    if t in (b"A", b"F"):
        op, side, shares, price = OP_ADD, int(m[19:20] == b"S"), u32(20), u32(32)
    elif t == b"U":
        op, new_ref, shares, price = OP_REPLACE, struct.unpack(">Q", m[19:27])[0], u32(27), u32(31)
    elif t == b"D":
        op = OP_DELETE
    else:
        op, shares = (OP_CANCEL if t == b"X" else OP_EXEC), u32(19)
    tick = (price // 100) & ((1 << TB) - 1)
    return (op, seq, stock[loc], side, int(price % 100 != 0), ref, new_ref, shares, tick)


def random_messages(n, S, seed):
    """A stock map and n random messages over it."""
    rng = random.Random(seed)
    locs = rng.sample(range(1, 1 << 16), S + 20)
    mapped, unmapped = locs[:S], locs[S:]
    # write a throwaway locate to each entry first, so the test covers overwriting one
    writes = [(1, k, unmapped[k % len(unmapped)]) for k in range(S)]
    writes += [(1, k, loc) for k, loc in enumerate(mapped)]
    if S > 2:
        writes.append((0, S - 1, mapped[S - 1])) # and disabling one
        mapped = mapped[:S - 1]
    stock = {loc: k for k, loc in enumerate(mapped)}

    types = [b"A"] * 25 + [b"F"] * 5 + [b"E"] * 10 + [b"C"] * 5 + [b"X"] * 10 + [b"D"] * 10 + \
            [b"U"] * 10 + list(OTHER_LEN) * 2
    msgs = []
    for _ in range(n):
        t = rng.choice(types)
        m = bytearray(rng.getrandbits(8) for _ in range(BOOK_LEN.get(t) or OTHER_LEN[t]))
        m[0] = t[0]
        loc = rng.choice(mapped) if mapped and rng.random() < 0.7 else rng.choice(unmapped)
        m[1:3] = struct.pack(">H", loc)
        r = rng.random()
        if r < 0.7:
            price = rng.randrange(1, 1 << 24) * 100 # a whole tick
        elif r < 0.9:
            price = rng.getrandbits(32) # usually not a whole tick, sometimes past TB bits
        else:
            price = rng.randrange(0, 10000) # under $1
        if t in (b"A", b"F"):
            m[19:20] = rng.choice([b"B", b"S"])
            m[32:36] = struct.pack(">I", price)
        elif t == b"U":
            m[31:35] = struct.pack(">I", price)
        msgs.append(bytes(m))
    return writes, stock, msgs


def replay_messages(path, S):
    """The stock map for the first S stocks to add an order, and every replay message."""
    locs = list(first_prices(path))[:S]
    return [(1, k, loc) for k, loc in enumerate(locs)], {loc: k for k, loc in enumerate(locs)}, \
        read_messages(path)


def words(m):
    """The message as 32-bit words, byte 4k in bits [7:0] of word k, the last word zero-padded."""
    m = m + bytes(-len(m) % 4)
    return [struct.unpack("<I", m[i:i + 4])[0] for i in range(0, len(m), 4)]


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("replay", nargs="?", help="binary replay from extract_itch.py")
    p.add_argument("--random", type=int, default=0, metavar="N", help="use N random messages instead of a replay")
    p.add_argument("--seed", type=int, default=1, help="seed for --random")
    p.add_argument("--out-dir", default="vectors", help="folder for the output files")
    p.add_argument("--S", type=int, default=2, help="tracked stocks")
    p.add_argument("--TB", type=int, default=24, help="bits for a price in ticks")
    p.add_argument("--max-messages", type=int, default=0, help="stop after this many messages (0 is no limit)")
    a = p.parse_args()
    if bool(a.replay) == bool(a.random):
        p.error("give either a replay file or --random N")

    writes, stock, msgs = replay_messages(a.replay, a.S) if a.replay else random_messages(a.random, a.S, a.seed)

    out = Path(a.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    n_msg = n_word = n_rec = 0
    with open(out / "parser_map.hex", "w") as f_map, open(out / "parser_words.hex", "w") as f_word, \
            open(out / "parser_records.hex", "w") as f_rec:
        f_map.writelines(f"{e:02x}{k:02x}{loc:04x}\n" for e, k, loc in writes)
        seq = -1 # number of the latest book message (A F E C X D U, any stock), from 0
        for i, m in enumerate(msgs):
            if a.max_messages and i >= a.max_messages:
                break
            seq += m[:1] in BOOK_LEN
            w = words(m)
            f_word.writelines(f"{int(i == len(w) - 1):01x}{x:08x}\n" for i, x in enumerate(w))
            n_msg, n_word = n_msg + 1, n_word + len(w)
            r = parse(m, stock, seq, a.TB)
            if r:
                op, s, st, sd, sub, ref, new_ref, sh, tk = r
                f_rec.write(f"{op:02x}{s:08x}{st:02x}{sd:02x}{sub:02x}{ref:016x}{new_ref:016x}{sh:08x}{tk:06x}\n")
                n_rec += 1
    with open(out / "parser_counts.hex", "w") as f:
        f.writelines(f"{v:08x}\n" for v in (a.S, a.TB, len(writes), n_word, n_rec))
    print(f"{n_msg} messages, {n_word} words, {n_rec} records ({len(writes)} stock map writes)")


if __name__ == "__main__":
    main()
