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