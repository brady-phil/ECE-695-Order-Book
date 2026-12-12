#pragma once
/* Software side of the order-book accelerator. The best price of a side is the
 * better of the window's best and the software book's best.
 *
 *   type 1  best-price change inside the hardware window
 *   type 2  window hand-back: a level update outside the window
 *   type 3  order hand-back: a message the order table could not apply
 *   type 4  eviction: an order the table dropped; software keeps it from now on
 *  
 */

#include <stddef.h>
#include <stdint.h>
#include <map>
#include <unordered_map>
#include "bbo.h"
#include "itch.h"

static constexpr unsigned HB_MAX_STOCKS = 8;
static constexpr uint32_t HB_REPLACE_NEW = 1;  // type 3 flag: add only the new order

static constexpr unsigned HB_RECORD_WORDS = 4;

struct hb_counts {
  uint32_t records[5];  // by type, [0] counts unknown types
  uint32_t unknown_ref; // type 3 for an order software does not hold
  uint32_t bbo_changes;
  uint64_t hash;        // FNV-1a 64 over all bbo_records, as replay_result.hash
};

template <class Sink>
class handback_book
{
 public:
  // locates: ITCH stock locate of each stock index, as written to the stock map
  handback_book(unsigned char const *image, size_t len, uint16_t const *locates,
                unsigned n_stocks, Sink &sink)
      : m_image(image), m_len(len), m_n_stocks(n_stocks), m_sink(sink)
  {
    for (unsigned s = 0; s < n_stocks; ++s) m_locate[s] = locates[s];
    m_counts = hb_counts{{0, 0, 0, 0, 0}, 0, 0, FNV1A64_INIT};
  }

  // One whole record: HB_RECORD_WORDS words
  void on_record(uint32_t const *w)
  {
    uint32_t const type = w[0] >> 28;
    uint32_t const flags = (w[0] >> 24) & 0xF;
    int32_t const price = int32_t(w[0] & 0xFFFFFF) * 100;  // ticks to ITCH price
    unsigned const stock = w[1] >> 24;
    unsigned const side = w[1] & 1;

    if (type != 4) {
      uint32_t const seq = w[3];
      if (m_have_seq && seq != m_seq) end_message();
      m_seq = seq;
      m_have_seq = true;
    }

    if (type == 0 || type > 4 || stock >= m_n_stocks) {
      ++m_counts.records[0];
      return;
    }
    ++m_counts.records[type];
    if (type == 1) {
      m_hw_best[stock][side] = (flags & 2) ? 0 : price;  // flag 25: side empty
    } else if (type == 2) {
      add_level(stock, side, price, int32_t(w[2]));
    } else if (type == 3) {
      apply_message(stock, side, flags);
    } else {
      uint64_t const ref = (uint64_t((w[1] >> 1) & 0x7FFFFF) << 32) | w[3];  // ref[54:0]
      add_order(ref, stock, side, price, w[2]);
    }
  }

  // Call after the last record
  void finish()
  {
    if (m_have_seq) end_message();
    m_have_seq = false;
  }

  hb_counts const &counts() const { return m_counts; }
  size_t orders_held() const { return m_orders.size(); }

 private:
  struct order {
    uint8_t stock, side;
    int32_t price;
    uint32_t shares;
  };
  typedef std::map<int32_t, int64_t> levels_t;  // price -> shares

  unsigned char const *m_image;
  size_t m_len;
  size_t m_off = 0;        // cursor: offset of the next message to read
  uint32_t m_next_seq = 0; // seq of the next book message at or after m_off
  char const *m_msg = nullptr;
  uint32_t m_msg_seq = 0;

  unsigned m_n_stocks;
  uint16_t m_locate[HB_MAX_STOCKS];
  Sink &m_sink;
  hb_counts m_counts;

  bool m_have_seq = false;
  uint32_t m_seq = 0;
  int32_t m_hw_best[HB_MAX_STOCKS][2] = {};  // window best, ITCH price, 0 if none
  int32_t m_logged[HB_MAX_STOCKS][2] = {};   // last best logged
  levels_t m_levels[HB_MAX_STOCKS][2];
  std::unordered_map<uint64_t, order> m_orders;

  static bool is_book(char t)
  {
    return t == 'A' || t == 'F' || t == 'E' || t == 'C' || t == 'X' || t == 'D' ||
           t == 'U';
  }

