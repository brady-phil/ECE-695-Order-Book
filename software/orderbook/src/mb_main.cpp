/* Bare-metal MicroBlaze ITCH order-book replay.
 *
 * Replays an ITCH image that was loaded into DDR3 over JTAG (run_replay.tcl),
 * runs it through the same replay loop that is verified on the PC
 * (itch-order-book/replay.h + host_replay.cpp), times it with the AXI Timer,
 * and writes every best bid/ask change to a log in DDR3.
 *
 * Check a run by comparing the "BBO changes" count and "BBO hash" printed over
 * UART with host_replay's output for the same image. For a row-by-row diff,
 * dump the log (run_replay.tcl dump_log) and convert it with
 * bbo_log_to_csv.py.
 *
 * Built with -DPARSE_ONLY, it times only the parsing (parse_only() below) and
 * skips the order book. The book's time per message is the full replay's time
 * minus this one.
 *
 * DDR3 map (mig_0: 0x8000_0000 - 0x87FF_FFFF, 128 MB):
 *   0x8000_0000  program, .bss (8 MB order hash table), heap, stack
 *                (lscript.ld asserts it ends below CTRL_ADDR)
 *   0x817F_0000  control block, written by run_replay.tcl: {magic, length}
 *   0x8180_0000  ITCH image (up to 96 MB)
 *   0x8780_0000  best-price log: log_header + bbo_record[] (8 MB)
 */
#include <stdint.h>
#include <stdio.h>

#include "replay.h"
#include "xil_cache.h"
#include "xparameters.h"
#include "xstatus.h"
#include "xtmrctr.h"

static constexpr uintptr_t CTRL_ADDR = 0x817F0000u;
static constexpr uintptr_t ITCH_BASE = 0x81800000u;
static constexpr uintptr_t LOG_BASE = 0x87800000u;
static constexpr uint32_t ITCH_MAX_BYTES = uint32_t(LOG_BASE - ITCH_BASE);
static constexpr uint32_t LOG_BYTES = 0x00800000u;

static constexpr uint32_t CTRL_MAGIC = 0x48435449u;  // "ITCH" (LE bytes)
static constexpr uint32_t LOG_MAGIC = 0x314F4242u;   // "BBO1" (LE bytes)

struct ctrl_block {
  uint32_t magic;
  uint32_t length;  // ITCH image size in bytes
};

struct log_header {   // 32 bytes, followed by `stored` bbo_records
  uint32_t magic;
  uint32_t status;    // replay_status
  uint32_t count;     // total best-price changes
  uint32_t stored;    // records actually written (<= capacity)
  uint32_t hash_lo;   // FNV-1a 64 over all records
  uint32_t hash_hi;
  uint32_t book_msgs;
  uint32_t reserved;
};

static constexpr uint32_t LOG_CAPACITY =
    (LOG_BYTES - sizeof(log_header)) / sizeof(bbo_record);

/* ---- timing ---------------------------------------------------------------
 * AXI Timer counter 0, set up the same way as the pricer
 * (software/pricer/src/main.c): free-running 32-bit up-counter on the 100 MHz
 * system clock (clk_wiz_0/clk_out1 in hardware/bd/system.tcl). It wraps every
 * ~43 s, so differences are taken modulo 2^32 and accumulated into 64 bits at
 * every progress callback (every 65,536 messages, far less than 43 s). */
#define TIMER_ID XPAR_XTMRCTR_0_BASEADDR /* AXI Timer base address (0x41c00000) */
static constexpr uint64_t TIMER_HZ = 100000000ULL;
static XTmrCtr timer;

static bool timer_init(void)
{
  if (XTmrCtr_Initialize(&timer, TIMER_ID) != XST_SUCCESS) return false;
  XTmrCtr_SetOptions(&timer, 0, XTC_AUTO_RELOAD_OPTION);
  XTmrCtr_Reset(&timer, 0);
  XTmrCtr_Start(&timer, 0);
  return true;
}

static inline uint32_t timer_now32(void)
{
  return uint32_t(XTmrCtr_GetValue(&timer, 0));
}

struct board_sink {
  log_header *hdr;
  bbo_record *recs;
  uint32_t stored;
  uint32_t last_tick;
  uint64_t elapsed;  // timer counts

