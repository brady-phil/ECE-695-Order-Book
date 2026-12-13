#include "demo_software.h"
#include "replay.h"

// Turns the replay's best price changes into demo_recs for the two tracked stocks
struct demo_sink {
  demo_result res;
  const uint16_t *locate;
  demo_progress_fn progress;

  void on_bbo(const bbo_record &r)
  {
    int stock;
    if (r.locate == locate[0])
      stock = 0;
    else if (r.locate == locate[1])
      stock = 1;
    else
      return;
    demo_rec rec = {r.msg_idx, r.locate, r.bid, r.ask};
    demo_add(res, rec, stock);
  }

  void on_progress(uint32_t book_msgs)
  {
    res.book_msgs = book_msgs;
    if (progress)
      progress(book_msgs, res);
  }
};

demo_result run_software(const unsigned char *image, size_t len, const uint16_t locate[2], demo_progress_fn progress)
{
  order_book::reset();

  demo_sink sink;
  sink.res.status = 0;
  sink.res.book_msgs = 0;
  sink.res.changes = 0;
  sink.res.hash = DEMO_HASH_INIT;
  for (int i = 0; i < 2; i++) {
    sink.res.bid[i] = 0;
    sink.res.ask[i] = 0;
  }
  sink.locate = locate;
  sink.progress = progress;

  replay_result r = replay_itch(image, len, sink);
  sink.res.status = r.status;
  sink.res.book_msgs = r.book_msgs;
  return sink.res;
}

template <class T>
static inline uint32_t low32(T x)
{
  return uint32_t(uint64_t(x));
}

// replay_itch without the price levels, and without the order table unless LOOKUP is set.
// The order table calls are the ones replay_itch and order_book make for each message.
template <bool LOOKUP>
static profile_result profile_walk(const unsigned char *image, size_t len, profile_poll_fn poll)
{
  oid_hashtable<order_t> &table = order_book::oid_map;
  profile_result res = {0, 0};
  size_t off = 0;

  while (off + 2 <= len) {
    size_t const mlen = (size_t(image[off]) << 8) | image[off + 1];
    if (mlen == 0 || off + 2 + mlen > len)
      break;
    char const *p = (char const *)image + off + 2;
    itch_t const type = itch_t(p[0]);
    off += 2 + mlen;

    switch (type) {
    case itch_t::ADD_ORDER:
    case itch_t::ADD_ORDER_MPID: {
      add_order_t const m = add_order_t::parse(p);
      res.fold ^= low32(m.oid) ^ low32(m.price) ^ low32(m.qty) ^ low32(m.buy) ^ low32(m.timestamp) ^ m.stock_locate;
      if (LOOKUP) {
        order_t *order = table.insert(order_id_t(low32(m.oid)));
        order->m_qty = m.qty;
        order->book_idx = book_id_t(m.stock_locate);
      }
      break;
    }
    case itch_t::EXECUTE_ORDER:
    case itch_t::EXECUTE_ORDER_WITH_PRICE:
    case itch_t::REDUCE_ORDER: { // the same fields for all three
      order_reduce_t const m = order_reduce_t::parse(p);
      res.fold ^= low32(m.oid) ^ low32(m.qty) ^ low32(m.timestamp);
      if (LOOKUP) {
        order_id_t const oid = order_id_t(low32(m.oid));
        res.fold ^= order_book::get_book_idx(oid);
        order_t *order = table.get(oid);
        if (m.qty == order->m_qty)
          table.erase(oid);
        else
          order->m_qty = qty_t(MKPRIMITIVE(order->m_qty) - MKPRIMITIVE(m.qty));
      }
      break;
    }
    case itch_t::DELETE_ORDER: {
      order_delete_t const m = order_delete_t::parse(p);
      res.fold ^= low32(m.oid) ^ low32(m.timestamp);
      if (LOOKUP) {
        order_id_t const oid = order_id_t(low32(m.oid));
        res.fold ^= order_book::get_book_idx(oid);
        res.fold ^= low32(table.get(oid)->m_qty);
        table.erase(oid);
      }
      break;
    }
    case itch_t::REPLACE_ORDER: {
      order_replace_t const m = order_replace_t::parse(p);
      res.fold ^= low32(m.oid) ^ low32(m.new_order_id) ^ low32(m.new_qty) ^ low32(m.new_price) ^ low32(m.timestamp);
      if (LOOKUP) {
        order_id_t const oid = order_id_t(low32(m.oid));
        res.fold ^= order_book::get_book_idx(oid);
        book_id_t const book_idx = table.get(oid)->book_idx;
        table.erase(oid);
        order_t *order = table.insert(order_id_t(low32(m.new_order_id)));
        order->m_qty = m.new_qty;
        order->book_idx = book_idx;
      }
      break;
    }
    default:
      continue; // not a book message
    }

    res.book_msgs++;
    if ((res.book_msgs & (REPLAY_PROGRESS_INTERVAL - 1)) == 0)
      poll();
  }
  return res;
}

void profile_reset(void)
{
  order_book::reset();
}

profile_result profile_parse(const unsigned char *image, size_t len, profile_poll_fn poll)
{
  return profile_walk<false>(image, len, poll);
}

profile_result profile_lookup(const unsigned char *image, size_t len, profile_poll_fn poll)
{
  return profile_walk<true>(image, len, poll);
}

profile_orders profile_order_table(void)
{
  oid_hashtable<order_t> const &table = order_book::oid_map;
  profile_orders res = {uint32_t(table.m_count), uint32_t(table.m_peak), 0x811c9dc5u};
  for (size_t i = 0; i < table.CAPACITY; i++) {
    if (table.m_slots[i].key == 0)
      continue;
    uint32_t const words[3] = {table.m_slots[i].key, low32(table.m_slots[i].val.m_qty), low32(table.m_slots[i].val.book_idx)};
    for (int k = 0; k < 3; k++)
      res.check = (res.check ^ words[k]) * 0x01000193u;
  }
  return res;
}
