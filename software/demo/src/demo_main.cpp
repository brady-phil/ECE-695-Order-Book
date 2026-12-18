/* Orderbook demo. Runs the software book, the accelerator over AXI4 Lite, and the accelerator 
 * over AXI4 Stream on the ITCH image that run_replay.tcl loaded. It prints one result line per
 * mode.
 *
 * To load and start it:
 *   xsct run_replay.tcl load demo.elf <itch.bin> [design.bit]
 * ex. (from project) xsct software/orderbook/src/run_replay.tcl load software/demo/build/demo.elf
 *                         data/itch_ivv_spy_short.bin hardware/soc/soc.runs/impl_1/system_wrapper.bit
 *
 * then press a key in the UART terminal (115200 baud) to respond 
 */

#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <map>

#include "demo_expected.h"
#include "demo_rec.h"
#include "demo_software.h"
#include "order_book_accel.h"
#include "xil_cache.h"
#include "xparameters.h"
#include "xstatus.h"
#include "xtmrctr.h"

// 1 leaves the data cache off, to see how much each profile stage (key p) depends on memory.
// Only for a separate build: define DCACHE_OFF=1 in UserConfig.cmake. The demo uses 0.
#ifndef DCACHE_OFF
#define DCACHE_OFF 0
#endif

#ifndef DEMO_MEM
#define DEMO_MEM(addr) ((void *)(uintptr_t)(addr))
#endif

extern "C" char inbyte(void);

static constexpr uintptr_t OB_BASE = 0x44A00000u;
static constexpr uintptr_t CTRL_ADDR = 0x817F0000u;
static constexpr uintptr_t ITCH_BASE = 0x81800000u;
static constexpr uintptr_t LOG_BASE = 0x87800000u;
static constexpr uint32_t ITCH_MAX_BYTES = uint32_t(LOG_BASE - ITCH_BASE);
static constexpr uint32_t LOG_BYTES = 0x00800000u;
static constexpr uint32_t CTRL_MAGIC = 0x48435449u; // "ITCH", written by run_replay.tcl
static constexpr uint32_t LOG_MAGIC = 0x314F4242u; // "BBO1", read by run_replay.tcl dump

static constexpr uint32_t W_LEVELS = 1024; // price_window levels per stock and side
static constexpr uint32_t TICKER_EVERY = 1u << 16; // book messages between ticker lines
static constexpr uint32_t SEQ_RING = 4096; // recent message offsets, by seq
static constexpr uint64_t BURST_START_NS = 34249000000000ULL; // 09:30:49
static constexpr uint64_t BURST_END_NS = 34250000000000ULL; // 09:30:50 

struct ctrl_block {
  uint32_t magic;
  uint32_t length;
};

// uses the same layout as mb_main.cpp's log, so run_replay.tcl dump and bbo_log_to_csv.py can read it
struct log_header {
  uint32_t magic, status, count, stored, hash_lo, hash_hi, book_msgs, reserved;
};
struct log_record {
  uint32_t msg_idx, locate, ts_lo, ts_hi; 
  int32_t bid, ask;
};
static constexpr uint32_t LOG_CAPACITY = (LOG_BYTES - sizeof(log_header)) / sizeof(log_record);


// AXI timer 0 at 100 MHz
static constexpr uint64_t TIMER_HZ = 100000000ULL;
static XTmrCtr timer;
static uint32_t clock_last;
static uint64_t clock_total;

static bool timer_init(void)
{
  if (XTmrCtr_Initialize(&timer, XPAR_XTMRCTR_0_BASEADDR) != XST_SUCCESS) 
    return false;
  
  XTmrCtr_SetOptions(&timer, 0, XTC_AUTO_RELOAD_OPTION);
  XTmrCtr_Reset(&timer, 0);
  XTmrCtr_Start(&timer, 0);
  return true;
}

// adds the time since the last call
static uint64_t clock_poll(void)
{
  uint32_t const now = uint32_t(XTmrCtr_GetValue(&timer, 0));
  clock_total += uint32_t(now - clock_last);
  clock_last = now;
  return clock_total;
}

