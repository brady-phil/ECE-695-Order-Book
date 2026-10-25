"""
Replays itch_1hr_extracted.bin, builds the exact ITCH 5.0 order book,
and records every best-bid / best-ask price change to reference_best_prices.csv.
Also reports peak live orders and price window stats for hardware sizing.
"""
import struct
import sys
from collections import defaultdict

def run_golden_book(bin_path: str, csv_path: str):
    # order_ref -> [locate, side(b'B'/b'S'), price(int), shares(int)]
    orders = {}
    # locate -> {price: total_shares}
    bids = defaultdict(lambda: defaultdict(int))
    asks = defaultdict(lambda: defaultdict(int))
    # locate -> (best_bid_price, best_ask_price)
    best_bbo = defaultdict(lambda: (0, 0))

    peak_live_orders = 0
    bbo_changes = 0
    msg_idx = 0

    def get_best_bid(loc):
        b = bids[loc]
        return max(b.keys()) if b else 0

    def get_best_ask(loc):
        a = asks[loc]
        return min(a.keys()) if a else 0

    def update_level(loc, side, price, delta_shares):
        book = bids[loc] if side == b'B' else asks[loc]
        new_qty = book[price] + delta_shares
        if new_qty <= 0:
            book.pop(price, None)
        else:
            book[price] = new_qty

    with open(bin_path, 'rb') as fin, open(csv_path, 'w') as fout:
        fout.write("msg_idx,timestamp_ns,stock_locate,best_bid_price,best_ask_price\n")

        while True:
            len_bytes = fin.read(2)
            if not len_bytes or len(len_bytes) < 2:
                break
            msg_len = struct.unpack('>H', len_bytes)[0]
            payload = fin.read(msg_len)
            if len(payload) < msg_len:
                break

            msg_type = payload[0:1]
            locate = struct.unpack('>H', payload[1:3])[0]
            ts_ns = int.from_bytes(payload[5:11], 'big')
            print(f"msg_type={msg_type}")

            if msg_type in (b'A', b'F'):
                # Add Order (A: 36 bytes, F: 40 bytes)
                order_ref = struct.unpack('>Q', payload[11:19])[0]
                side = payload[19:20]
                shares = struct.unpack('>I', payload[20:24])[0]
                price = struct.unpack('>I', payload[32:36])[0]
                orders[order_ref] = [locate, side, price, shares]
                update_level(locate, side, price, shares)
                if len(orders) > peak_live_orders:
                    peak_live_orders = len(orders)

            elif msg_type in (b'E', b'C', b'X'):
                # Execute (E/C) or Cancel (X): shares at offset 19..23
                order_ref = struct.unpack('>Q', payload[11:19])[0]
                exec_shares = struct.unpack('>I', payload[19:23])[0]
                if order_ref in orders:
                    loc, side, price, rem_shares = orders[order_ref]
                    update_level(loc, side, price, -exec_shares)
                    if rem_shares <= exec_shares:
                        del orders[order_ref]
                    else:
                        orders[order_ref][3] = rem_shares - exec_shares

            elif msg_type == b'D':
                # Delete Order
                order_ref = struct.unpack('>Q', payload[11:19])[0]
                if order_ref in orders:
                    loc, side, price, rem_shares = orders.pop(order_ref)
                    update_level(loc, side, price, -rem_shares)

            elif msg_type == b'U':
                # Replace Order: old_ref[11:19], new_ref[19:27], new_shares[27:31], new_price[31:35]
                old_ref = struct.unpack('>Q', payload[11:19])[0]
                new_ref = struct.unpack('>Q', payload[19:27])[0]
                new_shares = struct.unpack('>I', payload[27:31])[0]
                new_price = struct.unpack('>I', payload[31:35])[0]
                if old_ref in orders:
                    loc, side, old_price, old_shares = orders.pop(old_ref)
                    update_level(loc, side, old_price, -old_shares)
                    orders[new_ref] = [loc, side, new_price, new_shares]
                    update_level(loc, side, new_price, new_shares)

            else:
                continue

            msg_idx += 1
            new_bbo = (get_best_bid(locate), get_best_ask(locate))
            if new_bbo != best_bbo[locate]:
                best_bbo[locate] = new_bbo
                bbo_changes += 1
                fout.write(f"{msg_idx},{ts_ns},{locate},{new_bbo[0]},{new_bbo[1]}\n")

    print(f"=== Golden Reference Complete ===")
    print(f"Processed Book Messages: {msg_idx:,}")
    print(f"Peak Concurrent Orders:  {peak_live_orders:,}")
    print(f"Total BBO Price Changes: {bbo_changes:,}")
    print(f"Saved golden trace to:   {csv_path}")

if __name__ == '__main__':
    bin_in = sys.argv[1] if len(sys.argv) > 1 else "itch_1hr_extracted.bin"
    csv_out = sys.argv[2] if len(sys.argv) > 2 else "reference_best_prices.csv"
    run_golden_book(bin_in, csv_out)
