#!/usr/bin/env python3
"""
extract_itch.py
Extracts a 1-hour window of Nasdaq TotalView-ITCH 5.0 messages for IVV and
specified active stocks, preserving binary framing (2-byte big-endian length prefix)
for direct compatibility with Charles Cooper's itch-order-book and DDR3 loading.

With --snapshot, the target stocks' books are also built from every message before
--start, and each order still live at --start is written there as one Add ('A')
message: the order's reference, side, remaining shares and price, timestamped at
--start. The replay then begins with the full book as it stood at that time.
"""

import argparse
import gzip
import struct
import sys
from pathlib import Path

# Nanoseconds since midnight helper
def hms_to_ns(hours: int, minutes: int, seconds: int = 0) -> int:
    return ((hours * 3600) + (minutes * 60) + seconds) * 1_000_000_000

# Message types relevant to building an order book
BOOK_MSG_TYPES = {b'A', b'F', b'E', b'C', b'X', b'D', b'U'}

def open_itch_file(filepath: Path):
    if filepath.suffix == '.gz':
        return gzip.open(filepath, 'rb')
    return open(filepath, 'rb')

def extract_itch(
    input_path: Path,
    output_path: Path,
    target_tickers: set[bytes],
    start_ns: int,
    end_ns: int,
    remap_locate: bool = False,
    snapshot: bool = False
):
    locate_to_ticker: dict[int, bytes] = {}
    remapped_locate: dict[int, int] = {}
    active_orders: set[int] = set()  # Tracks live 64-bit order_ref numbers

    counts = {m: 0 for m in [b'S', b'R', b'A', b'F', b'E', b'C', b'X', b'D', b'U']}
    dropped_orphans = 0
    total_written_bytes = 0

    # --snapshot: live orders before start_ns, in the order they were added
    # order_ref -> [locate, side, shares, stock (8 bytes), price]
    pre_book: dict[int, list] = {}
    snapshot_written = not snapshot
    snapshot_orders = 0

    with open_itch_file(input_path) as fin, open(output_path, 'wb') as fout:
        while True:
            len_bytes = fin.read(2)
            if not len_bytes or len(len_bytes) < 2:
                break
            msg_len = struct.unpack('>H', len_bytes)[0]
            payload = bytearray(fin.read(msg_len))
            if len(payload) < msg_len:
                break

            msg_type = bytes([payload[0]])
            stock_locate = struct.unpack('>H', payload[1:3])[0]
            timestamp_ns = int.from_bytes(payload[5:11], byteorder='big')

            # --snapshot: at the first message from start_ns on, write the book as Adds
            if not snapshot_written and timestamp_ns >= start_ns:
                for ref, (loc, side, shares, stock, price) in pre_book.items():
                    out_loc = remapped_locate[loc] if remap_locate else loc
                    msg = struct.pack('>cHH', b'A', out_loc, 0) + start_ns.to_bytes(6, 'big')
                    msg += struct.pack('>QcI8sI', ref, side, shares, stock, price)
                    fout.write(struct.pack('>H', len(msg)) + msg)
                    total_written_bytes += 2 + len(msg)
                    active_orders.add(ref)
                snapshot_orders = len(pre_book)
                counts[b'A'] += snapshot_orders
                pre_book.clear()
                snapshot_written = True
                print(f"[SNAP] {snapshot_orders:,} live orders written at the start time")

            # Stop early once we pass the end of our 1-hour window
            if timestamp_ns > end_ns:
                print(f"[INFO] Reached end of time window ({end_ns} ns). Stopping.")
                break

            # 1. Always keep System Event ('S') messages
            if msg_type == b'S':
                counts[b'S'] += 1
                fout.write(len_bytes + payload)
                total_written_bytes += 2 + msg_len
                continue

            # 2. Stock Directory ('R'): Identify stock_locate for our target tickers
            if msg_type == b'R':
                # In ITCH 5.0 'R', stock ticker is 8 ASCII bytes at offset 11..19
                ticker = bytes(payload[11:19]).strip()
                if ticker in target_tickers:
                    locate_to_ticker[stock_locate] = ticker
                    new_loc = len(remapped_locate) + 1 if remap_locate else stock_locate
                    remapped_locate[stock_locate] = new_loc
                    if remap_locate:
                        struct.pack_into('>H', payload, 1, new_loc)
                    counts[b'R'] += 1
                    fout.write(len_bytes + payload)
                    total_written_bytes += 2 + msg_len
                    print(f"[DIR] Found {ticker.decode()} -> locate={stock_locate} (mapped={new_loc})")
                continue

            # 3. Filter order book messages by target stock_locate and time window
            if msg_type in BOOK_MSG_TYPES and stock_locate in locate_to_ticker:
                if timestamp_ns < start_ns:
                    if snapshot:
                        update_pre_book(pre_book, msg_type, payload)
                    continue

                # Offset 11..19 (8 bytes) is ALWAYS order_reference_number for A, F, E, C, X, D, U
                order_ref = struct.unpack('>Q', payload[11:19])[0]

                if msg_type in (b'A', b'F'):
                    active_orders.add(order_ref)
                elif msg_type in (b'E', b'C', b'X', b'D'):
                    if order_ref not in active_orders:
                        dropped_orphans += 1
                        continue
                    if msg_type == b'D':
                        active_orders.remove(order_ref)
                elif msg_type == b'U':
                    # Replace ('U'): old_ref at [11:19], new_ref at [19:27]
                    new_order_ref = struct.unpack('>Q', payload[19:27])[0]
                    if order_ref not in active_orders:
                        dropped_orphans += 1
                        continue
                    active_orders.remove(order_ref)
                    active_orders.add(new_order_ref)

                if remap_locate:
                    struct.pack_into('>H', payload, 1, remapped_locate[stock_locate])

                counts[msg_type] += 1
                fout.write(len_bytes + payload)
                total_written_bytes += 2 + msg_len

    print("\n=== Extraction Summary ===")
    print(f"Output file:       {output_path} ({total_written_bytes / (1024*1024):.2f} MB)")
    print(f"Matched Tickers:   { {k: v.decode() for k, v in locate_to_ticker.items()} }")
    print(f"Message Counts:    { {k.decode(): v for k, v in counts.items()} }")
    print(f"Total Book Msgs:   {sum(counts[m] for m in BOOK_MSG_TYPES):,}")
    if snapshot:
        print(f"Snapshot Adds:     {snapshot_orders:,} (included in the A count)")
    print(f"Dropped Orphans:   {dropped_orphans:,} (pre-window orders)")