  void accumulate_time()
  {
    uint32_t const now = timer_now32();
    elapsed += uint32_t(now - last_tick);  // modular: survives one wrap
    last_tick = now;
  }
  void on_bbo(bbo_record const &r)
  {
    if (stored < LOG_CAPACITY) recs[stored++] = r;
  }
  void on_progress(uint32_t book_msgs)
  {
    accumulate_time();
    if ((book_msgs & ((1u << 20) - 1)) == 0)  // every ~1M messages
      printf("  ... %lu M book messages\r\n", (unsigned long)(book_msgs >> 20));
  }
};

#ifdef PARSE_ONLY
/* Stage timing: walks the image and parses every book message the same way
 * replay_itch() does, but never touches the order book. */
struct parse_result {
  uint32_t total_msgs;
  uint32_t book_msgs;
  uint32_t fold;  // XOR of every parsed field, printed so the parsing can't be optimized out
};

template <class T>
static inline uint32_t low32(T x)
{
  return uint32_t(uint64_t(x));
}

template <class Sink>
static parse_result parse_only(unsigned char const *data, size_t len, Sink &sink)
{
  parse_result res = {0, 0, 0};
  size_t off = 0;
  while (off + 2 <= len) {
    size_t const mlen = (size_t(data[off]) << 8) | data[off + 1];
    if (mlen == 0 || off + 2 + mlen > len) break;
    char const *p = (char const *)data + off + 2;
    ++res.total_msgs;
    off += 2 + mlen;

    uint32_t f;
    switch (itch_t(p[0])) {
      case itch_t::ADD_ORDER:
      case itch_t::ADD_ORDER_MPID: {
        add_order_t const m = add_order_t::parse(p);
        f = low32(m.oid) ^ low32(m.price) ^ low32(m.qty) ^ m.stock_locate ^ low32(m.buy) ^
            low32(m.timestamp);
        break;
      }
      case itch_t::EXECUTE_ORDER:
      case itch_t::EXECUTE_ORDER_WITH_PRICE: {
        execute_order_t const m = execute_order_t::parse(p);
        f = low32(m.oid) ^ low32(m.qty) ^ low32(m.timestamp);
        break;
      }
      case itch_t::REDUCE_ORDER: {
        order_reduce_t const m = order_reduce_t::parse(p);
        f = low32(m.oid) ^ low32(m.qty) ^ low32(m.timestamp);
        break;
      }
      case itch_t::DELETE_ORDER: {
        order_delete_t const m = order_delete_t::parse(p);
        f = low32(m.oid) ^ low32(m.timestamp);
        break;
      }
      case itch_t::REPLACE_ORDER: {
        order_replace_t const m = order_replace_t::parse(p);
        f = low32(m.oid) ^ low32(m.new_order_id) ^ low32(m.new_qty) ^ low32(m.new_price) ^
            low32(m.timestamp);
        break;
      }
      default:
        continue;  // not a book message
    }
    res.fold ^= f;
    ++res.book_msgs;
    if ((res.book_msgs & (REPLAY_PROGRESS_INTERVAL - 1)) == 0)
      sink.on_progress(res.book_msgs);
  }
  return res;
}
#endif

// ns per message, with two decimals, in integer math. Divides by the message
// count first so nothing overflows 64 bits.
static void print_ns_per_msg(uint64_t elapsed, uint32_t msgs)
{
  if (msgs == 0) return;
  uint64_t const counts_x100 = elapsed * 100u / msgs;
  uint64_t const cns = counts_x100 * 1000000000ULL / TIMER_HZ;  // ns*100
  printf("time per message : %lu.%02lu ns\r\n", (unsigned long)(cns / 100),
         (unsigned long)(cns % 100));
}

static void print_u64(char const *label, uint64_t v)
{
  char buf[21];
  int i = 20;
  buf[i] = '\0';
  do {
    buf[--i] = char('0' + v % 10);
    v /= 10;
  } while (v);
  printf("%s%s\r\n", label, &buf[i]);
}