static void clock_start(void)
{
  clock_total =  0;
  clock_last = uint32_t(XTmrCtr_GetValue(&timer, 0));
}

// don't include the printing time in the measurement
static void clock_resume(void)
{
  clock_last = uint32_t(XTmrCtr_GetValue(&timer, 0));
}

// image helpers 
static uint32_t be16(const uint8_t *bytes) 
{
    return (uint32_t(bytes[0]) << 8) | bytes[1];
}
static uint32_t be32(const uint8_t *bytes)
{
    return (be16(bytes) << 16) | be16(bytes + 2);
}
static uint64_t be48(const uint8_t *bytes)
{
    return (uint64_t(be16(bytes)) << 32) | be32(bytes + 2);
}
static uint64_t be64(const uint8_t *bytes)
{
    return (uint64_t(be32(bytes)) << 32) | be32(bytes + 4);
}

static bool is_book_type(uint8_t type)
{
  return (type == 'A') || (type == 'F') || (type == 'E') || (type == 'C') || (type == 'X') || (type == 'D') || (type == 'U');
}

// find the locates of IVV and SPY from the stock directory messages
static bool find_locates(const uint8_t *img, uint32_t len, uint16_t locate[2])
{
  static const char *const tickers[2] = {"IVV     ", "SPY     "};
  bool found[2] = {false, false};
  for (uint32_t off = 0; off + 2 <= len && !(found[0] && found[1]);) {
    uint32_t const mlen = be16(img + off);
    const uint8_t *msg = img + off + 2;
    if (msg[0] == 'R' && mlen >= 19)
      for (int stock = 0; stock < 2; stock++)
        if (memcmp(msg + 11, tickers[stock], 8) == 0) {
          locate[stock] = uint16_t(be16(msg + 1));
          found[stock] = true;
        }
    if (is_book_type(msg[0]))
        break;
    off += 2 + mlen;
  }
  return found[0] && found[1];
}

// find the window bases for an image
static void default_bases(const uint8_t *img, uint32_t len, const uint16_t locate[2], uint32_t base[2])
{
  base[0] = base[1] = 0;
  for (uint32_t off = 0; off + 2 <= len && !(base[0] && base[1]); off += 2 + be16(img + off)) {
    const uint8_t *msg = img + off + 2;
    if (msg[0] != 'A' && msg[0] != 'F')
      continue;
    for (int stock = 0; stock < 2; stock++) {
      uint32_t const tick = be32(msg + 32) / 100;
      if (!base[stock] && be16(msg + 1) == locate[stock])
        base[stock] = tick > (W_LEVELS / 2) ? tick - (W_LEVELS / 2) : 1;
    }
  }
}

static void print_u64(uint64_t value)
{
  char buf[21];
  int pos = 20;
  buf[pos] = '\0';
  do {
    buf[--pos] = char('0' + value % 10);
    value /= 10;
  } while (value);
  printf("%s", &buf[pos]);
}

static void print_price(int32_t price)
{
  if (price == 0)
    printf("   none  ");
  else
    printf("%4ld.%04ld", (long)(price / 10000), (long)(price % 10000));
}

static void print_bbo(const char *label, const int32_t bid[2], const int32_t ask[2])
{
  printf("%sIVV ", label);
  print_price(bid[0]);
  printf(" x ");
  print_price(ask[0]);
  printf("   SPY ");
  print_price(bid[1]);
  printf(" x ");
  print_price(ask[1]);
  printf("\r\n");
}


// one mode's outcome
struct mode_run {
  const char *name;
  bool valid;
  bool hardware;
  demo_result res;
  uint64_t cycles;
  uint32_t types[5];
  uint64_t burst_cycles;
  uint32_t burst_msgs;
};


static constexpr uint64_t REF_MASK = (1ULL << 55) - 1; // an eviction has 55 reference bits

struct sw_order {
  uint8_t stock, side;
  int32_t price;
  uint32_t shares;
};

