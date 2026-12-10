# Order-Book Accelerator Interfaces

``` text
             +------------------------- order-book accelerator -------------------------+
 MicroBlaze  |  +----------+  [B]  +-------------+  [C]  +--------------+               |
 (AXI4-Lite  |  |  ITCH    |------>|  order hash |------>| price-level  |----+          |
  or Stream) |  |  parser  |       |  table      |       | window       |    |  [D]     |
 ----[A]---->|  +----------+       +-------------+       +--------------+    v          |
             |                      | order hand-back                     +--------+    |
             |                      +------------------------------------>| output |----+---> MicroBlaze
             |                                                            | merge  |    |
             |  config registers [E] (stock map, window bases, counters)  +--------+    |
             +----------------------------------------------------------------------------+
```

## 1. Common rules

| Item | Rule |
|---|---|
| Clock | One clock, `clk`, the 100 MHz system clock (`clk_wiz_0/clk_out1`) |
| Reset | `aresetn`, active low, synchronous |
| Handshake | Every interface is a valid/ready stream. |
| Order | Every block keeps updates in the order it received them. |
| Sequence number | The parser numbers every book message (A F E C X D U) of any stock (`seq`, 32 bits, starting at 0 after reset). The software golden log's `msg_idx` is `seq + 1`. The number travels with the message through every block, so any output can be matched to the message that caused it. |

### Parameters

| Name | Default | Meaning |
|---|---|---|
| `S` | 2 | Number of tracked stocks (IVV and SPY) |
| `SB` | 1 | Bits for a stock index, `$clog2(S)` |
| `W` | 1024 | Price levels per stock and side, in ticks |
| `WB` | 10 | Bits for a window index, `$clog2(W)` |
| `TB` | 24 | Bits for a price in ticks (one tick = $0.01, so up to $167,772.15) |
| `SETS` | 1024 | Order table sets (a power of two) |
| `WAYS` | 8 | Orders per set; the table holds `SETS * WAYS` |

## 2. [A] Message input: MicroBlaze to parser

Software sends one ITCH message at a time as 32-bit words, with the bytes in the same
order as in the replay file. Word k holds message bytes 4k to 4k+3, with the
lowest-addressed byte in bits [7:0] (little-endian). The parser assembles the big-endian ITCH fields
itself. The 2-byte length prefix from the file is not sent, and the last word is padded
with zeros.

| Signal | Width | Meaning |
|---|---|---|
| `msg_valid`, `msg_ready` | 1, 1 | Handshake |
| `msg_data` | 32 | Four message bytes |
| `msg_last` | 1 | High on the last word of a message |

In the AXI4-Lite version, writes to the `MSG_DATA` and `MSG_LAST` registers (section 6)
drive this port through a small FIFO. In the AXI4-Stream version, the stream link
(`TDATA`, `TLAST`, `TVALID`, `TREADY`) feeds the same FIFO.

### Messages the parser handles

Offsets are in bytes from the start of the message (byte 0 is the type).

| Type | Name | Length | Fields used |
|---|---|---|---|
| `A` | Add order | 36 | locate @1, order ref @11, side @19, shares @20, price @32 |
| `F` | Add order with MPID | 40 | same as `A` |
| `E` | Order executed | 31 | locate @1, order ref @11, executed shares @19 |
| `C` | Order executed with price | 36 | locate @1, order ref @11, executed shares @19 |
| `X` | Order cancel | 23 | locate @1, order ref @11, cancelled shares @19 |
| `D` | Order delete | 19 | locate @1, order ref @11 |
| `U` | Order replace | 35 | locate @1, original ref @11, new ref @19, shares @27, price @31 |

The parser accepts and drops every other message type, and it drops any message whose
stock locate is not in the stock map (section 6). A dropped book message still uses up
its `seq`. For `C`, the book changes at the order's resting price, not at the execution price.

## 3. [B] Parsed record: parser to order table

