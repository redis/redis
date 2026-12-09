/* spack -- the packed node format of stream macro nodes.
 *
 * Copyright (c) 2026-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 *
 * Every node of a stream's radix tree holds its entries in one spack: a
 * single allocation with the entry IDs, flags and record offsets stored as
 * fixed-width columns, followed by the field/value records. A seek is a
 * binary search over the ID columns, a delete flips a flag byte in place,
 * and readers jump straight to a record through its offset.
 *
 * Layout (all integers little-endian):
 *
 *   offset  size        field
 *   0       4           u32 bytes     total bytes used
 *   4       4           u32 cap       slots reserved in every column
 *   8       4           u32 live      entries not flagged deleted
 *   12      4           u32 deleted   entries flagged deleted
 *   16      1           u8  msw       width of the ms column: 0,1,2,3,4,8
 *   17      1           u8  seqw      width of the seq column: 0,1,2,3,4,8
 *   18      1           u8  offw      width of the offset column: 2 or 4
 *   19      1           u8  reserved  0
 *   20      cap * msw   ms:  entry ID ms minus the master ID ms
 *   .       cap * seqw  seq: entry ID seq minus the master seq when the ms
 *                       delta is 0, else the entry ID seq itself
 *   .       cap         flags: SPACK_FLAG_DELETED, SPACK_FLAG_SAMEFIELDS
 *   .       cap * offw  offset of the entry record from the data start
 *   data    ...         master record: [nf][field]...
 *                       then one record per entry:
 *                       SAMEFIELDS:  [value]...            (nf of the master)
 *                       otherwise:   [nf][field][value]...
 *
 * The master ID is the node's key in the radix tree, and the first entry
 * always has that ID (deltas 0, 0), as with the listpack master entry.
 * Entries are sorted by ID. Only the first (live + deleted) slots of each
 * column are in use: the tail node reserves 'cap' slots so that appends do
 * not move the data, and spCompact() drops the unused slots when the node
 * is sealed. Reserved slots only use the allocation's spare room: when they
 * would need a bigger one, spAppend() keeps fewer. Column widths grow on
 * demand.
 *
 * [nf] is a LEB128 varint. A field or value is either a string or an
 * integer, chosen when written as the listpack does (canonical int64 text is
 * stored as an integer):
 *
 *   0x00-0x7f        string of length 0..127, bytes follow
 *   0x80-0xbf  b1    string of length 128..16383 ((hdr&0x3f)<<8 | b1)
 *   0xc1-0xc4,0xc8   signed integer of 1,2,3,4 or 8 bytes follows
 *   0xd0-0xef        integer 0..31
 *   0xf0       u32   string of length >= 16384
 *
 * spValidate() checks the whole structure. Nodes from an RDB file or a
 * RESTORE payload are validated before use, so the readers below do no
 * bounds checks of their own.
 */

#ifndef __SPACK_H
#define __SPACK_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include "endianconv.h"
#include "util.h"

#define SPACK_HDR_SIZE 20
#define SPACK_FLAG_DELETED (1<<0)
#define SPACK_FLAG_SAMEFIELDS (1<<1)
#define SPACK_INTBUF_SIZE 21 /* Holds the text of any int64. */

/* The decoded column pointers of a node. */
typedef struct spackCols {
    unsigned char *ms, *seq, *flags, *off, *data;
    uint32_t cap;       /* Slots per column. */
    uint32_t n;         /* Slots in use: live + deleted. */
    uint8_t msw, seqw, offw;
} spackCols;

/* A field or value prepared for writing by spValFromString()/spValFromInt(). */
typedef struct spVal {
    int k;              /* -1 string, 0 small integer, else integer bytes. */
    int64_t v;
    const unsigned char *s;
    size_t len;
} spVal;

static inline uint32_t spRd32(const unsigned char *p) {
    uint32_t v;
    memcpy(&v, p, 4);
    return intrev32ifbe(v);
}

static inline void spWr32(unsigned char *p, uint32_t v) {
    v = intrev32ifbe(v);
    memcpy(p, &v, 4);
}

static inline uint64_t spRdW(const unsigned char *p, int w) {
    switch (w) {
    case 0: return 0;
    case 1: return p[0];
    case 2: { uint16_t v; memcpy(&v, p, 2); return intrev16ifbe(v); }
    case 3: return (uint64_t)p[0] | ((uint64_t)p[1] << 8) | ((uint64_t)p[2] << 16);
    case 4: { uint32_t v; memcpy(&v, p, 4); return intrev32ifbe(v); }
    default: { uint64_t v; memcpy(&v, p, 8); return intrev64ifbe(v); }
    }
}

static inline size_t spBytes(const unsigned char *sp) { return spRd32(sp); }
static inline uint32_t spLive(const unsigned char *sp) { return spRd32(sp + 8); }
static inline uint32_t spDeleted(const unsigned char *sp) { return spRd32(sp + 12); }
static inline uint32_t spEntries(const unsigned char *sp) { return spRd32(sp + 8) + spRd32(sp + 12); }