  // Message number seq (book messages only, from 0). seq never goes backward.
  char const *message(uint32_t seq)
  {
    if (m_msg && m_msg_seq == seq) return m_msg;
    while (m_off + 2 <= m_len) {
      size_t const n = (size_t(m_image[m_off]) << 8) | m_image[m_off + 1];
      char const *p = (char const *)m_image + m_off + 2;
      m_off += 2 + n;
      if (!is_book(p[0])) continue;
      if (m_next_seq++ == seq) {
        m_msg = p;
        m_msg_seq = seq;
        return p;
      }
    }
    return nullptr;
  }

  void add_level(unsigned stock, unsigned side, int32_t price, int64_t delta)
  {
    levels_t &lv = m_levels[stock][side];
    int64_t const shares = lv[price] + delta;
    if (shares > 0)
      lv[price] = shares;
    else
      lv.erase(price);
  }

  void add_order(uint64_t ref, unsigned stock, unsigned side, int32_t price,
                 uint32_t shares)
  {
    m_orders[ref] = order{uint8_t(stock), uint8_t(side), price, shares};
    add_level(stock, side, price, shares);
  }

  // Take shares off an order; remove it at 0. Returns false if software doesn't hold it.
  bool reduce_order(uint64_t ref, uint32_t shares)
  {
    auto it = m_orders.find(ref);
    if (it == m_orders.end()) return false;
    order &o = it->second;
    if (shares > o.shares) shares = o.shares;
    add_level(o.stock, o.side, o.price, -int64_t(shares));
    o.shares -= shares;
    if (o.shares == 0) m_orders.erase(it);
    return true;
  }

  // Type 3: apply message seq to the software book
  void apply_message(unsigned stock, unsigned side, uint32_t flags)
  {
    char const *p = message(m_seq);
    if (!p) {
      ++m_counts.unknown_ref;
      return;
    }
    uint64_t const ref = read_eight(p + 11);
    bool ok = true;
    switch (p[0]) {
      case 'A':
      case 'F':
        add_order(ref, stock, p[19] == 'S', int32_t(read_four(p + 32)),
                  read_four(p + 20));
        break;
      case 'E':
      case 'C':
      case 'X':
        ok = reduce_order(ref, read_four(p + 19));
        break;
      case 'D':
        ok = reduce_order(ref, UINT32_MAX);
        break;
      case 'U': {
        uint64_t const new_ref = read_eight(p + 19);
        uint32_t const shares = read_four(p + 27);
        int32_t const price = int32_t(read_four(p + 31));
        if (flags & HB_REPLACE_NEW) {  // the table already removed the old order
          add_order(new_ref, stock, side, price, shares);
          break;
        }
        auto it = m_orders.find(ref);
        if (it == m_orders.end()) {
          ok = false;
          break;
        }
        unsigned const old_side = it->second.side;
        reduce_order(ref, UINT32_MAX);
        add_order(new_ref, stock, old_side, price, shares);
        break;
      }
      default:
        ok = false;
        break;
    }
    if (!ok) ++m_counts.unknown_ref;
  }

  // Best of one side: the better of the window's and the software book's
  int32_t best(unsigned stock, unsigned side) const
  {
    int32_t const hw = m_hw_best[stock][side];
    levels_t const &lv = m_levels[stock][side];
    if (lv.empty()) return hw;
    int32_t const sw = side ? lv.begin()->first : lv.rbegin()->first;
    if (hw == 0) return sw;
    if (side) return sw < hw ? sw : hw;
    return sw > hw ? sw : hw;
  }

  // All records of message m_seq are in: log each stock whose best changed
  void end_message()
  {
    for (unsigned s = 0; s < m_n_stocks; ++s) {
      int32_t const bid = best(s, 0);
      int32_t const ask = best(s, 1);
      if (bid == m_logged[s][0] && ask == m_logged[s][1]) continue;
      m_logged[s][0] = bid;
      m_logged[s][1] = ask;
      char const *p = message(m_seq);
      uint64_t const ts = p ? read_six(p + 5) : 0;
      bbo_record const r = {m_seq + 1, m_locate[s], uint32_t(ts), uint32_t(ts >> 32),
                            bid, ask};
      ++m_counts.bbo_changes;
      m_counts.hash = fnv1a64(m_counts.hash, &r, sizeof r);
      m_sink.on_bbo(r);
    }
  }
};