struct hw_book {
  const uint8_t *img;
  const uint16_t *locate;
  uint32_t ring[SEQ_RING]; // the image offset of each recent message
  int32_t window[2][2]; // window best price (ITCH units)
  std::map<int32_t, int64_t> outside[2][2]; //the handed back shares by price
  std::map<uint64_t, sw_order> orders; // the orders software holds
  int32_t emitted[2][2]; // last (bid, ask) added per stock
  uint32_t cur_seq;
  bool  have_seq;
  mode_run *run;
  log_header *log;
  log_record *log_recs;
  uint64_t log_hash;

  void reset(const uint8_t *image, const uint16_t loc[2], mode_run *out)
  {
    img = image;
    locate = loc;
    for (int stock = 0; stock < 2; stock++)
      for (int side = 0; side < 2; side++) {
        window[stock][side] = 0;
        outside[stock][side].clear();
        emitted[stock][side] = 0;
      }
    orders.clear();
    have_seq = false;
    cur_seq = 0;
    run = out;
    log = (log_header *)DEMO_MEM(LOG_BASE);
    log_recs = (log_record *)DEMO_MEM(LOG_BASE + sizeof(log_header));
    memset(log, 0, sizeof *log);
    log_hash = DEMO_HASH_INIT;
  }

  int32_t best(int stock, int side) const
  {
    const std::map<int32_t, int64_t> &levels = outside[stock][side];
    int32_t const win = window[stock][side];
    if (levels.empty())
      return win;
    int32_t const out = side == 0 ? levels.rbegin()->first : levels.begin()->first;
    if (win == 0)
      return out;
    return side == 0 ? (out > win ? out : win) : (out < win ? out : win);
  }

  void add_outside(int stock, int side, int32_t price, int32_t delta)
  {
    std::map<int32_t, int64_t> &levels = outside[stock][side];
    int64_t const shares = levels[price] + delta; 
    if (shares <= 0)
      levels.erase(price);
    else
      levels[price] = shares;
  }

  void add_order(uint64_t ref, int stock, int side, int32_t price, uint32_t shares)
  {
    sw_order const order = {uint8_t(stock), uint8_t(side), price, shares};
    orders[ref & REF_MASK] = order;
    add_outside(stock, side, price, int32_t(shares));
  }

  // take shares off of an order software holds
  bool reduce_order(uint64_t ref, uint32_t shares, sw_order *removed = 0)
  {
    std::map<uint64_t, sw_order>::iterator found = orders.find(ref & REF_MASK);
    if (found == orders.end())
      return false;
    sw_order &order = found->second;
    if (removed)
      *removed = order;
    if (shares > order.shares)
      shares = order.shares;
    add_outside(order.stock, order.side, order.price, -int32_t(shares));
    order.shares -= shares;
    if (order.shares == 0) 
      orders.erase(found);
    return true;
  }

  // apply the handed back message to the software levels
  void apply_handback(const ob_record &rec)
  {
    const uint8_t *msg = img + ring[rec.seq % SEQ_RING] + 2;
    switch (msg[0]) {
    case 'A':
    case 'F':
      add_order(be64(msg + 11), rec.stock, msg[19] == 'S', int32_t(be32(msg + 32)), be32(msg + 20));
      break;
    case 'E':
    case 'C':
    case 'X':
      reduce_order(be64(msg + 11), be32(msg + 19));
      break;
    case 'D':
      reduce_order(be64(msg + 11), 0xFFFFFFFFu);
      break;
    case 'U': {
      sw_order old = {uint8_t(rec.stock), uint8_t(rec.side), 0, 0};
      if (!(rec.flags & 1u) && !reduce_order(be64(msg + 11), 0xFFFFFFFFu, &old))
        break;
      add_order(be64(msg + 19), old.stock, old.side, int32_t(be32(msg + 31)), be32(msg + 27));
      break;
    }
    default:
      break;
    }
  }

  void log_change(const demo_rec &rec)
  {
    log->count++;
    if (log->stored >= LOG_CAPACITY)
      return;
    uint64_t const ts = be48(img + ring[(rec.msg_idx - 1) % SEQ_RING] + 2 + 5);
    log_record const entry = {rec.msg_idx, rec.locate, uint32_t(ts), uint32_t(ts >> 32), rec.bid, rec.ask};
    log_recs[log->stored++] = entry; 
    const unsigned char *bytes = (const unsigned char *)&entry;
    for (unsigned idx = 0; idx < sizeof entry; idx++) {
      log_hash ^= bytes[idx];
      log_hash *= 0x100000001b3ULL;
    }
  }

