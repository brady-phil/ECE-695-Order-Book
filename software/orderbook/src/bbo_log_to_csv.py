#!/usr/bin/env python3
"""
bbo_log_to_csv.py
Converts the best-price log that mb_main.cpp writes to DDR3 (dumped with
`xsct run_replay.tcl dump`) into the CSV format of record_golden_book.py,
so a board run can be diffed directly against the golden reference:

    python3 bbo_log_to_csv.py bbo_log.bin board_best_prices.csv
    cmp board_best_prices.csv reference_best_prices.csv

Log layout (little-endian 32-bit words, see mb_main.cpp / replay.h):
  header : magic 'BBO1', status, count, stored, hash_lo, hash_hi, book_msgs, reserved
  records: msg_idx, locate, ts_lo, ts_hi, bid (signed), ask (signed)   x stored
"""
import struct
import sys

LOG_MAGIC = 0x314F4242
HEADER = struct.Struct('<8I')
RECORD = struct.Struct('<4I2i')
FNV_INIT = 0xcbf29ce484222325
FNV_PRIME = 0x100000001b3


def fnv1a64(h: int, data: bytes) -> int:
    for b in data:
        h = ((h ^ b) * FNV_PRIME) & 0xFFFFFFFFFFFFFFFF
    return h


def main(log_path: str, csv_path: str) -> int:
    with open(log_path, 'rb') as f:
        blob = f.read()
    magic, status, count, stored, hash_lo, hash_hi, book_msgs, _ = HEADER.unpack_from(blob, 0)
    if magic != LOG_MAGIC:
        print(f"ERROR: bad magic 0x{magic:08X}")
        return 1
    need = HEADER.size + stored * RECORD.size
    if len(blob) < need:
        print(f"ERROR: file has {len(blob)} bytes, header says {need}")
        return 1

    h = FNV_INIT
    with open(csv_path, 'w') as out:
        out.write("msg_idx,timestamp_ns,stock_locate,best_bid_price,best_ask_price\n")
        for i in range(stored):
            off = HEADER.size + i * RECORD.size
            rec = blob[off:off + RECORD.size]
            h = fnv1a64(h, rec)
            msg_idx, locate, ts_lo, ts_hi, bid, ask = RECORD.unpack(rec)
            out.write(f"{msg_idx},{(ts_hi << 32) | ts_lo},{locate},{bid},{ask}\n")

    board_hash = (hash_hi << 32) | hash_lo
    print(f"status={status} book_msgs={book_msgs} count={count} stored={stored}")
    print(f"board hash 0x{board_hash:016x}, recomputed 0x{h:016x}")
    ok = True
    if stored != count:
        print("WARNING: log overflowed; CSV is truncated (hash check skipped)")
        ok = False
    elif h != board_hash:
        print("ERROR: hash mismatch: log corrupted or not fully flushed/dumped")
        ok = False
    print(f"Wrote {csv_path}")
    return 0 if ok and status == 0 else 1


if __name__ == '__main__':
    if len(sys.argv) != 3:
        print(__doc__)
        sys.exit(2)
    sys.exit(main(sys.argv[1], sys.argv[2]))
