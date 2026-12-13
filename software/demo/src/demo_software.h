#pragma once
#include <stddef.h>
#include <stdint.h>
#include "demo_rec.h"

// called every REPLAY_PROGRESS_INTERVAL book messages with the result so far
typedef void (*demo_progress_fn)(uint32_t book_msgs, const demo_result &so_far);

// Clears the software book (orderbook reset()), replays the image, and adds a demo_rec for
// every best price change of locate[0] (IVV) or locate[1] (SPY). Calls progress every
// REPLAY_PROGRESS_INTERVAL book messages.
demo_result run_software(const unsigned char *image, size_t len, const uint16_t locate[2], demo_progress_fn progress);

// Stage profiling (key p). Each stage runs the same loop as run_software over the whole image:
//   profile_parse   only reads the message fields
//   profile_lookup  also does the order table work, but no price levels (call profile_reset first)
// run_software does everything, so the stages' costs come from subtracting the times.
// poll is called every REPLAY_PROGRESS_INTERVAL book messages, so a 32 bit timer can't wrap.
typedef void (*profile_poll_fn)(void);

struct profile_result {
  uint32_t book_msgs;
  uint32_t fold; // XOR of the fields read, so the compiler can't drop the parsing
};

// The order table after a run. Equal after profile_lookup and run_software if both did the same work.
struct profile_orders {
  uint32_t live, peak;
  uint32_t check; // hash of every live order's reference, shares, and stock
};

void profile_reset(void); // the same order_book::reset() that run_software starts with
profile_result profile_parse(const unsigned char *image, size_t len, profile_poll_fn poll);
profile_result profile_lookup(const unsigned char *image, size_t len, profile_poll_fn poll);
profile_orders profile_order_table(void);