  // the end of a message, so add a demo_rec for each stock whose pair has changed
  void flush()
  {
    for (int stock = 0; stock < 2; stock++) {
      int32_t const bid = best(stock, 0), ask = best(stock, 1);
      if (bid == emitted[stock][0] && ask == emitted[stock][1])
        continue;
      demo_rec const rec = {cur_seq + 1, locate[stock], bid, ask};
      demo_add(run->res, rec, stock);
      log_change(rec);
      emitted[stock][0] = bid; 
      emitted[stock][1] = ask; 
    }
  }

  void on_record(const ob_record &rec)
  {
    if (rec.type < 5)
      run->types[rec.type]++;
    if (rec.type != OB_T_EVICT) {
      if (have_seq && rec.seq != cur_seq)
        flush();
      cur_seq = rec.seq;
      have_seq = true;
    }
    if (rec.stock > 1)
      return;
    
    if (rec.type == OB_T_BEST)
      window[rec.stock][rec.side] = (rec.flags & 2u) ? 0 : int32_t(rec.tick * 100u);
    else if (rec.type == OB_T_HANDBACK)
      add_outside(rec.stock, rec.side, int32_t(rec.tick * 100u), int32_t(rec.data));
    else if (rec.type == OB_T_ORDER_HB)
      apply_handback(rec);
    else if (rec.type == OB_T_EVICT)
      add_order(rec.ref, rec.stock, rec.side, int32_t(rec.tick * 100u), rec.data);
  }

  void finish(uint32_t book_msgs)
  {
    if (have_seq)
      flush();
    log->magic = LOG_MAGIC;
    log->status = 0;
    log->hash_lo = uint32_t(log_hash);
    log->hash_hi = uint32_t(log_hash >> 32);
    log->book_msgs = book_msgs;
    Xil_DCacheFlush();
  }
};

static hw_book book; 

// read every record that is waiting in the accelerator
static uint32_t drain(bool stream)
{
  ob_record rec;
  uint32_t count = 0;
  if (stream) {
    while (ob_read_record_stream(&rec)) {
      book.on_record(rec);
      count++;
    }
  } else {
    for (uint32_t waiting = ob_records_waiting(OB_BASE); waiting; waiting--) {
      ob_read_record_lite(OB_BASE, &rec);
      book.on_record(rec);
      count++;
    }
  }
  return count;
}

static void print_ticker(uint32_t book_msgs, const int32_t bid[2], const int32_t ask[2])
{
  char label[32];
  snprintf(label, sizeof label, "  %8lu  ", (unsigned long)book_msgs);
  print_bbo(label, bid, ask);
}