static inline size_t spSlotWidth(int msw, int seqw, int offw) {
    return (size_t)msw + seqw + 1 + offw;
}

static inline void spColsGet(const unsigned char *sp, spackCols *c) {
    c->cap = spRd32(sp + 4);
    c->n = spRd32(sp + 8) + spRd32(sp + 12);
    c->msw = sp[16];
    c->seqw = sp[17];
    c->offw = sp[18];
    c->ms = (unsigned char *)sp + SPACK_HDR_SIZE;
    c->seq = c->ms + (size_t)c->cap * c->msw;
    c->flags = c->seq + (size_t)c->cap * c->seqw;
    c->off = c->flags + c->cap;
    c->data = c->off + (size_t)c->cap * c->offw;
}

/* ID of entry 'i' given the master ID. */
static inline void spEntryID(const spackCols *c, uint64_t master_ms, uint64_t master_seq,
                             uint32_t i, uint64_t *ms, uint64_t *seq)
{
    uint64_t d = spRdW(c->ms + (size_t)i * c->msw, c->msw);
    uint64_t q = spRdW(c->seq + (size_t)i * c->seqw, c->seqw);
    *ms = master_ms + d;
    *seq = d ? q : master_seq + q;
}

/* Start of the record of entry 'i'. */
static inline unsigned char *spRecord(const spackCols *c, uint32_t i) {
    return c->data + spRdW(c->off + (size_t)i * c->offw, c->offw);
}

static inline unsigned char *spReadVar(unsigned char *p, uint64_t *v) {
    uint64_t r = 0;
    int shift = 0;
    while (*p & 0x80) {
        r |= (uint64_t)(*p & 0x7f) << shift;
        shift += 7;
        p++;
    }
    *v = r | ((uint64_t)*p << shift);
    return p + 1;
}

/* Read the field or value at 'p'. Strings are returned in place, integers
 * are formatted into 'buf' (SPACK_INTBUF_SIZE bytes). Returns the next
 * field or value. */
static inline unsigned char *spGetValue(unsigned char *p, unsigned char **s, int64_t *len,
                                        unsigned char *buf)
{
    unsigned char b = *p;
    if (b < 0x80) {
        *s = p + 1;
        *len = b;
        return p + 1 + b;
    }
    if (b < 0xc0) {
        size_t l = ((size_t)(b & 0x3f) << 8) | p[1];
        *s = p + 2;
        *len = l;
        return p + 2 + l;
    }
    if (b < 0xd0) {
        int k = b - 0xc0;
        uint64_t u = 0;
        for (int i = 0; i < k; i++) u |= (uint64_t)p[1 + i] << (8 * i);
        if (k < 8 && ((u >> (8 * k - 1)) & 1)) u |= ~0ULL << (8 * k);
        *len = ll2string((char *)buf, SPACK_INTBUF_SIZE, (long long)u);
        *s = buf;
        return p + 1 + k;
    }
    if (b < 0xf0) {
        *len = ll2string((char *)buf, SPACK_INTBUF_SIZE, b - 0xd0);
        *s = buf;
        return p + 1;
    }
    uint32_t l = spRd32(p + 1);
    *s = p + 5;
    *len = l;
    return p + 5 + l;
}

/* The master record: returns its first field and stores the field count. */
static inline unsigned char *spMasterFields(const spackCols *c, uint64_t *count) {
    return spReadVar(c->data, count);
}

/* Encoded size of a prepared field or value. */
static inline size_t spValSize(const spVal *v) {
    if (v->k == 0) return 1;
    if (v->k > 0) return 1 + (size_t)v->k;
    return (v->len < 128 ? 1 : v->len < 16384 ? 2 : 5) + v->len;
}

void spSetCounts(unsigned char *sp, uint32_t live, uint32_t deleted);
uint32_t spSeekGE(const spackCols *c, uint64_t master_ms, uint64_t master_seq,
                  uint64_t ms, uint64_t seq);
long spSeekLE(const spackCols *c, uint64_t master_ms, uint64_t master_seq,
              uint64_t ms, uint64_t seq);

size_t spVarSize(uint64_t v);
size_t spValFromString(spVal *v, const unsigned char *s, size_t len);
size_t spValFromInt(spVal *v, int64_t value);

unsigned char *spNew(int64_t numfields, const spVal *fields, size_t prealloc, uint32_t cap);
unsigned char *spAppend(unsigned char *sp, uint64_t master_ms, uint64_t master_seq,
                        uint64_t ms, uint64_t seq, int samefields,
                        int64_t numfields, const spVal *vals, size_t reclen);
unsigned char *spCompact(unsigned char *sp);
unsigned char *spCompactCopy(const unsigned char *sp);
/* Bytes in use without the reserved slots: what stream-node-max-bytes and
 * the stream's alloc_size (MEMORY USAGE) count, as they counted lpBytes(). */
size_t spContentBytes(const unsigned char *sp);
int spValidate(const unsigned char *sp, size_t size, uint64_t master_ms, uint64_t master_seq);

#endif
