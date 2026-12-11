#pragma once
#include <stdint.h>

// One best price change of a tracked stock 
struct demo_rec {
  uint32_t msg_idx; // book message index starting from 1
  uint32_t locate; // ITCH stock locate
  int32_t bid; // best bid in ITCH price units (0 if none) 
  int32_t ask; // best ask in ITCH price units (0 if none) 
};

struct demo_result {
  uint32_t status; // 0 is OK
  uint32_t book_msgs; // book messages processed
  uint32_t changes; // demo_recs produced
  uint64_t hash; // FNV-1a 64 over the demo_recs, in order
  int32_t bid[2], ask[2]; // final best prices, index 0 IVV, 1 SPY
};

static constexpr uint64_t DEMO_HASH_INIT = 0xcbf29ce484222325ULL; 

// Updates a mode's result with one best price change (hash, change count, and latest prices).
static inline void demo_add(demo_result &res, const demo_rec &rec, int stock)
{
  const unsigned char *bytes = (const unsigned char *)&rec;
  for (unsigned k = 0; k < sizeof rec; k++) {
    res.hash ^= bytes[k];
    res.hash *= 0x100000001b3ULL;
  }
  res.changes++; 
  res.bid[stock] = rec.bid;
  res.ask[stock] = rec.ask;
}
 