//send every book message of the image to the accelerator and get the results
// inject injects an error (the first add order of IVV is one cent higher), so it should cause a MISMATCH
static void run_hardware(bool stream, bool inject, const uint8_t *img, uint32_t len,
                        const uint16_t locate[2], const uint32_t base[2], mode_run &run)
{
  memset(&run, 0, sizeof run);
  run.name = inject ? "LITE+x" : (stream ? "STREAM" : "LITE");
  run.hardware = true;
  run.res.hash = DEMO_HASH_INIT;
  book.reset(img, locate, &run);
  ob_setup(OB_BASE, base, 2, OB_C_ENABLE | (stream ? OB_C_STREAM : 0u));
  ob_map_stock(OB_BASE, 0, locate[0], 1);
  ob_map_stock(OB_BASE, 1, locate[1], 1);

  uint8_t changed[64];
  bool injected = !inject, in_burst = false;
  uint64_t burst_t0 = 0;
  uint32_t sent = 0;
  clock_start();
  for (uint32_t off = 0; off + 2 <= len;) {
    uint32_t const mlen = be16(img + off);
    const uint8_t *msg = img + off + 2;
    if (is_book_type(msg[0])) {
      uint64_t const ts = be48(msg + 5);
      if (!in_burst && ts >= BURST_START_NS && ts < BURST_END_NS) {
        in_burst = true;
        burst_t0 = clock_poll();
      } else if (in_burst && ts >= BURST_END_NS) {
        in_burst = false;
        run.burst_cycles = clock_poll() - burst_t0;
      }
      if (in_burst) 
        run.burst_msgs++;

      drain(stream); // read the waiting records
      book.ring[sent % SEQ_RING] = off;
      if (!injected && msg[0] == 'A' && be16(msg + 1) == locate[0] && mlen <= sizeof changed) {
        memcpy(changed, msg, mlen);
        uint32_t const price = be32(changed + 32) + 100;
        changed[32] = uint8_t(price >> 24);
        changed[33] = uint8_t(price >> 16);
        changed[34] = uint8_t(price >> 8);
        changed[35] = uint8_t(price);
        msg = changed;
        injected = true;
      }
      if (stream)
        ob_send_msg_stream(msg, mlen);
      else
        ob_send_msg_lite(OB_BASE, msg, mlen);
      sent++;

      if ((sent & 1023u) == 0)
        clock_poll();
      if (sent % TICKER_EVERY == 0) {
        clock_poll();
        int32_t const bid[2] = {book.best(0, 0), book.best(1, 0)};
        int32_t const ask[2] = {book.best(0, 1), book.best(1, 1)};
        print_ticker(sent, bid, ask);
        clock_resume();
      }
    }
    off += 2 + mlen;
  }
  if (in_burst)
    run.burst_cycles = clock_poll() - burst_t0;

  while (ob_rd(OB_BASE, OB_CNT_MSGS) != sent)
    drain(stream);
  for (uint32_t quiet = 0; quiet < 2000;)
    quiet = drain(stream) ? 0 : quiet + 1;
  run.cycles = clock_poll();

  book.finish(sent);
  run.res.book_msgs = sent;
  run.res.status = 0;
  run.valid = true;
}

// software mode
static void software_progress(uint32_t book_msgs, const demo_result &so_far)
{
  clock_poll();
  print_ticker(book_msgs, so_far.bid, so_far.ask);
  clock_resume();
}

static void run_software_mode(const uint8_t *img, uint32_t len, const uint16_t locate[2], mode_run &run)
{
  memset(&run, 0, sizeof run); 
  run.name = "SW";
  clock_start();
  run.res = run_software(img, len, locate, software_progress);
  run.cycles = clock_poll();
  run.valid = run.res.status == 0;
}

// results
static const char *verdict(const mode_run &run, const demo_expected *expected)
{
  if (!run.valid)
    return "not available";
  if (!expected)
    return "no expected values";
  bool const same = run.res.book_msgs == expected->book_msgs && run.res.changes == expected->changes && run.res.hash == expected->hash;
  return same ? "MATCH" : "MISMATCH";
}

static void print_run(const mode_run &run, const demo_expected *expected)
{
  printf("%-7s", run.name);
  if (!run.valid) {
    printf(" not available (status %lu)\r\n", (unsigned long)run.res.status);
    return;
  }
  printf(" %8lu msgs,  %7lu changes,  hash %08lx%08lx  ", (unsigned long)run.res.book_msgs, (unsigned long)run.res.changes,
                                                        (unsigned long)(run.res.hash >> 32), (unsigned long)(uint32_t)run.res.hash);
  print_u64(run.cycles);
  uint64_t const per10 = run.res.book_msgs ? run.cycles * 10 / run.res.book_msgs : 0;
  printf(" cycles  ");
  print_u64(per10 / 10);
  printf(".%lu cyc/msg  %s\r\n", (unsigned long)(per10 % 10), verdict(run, expected));
  if (run.hardware)
    printf("        records: %lu best, %lu window hb, %lu order hb, %lu evict\r\n", (unsigned long)run.types[1],
          (unsigned long)run.types[2], (unsigned long)run.types[3], (unsigned long)run.types[4]);
  if (run.burst_msgs) {
    printf("        09:30:49 burst: %lu msgs in ", (unsigned long)run.burst_msgs);
    print_u64(run.burst_cycles);
    printf(" cycles (budget %lu cyc/msg)\r\n", (unsigned long)(TIMER_HZ / run.burst_msgs));
  }
  print_bbo("        final  ", run.res.bid, run.res.ask);
}

