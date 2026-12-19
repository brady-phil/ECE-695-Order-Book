#pragma once
/* The best-price record and its hash */
#include <stddef.h>
#include <stdint.h>

struct bbo_record {
  uint32_t msg_idx;
  uint32_t locate;
  uint32_t ts_lo;  // timestamp, low 32 bits
  uint32_t ts_hi;  //           high 32 bits
  int32_t bid;     // best bid price (ITCH 1/10000 $), 0 if none
  int32_t ask;     // best ask price, 0 if none
};

static inline uint64_t fnv1a64(uint64_t h, void const *data, size_t n)
{
  unsigned char const *p = (unsigned char const *)data;
  for (size_t i = 0; i < n; ++i) {
    h ^= p[i];
    h *= 0x100000001b3ULL;
  }
  return h;
}
static constexpr uint64_t FNV1A64_INIT = 0xcbf29ce484222325ULL;