| Signal | Width | Meaning |
|---|---|---|
| `rec_valid`, `rec_ready` | 1, 1 | Handshake |
| `rec_op` | 3 | 0 add, 1 execute, 2 cancel, 3 delete, 4 replace |
| `rec_seq` | 32 | Message sequence number |
| `rec_stock` | `SB` | Stock index from the stock map |
| `rec_ref` | 64 | Order reference (the original reference for a replace) |
| `rec_new_ref` | 64 | New order reference (replace only) |
| `rec_side` | 1 | 0 buy (bid), 1 sell (ask). Add only. |
| `rec_shares` | 32 | Shares added, executed, cancelled, or the new size for a replace |
| `rec_tick` | `TB` | Price in ticks, `price / 100` (add and replace only) |
| `rec_subtick` | 1 | High if `price` is not a multiple of 100. Such orders (prices under $1) are handed back. |

ITCH prices are integers in units of $0.0001, so IVV at $691.44 is 6,914,400 and its
tick is 69,144. The parser does the divide by 100 once, so no later block needs a divider.

This record is also the input format for the "parser in software" partition. A mode bit
in `CTRL` (section 6) lets software write records straight into the order table, so
this port has a 4-word register form: word 0 `{op, side, subtick, stock}`, word 1
`seq`, words 2 and 3 the reference, then shares and tick.

## 4. [C] Level update: order table to price-level window

This is the interface between the two halves of the accelerator.

| Signal | Width | Meaning |
|---|---|---|
| `upd_valid`, `upd_ready` | 1, 1 | Handshake |
| `upd_seq` | 32 | Message sequence number |
| `upd_stock` | `SB` | Stock index |
| `upd_side` | 1 | 0 bid, 1 ask |
| `upd_tick` | `TB` | Price level, in ticks |
| `upd_delta` | 32, signed | Change in shares at that level |

How the order table produces updates:

| Message | Updates sent |
|---|---|
| Add | `+shares` at the order's price, after `-remaining` of any evicted order |
| Execute, cancel | one, `-shares` at the order's price; the order is freed at 0 shares |
| Delete | one, `-remaining` at the order's price |
| Replace | `-remaining` at the old price, then as for an add, with the same `seq` |

Each reference maps to one set of `WAYS` orders. An add to a full set evicts the set's
least recently used order: `-remaining` to the window, and an eviction record (type 4) to
software, which keeps that order from then on. On the IVV and SPY replay (9:30 to 10:00,
with the pre-market snapshot), a 1024 × 8 table evicts 0.009% of records and hands back
0.004%; without eviction, 7.5% would come back.

A record the table can't apply (a sub-tick price, or a reference it doesn't hold) goes out
as an order hand-back (type 3), with no level update.

## 5. [D] Output records: accelerator to MicroBlaze

The window's best-price events, both kinds of hand-back, and the order table's
evictions are merged into one output stream, in sequence order, so software reads a
single queue. Every record is four 32-bit words. Software reads word 0 first to learn the type.

| Word | Bits | Field |
|---|---|---|
| 0 | [31:28] | `type`: 1 best-price change, 2 window hand-back, 3 order hand-back, 4 eviction |
| 0 | [27:24] | `flags` (see below) |
| 0 | [23:0] | `tick`: the new best price (type 1), the update's price (type 2), or the evicted order's price (type 4) |
| 1 | [31:24] | `stock` index |
| 1 | [23:1] | Type 4 only: `ref[54:32]`. Zero for the other types. |
| 1 | [0] | `side`: 0 bid, 1 ask |
| 2 | [31:0] | type 1: total shares at the new best. Type 2: the update's `delta`. Type 3: unused. Type 4: remaining shares. |
| 3 | [31:0] | Types 1 to 3: `seq` of the message that caused the record. Type 4: `ref[31:0]`. |

| Flag bit | Meaning (type 1) |
|---|---|
| 24 | `price_changed`: the best price moved. Software reprices only when this is set for IVV. |
| 25 | `side_empty`: no levels left on this side inside the window |

| Flag bit | Meaning (type 3) |
|---|---|
| 24 | `replace_new`: the table already removed the old order; software adds only the new one, on side `side`. |

For a hand-back, software re-reads message `seq` from the replay buffer in DDR3 and
applies it to its own software book. A `replace_new` hand-back also needs `side`, since a
replace message has none. An eviction record carries the whole order for software to add,
inculduding the stock, side, tick, remaining shares, and the reference in 55 bits
(`ref[54:0]`). It has no room for `seq`, but it still leaves the merge in `seq` order.

The order table's port to the merge: `hb_valid`, `hb_ready`, `hb_type`, `hb_flags`,
`hb_seq`, `hb_stock`, `hb_side`, `hb_tick`, `hb_shares`, `hb_ref` (64 bits).