// software stage profile
static void profile_poll(void)
{
  clock_poll();
}

static void profile_progress(uint32_t, const demo_result &)
{
  clock_poll();
}

static void print_stage(const char *name, uint64_t cycles, uint32_t msgs, uint64_t total)
{
  uint64_t const per10 = msgs ? cycles * 10 / msgs : 0;
  uint32_t const pct10 = total ? uint32_t(cycles * 1000 / total) : 0;
  printf("PROFILE %-7s ", name);
  print_u64(cycles);
  printf(" cycles  ");
  print_u64(per10 / 10);
  printf(".%lu cyc/msg  %lu.%lu%%\r\n", (unsigned long)(per10 % 10), (unsigned long)(pct10 / 10), (unsigned long)(pct10 % 10));
}

// Times parsing alone, then parsing with the order table, then the whole software book.
// Each stage's cost is the difference from the run before. The reset is timed on its own and left out.
static void run_profile(const uint8_t *img, uint32_t len, const uint16_t locate[2], const demo_expected *expected)
{
  mode_run full;
  memset(&full, 0, sizeof full);

  printf("profiling (three passes)...\r\n");
  clock_start();
  profile_reset();
  uint64_t const reset = clock_poll();

  clock_start();
  profile_result const parse = profile_parse(img, len, profile_poll);
  uint64_t const t_parse = clock_poll();

  clock_start();
  profile_result const lookup = profile_lookup(img, len, profile_poll);
  uint64_t const t_lookup = clock_poll();
  profile_orders const lookup_orders = profile_order_table();

  clock_start();
  full.res = run_software(img, len, locate, profile_progress);
  uint64_t const t_full = clock_poll() - reset;
  full.valid = full.res.status == 0;
  profile_orders const full_orders = profile_order_table();

  uint32_t const msgs = full.res.book_msgs;
  print_stage("parse", t_parse, msgs, t_full);
  print_stage("lookup", t_lookup - t_parse, msgs, t_full);
  print_stage("levels", t_full - t_lookup, msgs, t_full);
  print_stage("total", t_full, msgs, t_full);

  bool const same = parse.book_msgs == msgs && lookup.book_msgs == msgs && lookup_orders.live == full_orders.live &&
                    lookup_orders.peak == full_orders.peak && lookup_orders.check == full_orders.check;
  printf("        %lu msgs,  software book %s,  order table %s (%lu live, %lu peak)\r\n", (unsigned long)msgs,
        verdict(full, expected), same ? "MATCH" : "MISMATCH", (unsigned long)full_orders.live, (unsigned long)full_orders.peak);
  printf("        fields %08lx %08lx,  reset ", (unsigned long)parse.fold, (unsigned long)lookup.fold);
  print_u64(reset);
  printf(" cycles (not counted)\r\n");
}

static void print_speedup(const mode_run &sw, const mode_run &hw)
{
  if (!sw.valid || !hw.valid || !hw.cycles)
    return;
  uint64_t const x10 = sw.cycles * 10 / hw.cycles; 
  printf("speedup %-6s ", hw.name);
  print_u64(x10 / 10);
  printf(".%lux over SW\r\n", (unsigned long)(x10 % 10));
}

static void print_counters(void)
{
  printf("        counters: msgs %lu  updates %lu  events %lu  handback %lu\r\n", (unsigned long)ob_rd(OB_BASE, OB_CNT_MSGS), 
        (unsigned long)ob_rd(OB_BASE, OB_CNT_UPDATES), (unsigned long)ob_rd(OB_BASE, OB_CNT_EVENTS),
        (unsigned long)ob_rd(OB_BASE, OB_CNT_HANDBACK));
}

