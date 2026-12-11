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