Window behavior:
- A best-price record (type 1) is sent when the best tick or the total size at the best
  tick changes. Size-only changes have `price_changed` clear.
- An update whose tick is outside `[base, base + W)` for its stock is sent as a window
  hand-back (type 2) and does not change the window.
- The window accepts one update per cycle. It has two pipeline stages. The first stage
  forwards the level value and adds the delta. The second stage decides the record,
  writes the level, and updates the best price.

| Signal | Width | Meaning |
|---|---|---|
| `out_valid`, `out_ready` | 1, 1 | Handshake |
| `out_data` | 32 | One record word |
| `out_last` | 1 | High on word 3 (the last word of every record) |

In the AXI4-Lite version, software reads records through `OUT_STATUS` and `OUT_DATA`.
In the AXI4-Stream version, this port maps onto the stream link back to MicroBlaze.

## 6. [E] Configuration and status registers (AXI4-Lite)

Word offsets from the accelerator's base address.

| Offset | Name | Access | Meaning |
|---|---|---|---|
| 0x00 | `CTRL` | R/W | bit 0 enable, bit 1 soft reset (self clearing), bit 2 reserved, bit 3 `direct`, bit 4 `stream` |
| 0x04 | `STATUS` | R | bit 0 input FIFO full, bit 1 output FIFO not empty, bit 2 error |
| 0x08 | `MSG_DATA` | W | Push one message word (no `last`) |
| 0x0C | `MSG_LAST` | W | Push the last word of a message |
| 0x10 | `OUT_STATUS` | R | Number of complete records waiting |
| 0x14 | `OUT_DATA` | R | Pop the next record word |
| 0x18 | `MAP_ADDR` | W | Stock map entry to write: `{index[SB-1:0], locate[15:0]}` |
| 0x1C | `MAP_CTRL` | W | bit 0 enable the entry written to `MAP_ADDR` |
| 0x20 | `BASE_ADDR` | W | Stock index for the next `BASE_TICK` write |
| 0x24 | `BASE_TICK` | W | Window base tick for that stock (same base for bids and asks) |
| 0x28 | `CNT_MSGS` | R | Messages accepted |
| 0x2C | `CNT_UPDATES` | R | Level updates applied |
| 0x30 | `CNT_EVENTS` | R | Best-price records sent |
| 0x34 | `CNT_HANDBACK` | R | Hand back and eviction records sent (types 2, 3 and 4) |
| 0x40 | `UPD_SEQ` | W | Direct mode: `seq` of the next level update |
| 0x44 | `UPD_KEY` | W | Direct mode: `{side[31], stock[30:24], tick[23:0]}` of the next level update |
| 0x48 | `UPD_DELTA` | W | Direct mode: signed `delta` |

`CTRL` bits 3 and 4 choose how data reaches the accelerator:

| `CTRL` bit | 0 | 1 |
|---|---|---|
| 3 `direct` | ITCH message words for the parser ([A]) | Level updates straight to the window ([C]) (parser and order table in software) |
| 4 `stream` | Data through the registers above, records from `OUT_DATA` | Data on the MicroBlaze stream link and records back on the stream link too |

On the stream link, a direct level update is a 3-word packet (`seq`, `key`, `delta`, with
`TLAST` on the delta), and a record is 4 words with `TLAST` on word 3. Configuration
(`CTRL`, `bases`, `stock map`) always uses AXI4 Lite.

The parser's stock map port: `map_write` (a one-cycle pulse on a `MAP_CTRL` write),
`map_index` and `map_locate` (from `MAP_ADDR`), and `map_enable` (`MAP_CTRL` bit 0).
The wrapper counts `CNT_MSGS` itself, one per message whose last word the parser takes.
The parser's `msg_count` output is not connected.
`hardware/order_book_accel.v` implements this section, `hardware/order_book_top.v` joins it
to the parser and order table, and `software/common/order_book_accel.h` is its MicroBlaze driver.

Software start-up sequence:
1. Write `CTRL` soft reset.
2. For each tracked stock, write its stock map entry. The locate codes come from the
   `R` (stock directory) messages at the start of the ITCH file.
3. Write each stock's window base, for example its opening price minus `W/2` ticks.
4. Set `CTRL` enable, plus `stream` if the stream link is used, then start sending messages.