static void compare_all(const mode_run runs[3], const demo_expected *expected)
{
  bool agree = true;
  int first = -1;
  for (int mode = 0; mode < 3; mode++) {
    if (!runs[mode].valid)
      continue;
    if (first < 0)
      first = mode;
    else if ((runs[mode].res.hash != runs[first].res.hash) || (runs[mode].res.changes != runs[first].res.changes))
      agree = false;
  }
  printf("modes that ran %s\r\n", agree ? "AGREE" : "DISAGREE");
  if (expected)
    printf("expected (%s): hash %08lx%08lx, %lu changes\r\n", expected->name, (unsigned long)(expected->hash >> 32),
          (unsigned long)(uint32_t)expected->hash, (unsigned long)expected->changes);
  print_speedup(runs[0], runs[1]);
  print_speedup(runs[0], runs[2]);
}

int main(void)
{
  Xil_ICacheInvalidate();
  Xil_ICacheEnable();
  Xil_DCacheInvalidate();
#if DCACHE_OFF
  Xil_DCacheDisable();
#else
  Xil_DCacheEnable();
#endif

  printf("\r\n - Order-book demo: software book, AXI4-Lite, and AXI4-Stream - \r\n");
#if DCACHE_OFF
  // read back from the processor's status register: bit 7 is the data cache, bit 5 the instruction cache
  uint32_t const msr = mfmsr();
  printf("CACHE TEST BUILD: data cache %s, instruction cache %s. Use key p only.\r\n", (msr & 0x80) ? "ON" : "OFF",
        (msr & 0x20) ? "ON" : "OFF");
#endif
  const ctrl_block *ctrl = (const ctrl_block *)DEMO_MEM(CTRL_ADDR);
  if (ctrl->magic != CTRL_MAGIC || ctrl->length == 0 || ctrl->length > ITCH_MAX_BYTES) {
    printf("No ITCH image. Load one with run_replay.tcl.\r\n");
    return 1;
  }
  const uint8_t *img = (const uint8_t *)DEMO_MEM(ITCH_BASE);
  uint32_t const len = ctrl->length;
  if (!timer_init()) {
    printf("AXI Timer init failed\r\n");
    return 1;
  }
  uint16_t locate[2];
  if (!find_locates(img, len, locate)) {
    printf("No R messages for IVV and SPY in the image.\r\n");
    return 1;
  }

  const demo_expected *expected = 0;
  for (unsigned idx = 0; idx < DEMO_EXPECTED_COUNT; idx++)
    if (DEMO_EXPECTED[idx].image_bytes == len)
      expected = &DEMO_EXPECTED[idx]; 
  uint32_t base[2];
  if (expected) {
    base[0] = expected->base_tick[0];
    base[1] = expected->base_tick[1];
  } else {
    default_bases(img, len, locate, base);
  }

  printf("image %lu bytes (%s), IVV locate %u base tick %lu, SPY locate %u base tick %lu\r\n", (unsigned long)len,
        expected ? expected->name : "no expected values", locate[0], (unsigned long)base[0], locate[1], (unsigned long)base[1]);

  mode_run runs[3];
  memset(runs, 0, sizeof runs);
  runs[0].name = "SW";
  runs[1].name = "LITE";
  runs[2].name = "STREAM";
  for (;;) {
    printf("\r\nmode selection: a all modes, s software, l AXI4-Lite, t AXI4-Stream, x Lite with one wrong price, p profile software, q quit\r\n");
    char const key = inbyte();
    if (key == 'q')
      break;
    if (key == 'a' || key == 's') {
      run_software_mode(img, len, locate, runs[0]);
      print_run(runs[0], expected);
    }
    if (key == 'a' || key == 'l') {
      run_hardware(false, false, img, len, locate, base, runs[1]);
      print_run(runs[1], expected);
      print_counters();
    }
    if (key == 'a' || key == 't') {
      run_hardware(true, false, img, len, locate, base, runs[2]);
      print_run(runs[2], expected);
      print_counters();
    }
    if (key == 'x') {
      mode_run wrong;
      run_hardware(false, true, img, len, locate, base, wrong);
      print_run(wrong, expected);
    }
    if (key == 'p')
      run_profile(img, len, locate, expected);
    if (key == 'a')
      compare_all(runs, expected);
  }
  printf(" - done - \r\n");
  return 0;
}