int main(void)
{
  // Caches were off while crt0 zeroed .bss and ran static constructors, and
  // while JTAG wrote the ITCH image, so DDR3 is authoritative: invalidate,
  // then enable.
  Xil_ICacheInvalidate();
  Xil_ICacheEnable();
  Xil_DCacheInvalidate();
  Xil_DCacheEnable();

#ifdef PARSE_ONLY
  printf("\r\n=== ITCH parse only (MicroBlaze, no order book) ===\r\n");
#else
  printf("\r\n=== ITCH order-book replay (MicroBlaze, software book) ===\r\n");
#endif

  ctrl_block const *ctrl = (ctrl_block const *)CTRL_ADDR;
  if (ctrl->magic != CTRL_MAGIC || ctrl->length == 0 ||
      ctrl->length > ITCH_MAX_BYTES) {
    printf("No ITCH image: control block at 0x%08lx is magic=0x%08lx "
           "length=%lu.\r\nLoad one with run_replay.tcl before starting.\r\n",
           (unsigned long)CTRL_ADDR, (unsigned long)ctrl->magic,
           (unsigned long)ctrl->length);
    return 1;
  }
  printf("ITCH image: %lu bytes at 0x%08lx\r\n", (unsigned long)ctrl->length,
         (unsigned long)ITCH_BASE);

  if (!timer_init()) {
    printf("AXI Timer init failed\r\n");
    return 1;
  }

  board_sink sink = {(log_header *)LOG_BASE,
                     (bbo_record *)(LOG_BASE + sizeof(log_header)), 0, 0, 0};

  sink.last_tick = timer_now32();
#ifdef PARSE_ONLY
  parse_result const pr =
      parse_only((unsigned char const *)ITCH_BASE, ctrl->length, sink);
  sink.accumulate_time();
  printf("messages         : %lu (book %lu)\r\n", (unsigned long)pr.total_msgs,
         (unsigned long)pr.book_msgs);
  printf("field fold       : %08lx\r\n", (unsigned long)pr.fold);
  print_u64("timer counts     : ", sink.elapsed);
  print_u64("timer Hz         : ", TIMER_HZ);
  print_ns_per_msg(sink.elapsed, pr.book_msgs);
  printf("=== done ===\r\n");
  return 0;
#endif
  replay_result const r =
      replay_itch((unsigned char const *)ITCH_BASE, ctrl->length, sink);
  sink.accumulate_time();

  log_header *h = sink.hdr;
  h->magic = LOG_MAGIC;
  h->status = r.status;
  h->count = r.bbo_changes;
  h->stored = sink.stored;
  h->hash_lo = uint32_t(r.hash);
  h->hash_hi = uint32_t(r.hash >> 32);
  h->book_msgs = r.book_msgs;
  h->reserved = 0;
  Xil_DCacheFlush();  // make the log visible to JTAG reads (mrd)

  printf("status           : %s", replay_status_str(r.status));
  if (r.status != REPLAY_OK)
    printf(" at byte offset %lu", (unsigned long)r.error_offset);
  printf("\r\nmessages         : %lu (book %lu)\r\n",
         (unsigned long)r.total_msgs, (unsigned long)r.book_msgs);
  printf("BBO changes      : %lu (%lu stored in log)\r\n",
         (unsigned long)r.bbo_changes, (unsigned long)sink.stored);
  printf("BBO hash (FNV64) : %08lx%08lx\r\n", (unsigned long)h->hash_hi,
         (unsigned long)h->hash_lo);
  printf("peak live orders : %lu / %lu slots\r\n",
         (unsigned long)order_book::oid_map.m_peak,
         (unsigned long)order_book::oid_map.CAPACITY);
  printf("price levels used: %lu\r\n",
         (unsigned long)order_book::s_levels.m_allocated.size());

  print_u64("timer counts     : ", sink.elapsed);
  print_u64("timer Hz         : ", TIMER_HZ);
  print_ns_per_msg(sink.elapsed, r.book_msgs);
  printf("log              : 0x%08lx (%lu bytes incl. 32-byte header)\r\n",
         (unsigned long)LOG_BASE,
         (unsigned long)(sizeof(log_header) + sink.stored * sizeof(bbo_record)));
  printf("=== done ===\r\n");
  return r.status == REPLAY_OK ? 0 : 1;
}