def update_pre_book(book: dict, msg_type: bytes, payload: bytearray):
    """Apply one book message from before the window to the --snapshot book."""
    ref = struct.unpack('>Q', payload[11:19])[0]
    if msg_type in (b'A', b'F'):
        loc = struct.unpack('>H', payload[1:3])[0]
        side = bytes(payload[19:20])
        shares = struct.unpack('>I', payload[20:24])[0]
        book[ref] = [loc, side, shares, bytes(payload[24:32]), struct.unpack('>I', payload[32:36])[0]]
        return
    order = book.get(ref)
    if order is None:
        return
    if msg_type in (b'E', b'C', b'X'):
        order[2] -= struct.unpack('>I', payload[19:23])[0]
        if order[2] <= 0:
            del book[ref]
    elif msg_type == b'D':
        del book[ref]
    elif msg_type == b'U':
        del book[ref]
        new_ref = struct.unpack('>Q', payload[19:27])[0]
        shares = struct.unpack('>I', payload[27:31])[0]
        book[new_ref] = [order[0], order[1], shares, order[3], struct.unpack('>I', payload[31:35])[0]]

if __name__ == '__main__':
    parser = argparse.ArgumentParser(description="Extract 1-hour ITCH 5.0 trace for target stocks.")
    parser.add_argument("-i", "--input", type=Path, required=True, help="Path to NASDAQ_ITCH50 (.gz or raw)")
    parser.add_argument("-o", "--output", type=Path, default=Path("itch_1hr_extracted.bin"))
    parser.add_argument("-t", "--tickers", nargs="+", default=["IVV", "AAPL", "NVDA", "SPY", "MSFT", "QQQ", "AMZN", "META"])
    parser.add_argument("--start", default="09:30:00", help="Start time HH:MM:SS (default 09:30:00)")
    parser.add_argument("--end", default="10:30:00", help="End time HH:MM:SS (default 10:30:00)")
    parser.add_argument("--remap-locate", action="store_true", help="Remap stock_locate to 1..N")
    parser.add_argument("--snapshot", action="store_true",
                        help="Start with the book at --start, written as Add messages")
    args = parser.parse_args()

    sh, sm, ss = map(int, args.start.split(":"))
    eh, em, es = map(int, args.end.split(":"))
    tickers_bytes = {t.encode('ascii') for t in args.tickers}

    extract_itch(
        args.input,
        args.output,
        tickers_bytes,
        hms_to_ns(sh, sm, ss),
        hms_to_ns(eh, em, es),
        args.remap_locate,
        args.snapshot
    )
