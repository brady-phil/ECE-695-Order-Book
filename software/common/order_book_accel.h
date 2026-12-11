#ifndef ORDER_BOOK_ACCEL_H
#define ORDER_BOOK_ACCEL_H

#include <stdint.h>
#include "xil_io.h"
#include "mb_interface.h"

#define OB_CTRL 0x00
#define OB_STATUS 0x04
#define OB_MSG_DATA 0x08
#define OB_MSG_LAST 0x0C
#define OB_OUT_STATUS 0x10
#define OB_OUT_DATA 0x14
#define OB_MAP_ADDR 0x18
#define OB_MAP_CTRL 0x1C
#define OB_BASE_ADDR 0x20
#define OB_BASE_TICK 0x24
#define OB_CNT_MSGS 0x28
#define OB_CNT_UPDATES 0x2C
#define OB_CNT_EVENTS 0x30
#define OB_CNT_HANDBACK 0x34
#define OB_UPD_SEQ 0x40
#define OB_UPD_KEY 0x44
#define OB_UPD_DELTA 0x48
 
#define OB_C_ENABLE (1u << 0)
#define OB_C_RESET (1u << 1) // self clearing
#define OB_C_DIRECT (1u << 3) // level updates durectly to the window
#define OB_C_STREAM (1u << 4) // data on the stream link instead of on registers

#define OB_T_BEST 1 // best price change
#define OB_T_HANDBACK 2 // window hand back (for tick outside the window)
#define OB_T_ORDER_HB 3 // order hand back from the order table
#define OB_T_EVICT 4 // evicti the whole order


typedef struct {
    uint32_t type, flags, tick, stock, side, data, seq;
    uint64_t ref;
} ob_record;

static inline void ob_wr(uintptr_t base, uint32_t off, uint32_t v)
{
    Xil_Out32(base + off, v);

}
static inline uint32_t ob_rd(uintptr_t base, uint32_t off)
{
    return Xil_In32(base + off);
}

// soft reset, then one window base per stock, then the mode
static inline void ob_setup(uintptr_t base, const uint32_t *base_ticks, int nstocks, uint32_t mode)
{
    ob_wr(base, OB_CTRL, OB_C_RESET); 
    for (int i = 0; i < nstocks; i++) {
        ob_wr(base, OB_BASE_ADDR, (uint32_t)i);
        ob_wr(base, OB_BASE_TICK, base_ticks[i]);
    }
    ob_wr(base, OB_CTRL, mode);
}

// key word of a level update (side in bit 31, stock in bits 30:24, tick in bits 23:0)
static inline uint32_t ob_key(uint32_t stock, uint32_t side, uint32_t tick)
{
    return (side << 31) | (stock << 24) | (tick & 0xFFFFFFu);
}

// one level update over AXI4 lite
static inline void ob_update_lite(uintptr_t base, uint32_t seq, uint32_t key, int32_t delta)
{
    ob_wr(base, OB_UPD_SEQ, seq);
    ob_wr(base, OB_UPD_KEY, key);
    ob_wr(base, OB_UPD_DELTA, (uint32_t)delta);
} 

// one level update over the stream link
static inline void ob_update_stream(uint32_t seq, uint32_t key, int32_t delta)
{
    putfsl(seq, 0);
    putfsl(key, 0);
    cputfsl((uint32_t)delta, 0);
} 

// map an ITCH stock locate to stock index 0 through S-1 
static inline void ob_map_stock(uintptr_t base, uint32_t index, uint16_t locate, int enable)
{
    ob_wr(base, OB_MAP_ADDR, (index << 16) | locate);
    ob_wr(base, OB_MAP_CTRL, enable ? 1u : 0u); 
}

// message word k (bytes 4k to 4k+3), built from single bytes 
static inline uint32_t ob_msg_word(const uint8_t *msg, uint32_t len, uint32_t k)
{
    uint32_t w = 0;
    for (uint32_t b = 0; b < 4 && 4 * k + b < len; b++)
        w |= (uint32_t)msg[4 * k + b] << (8 * b);
    return w;
}

// one ITCH message (without the length prefix) over AXI4 lite
static inline void ob_send_msg_lite(uintptr_t base, const uint8_t *msg, uint32_t len)
{
    uint32_t words = (len + 3) / 4; 
    for (uint32_t k = 0; k + 1 < words; k++)
        ob_wr(base, OB_MSG_DATA, ob_msg_word(msg, len, k));
    ob_wr(base, OB_MSG_LAST, ob_msg_word(msg, len, words - 1));
}

// one ITCH message over the stream link
static inline void ob_send_msg_stream(const uint8_t *msg, uint32_t len)
{
    uint32_t words = (len + 3) / 4;
    for (uint32_t k = 0; k + 1 < words; k++)
        putfsl(ob_msg_word(msg, len, k), 0);
    cputfsl(ob_msg_word(msg, len, words - 1), 0);
}

// split the four record words into fields
static inline void ob_unpack(const uint32_t w[4], ob_record *r)
{
    r->type = w[0] >> 28;
    r->flags = (w[0] >> 24) & 0xFu;
    r->tick = w[0] & 0xFFFFFFu;
    r->stock = w[1] >> 24;
    r->side = w[1] & 1u;
    r->data = w[2]; 
    r->seq = (r->type == OB_T_EVICT) ? 0 : w[3];
    r->ref = (r->type == OB_T_EVICT) ? ((uint64_t)((w[1] >> 1) & 0x7FFFFFu) << 32) | w[3] : 0; 
}

// number of complete records waiting (for AXI4 lite mode)
static inline uint32_t ob_records_waiting(uintptr_t base)
{
    return ob_rd(base, OB_OUT_STATUS); 
} 

//read one record over AXI4 Lite
static inline void ob_read_record_lite(uintptr_t base, ob_record *r)
{
    uint32_t w[4];
    for (int i = 0; i < 4; i++)
        w[i] = ob_rd(base, OB_OUT_DATA); 
    ob_unpack(w, r);
}

// read one record from the stream link 
static inline int ob_read_record_stream(ob_record *r)
{
    uint32_t w[4], invalid; 
    ngetfsl(w[0], 0);
    fsl_isinvalid(invalid);
    if (invalid)
        return 0;
    getfsl(w[1], 0);
    getfsl(w[2], 0);
    cgetfsl(w[3], 0); // word 3 carries TLAST
    ob_unpack(w, r);
    return 1; 
}

#endif
