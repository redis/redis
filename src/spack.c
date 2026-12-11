/* spack -- the packed node format of stream macro nodes. The layout is
 * described in spack.h.
 *
 * Copyright (c) 2026-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#include "spack.h"
#include "zmalloc.h"
#include "redisassert.h"

int lpStringToInt64(const char *s, unsigned long slen, int64_t *value);

static inline void spWrW(unsigned char *p, int w, uint64_t v) {
    switch (w) {
    case 0: break;
    case 1: p[0] = v; break;
    case 2: { uint16_t x = intrev16ifbe((uint16_t)v); memcpy(p, &x, 2); break; }
    case 3: p[0] = v; p[1] = v >> 8; p[2] = v >> 16; break;
    case 4: { uint32_t x = intrev32ifbe((uint32_t)v); memcpy(p, &x, 4); break; }
    default: { uint64_t x = intrev64ifbe(v); memcpy(p, &x, 8); break; }
    }
}

/* Narrowest column width that holds 'v'. */
static inline int spWidthFor(uint64_t v) {
    if (v == 0) return 0;
    if (v < 256) return 1;
    if (v < 65536) return 2;
    if (v < (1u << 24)) return 3;
    if (v <= UINT32_MAX) return 4;
    return 8;
}

static inline int spWidthValid(int w) {
    return w == 0 || w == 1 || w == 2 || w == 3 || w == 4 || w == 8;
}

void spSetCounts(unsigned char *sp, uint32_t live, uint32_t deleted) {
    spWr32(sp + 8, live);
    spWr32(sp + 12, deleted);
}

/* Map an ID to the node's (ms delta, seq) key. Returns 0 if the ID sorts
 * before the master ID. */
static inline int spKey(uint64_t master_ms, uint64_t master_seq, uint64_t ms, uint64_t seq,
                        uint64_t *kms, uint64_t *kseq)
{
    if (ms < master_ms || (ms == master_ms && seq < master_seq)) return 0;
    *kms = ms - master_ms;
    *kseq = *kms ? seq : seq - master_seq;
    return 1;
}

/* Index of the first entry with an ID >= ms-seq, or c->n if none. */
uint32_t spSeekGE(const spackCols *c, uint64_t master_ms, uint64_t master_seq,
                  uint64_t ms, uint64_t seq)
{
    uint64_t kms, kseq;
    if (!spKey(master_ms, master_seq, ms, seq, &kms, &kseq)) return 0;
    uint32_t lo = 0, hi = c->n;
    while (lo < hi) {
        uint32_t mid = lo + ((hi - lo) >> 1);
        uint64_t m = spRdW(c->ms + (size_t)mid * c->msw, c->msw);
        if (m < kms || (m == kms && spRdW(c->seq + (size_t)mid * c->seqw, c->seqw) < kseq))
            lo = mid + 1;
        else
            hi = mid;
    }
    return lo;
}

/* Index of the last entry with an ID <= ms-seq, or -1 if none. */
long spSeekLE(const spackCols *c, uint64_t master_ms, uint64_t master_seq,
              uint64_t ms, uint64_t seq)
{
    uint64_t kms, kseq;
    if (!spKey(master_ms, master_seq, ms, seq, &kms, &kseq)) return -1;
    uint32_t lo = 0, hi = c->n;
    while (lo < hi) {
        uint32_t mid = lo + ((hi - lo) >> 1);
        uint64_t m = spRdW(c->ms + (size_t)mid * c->msw, c->msw);
        if (m < kms || (m == kms && spRdW(c->seq + (size_t)mid * c->seqw, c->seqw) <= kseq))
            lo = mid + 1;
        else
            hi = mid;
    }
    return (long)lo - 1;
}

size_t spVarSize(uint64_t v) {
    size_t n = 1;
    while (v >= 0x80) {
        v >>= 7;
        n++;
    }
    return n;
}

static inline unsigned char *spWriteVar(unsigned char *p, uint64_t v) {
    while (v >= 0x80) {
        *p++ = (v & 0x7f) | 0x80;
        v >>= 7;
    }
    *p++ = v;
    return p;
}

/* Prepare an integer and return its encoded size. */
size_t spValFromInt(spVal *v, int64_t value) {
    v->v = value;
    v->s = NULL;
    v->len = 0;
    if (value >= 0 && value <= 31) {
        v->k = 0;
        return 1;
    }
    if (value >= INT8_MIN && value <= INT8_MAX) v->k = 1;
    else if (value >= INT16_MIN && value <= INT16_MAX) v->k = 2;
    else if (value >= -(1 << 23) && value < (1 << 23)) v->k = 3;
    else if (value >= INT32_MIN && value <= INT32_MAX) v->k = 4;
    else v->k = 8;
    return 1 + v->k;
}

/* Prepare a string, stored as an integer when it is the canonical form of
 * one, and return its encoded size. The string must stay valid until it is
 * written. */
size_t spValFromString(spVal *v, const unsigned char *s, size_t len) {
    int64_t value;
    if (len > 0 && len <= 20 && lpStringToInt64((const char *)s, len, &value))
        return spValFromInt(v, value);
    v->k = -1;
    v->s = s;
    v->len = len;
    return spValSize(v);
}

static inline unsigned char *spWriteVal(unsigned char *p, const spVal *v) {
    if (v->k == 0) {
        *p++ = 0xd0 + (unsigned char)v->v;
        return p;
    }
    if (v->k > 0) {
        uint64_t u = (uint64_t)v->v;
        *p++ = 0xc0 + v->k;
        for (int i = 0; i < v->k; i++) p[i] = u >> (8 * i);
        return p + v->k;
    }
    size_t len = v->len;
    if (len < 128) {
        *p++ = len;
    } else if (len < 16384) {
        *p++ = 0x80 | (len >> 8);
        *p++ = len & 0xff;
    } else {
        *p++ = 0xf0;
        spWr32(p, len);
        p += 4;
    }
    memcpy(p, v->s, len);
    return p + len;
}

/* Create a node with the given master fields and no entries. 'prealloc' is
 * the minimum allocation. Up to 'cap' slots are reserved, as many as fit in
 * the allocation, which is never made bigger for them. */
unsigned char *spNew(int64_t numfields, const spVal *fields, size_t prealloc, uint32_t cap) {
    assert(cap > 0);
    size_t mlen = spVarSize(numfields);
    for (int64_t i = 0; i < numfields; i++) mlen += spValSize(&fields[i]);
    int offw = mlen > 65535 ? 4 : 2;
    size_t w = spSlotWidth(0, 0, offw);
    size_t min = SPACK_HDR_SIZE + w + mlen, usable;
    unsigned char *sp = zmalloc_usable(min > prealloc ? min : prealloc, &usable);
    size_t fit = (usable - SPACK_HDR_SIZE - mlen) / w;
    if (fit < cap) cap = fit;
    size_t start = SPACK_HDR_SIZE + (size_t)cap * w;
    size_t need = start + mlen;
    spWr32(sp, need);
    spWr32(sp + 4, cap);
    spSetCounts(sp, 0, 0);
    sp[16] = 0;
    sp[17] = 0;
    sp[18] = offw;
    sp[19] = 0;
    unsigned char *p = spWriteVar(sp + start, numfields);
    for (int64_t i = 0; i < numfields; i++) p = spWriteVal(p, &fields[i]);
    return sp;
}

/* Move the columns and the data to wider columns and/or more slots, in
 * place: every region only moves up, so they are copied back to front.
 * Makes room for 'extra' more bytes. */
static unsigned char *spExpand(unsigned char *sp, uint32_t ncap, int nmsw, int nseqw, int noffw,
                               size_t extra)
{
    spackCols o;
    spColsGet(sp, &o);
    size_t ostart = o.data - sp;
    size_t dlen = spBytes(sp) - ostart;
    size_t need = SPACK_HDR_SIZE + (size_t)ncap * spSlotWidth(nmsw, nseqw, noffw) + dlen;
    if (zmalloc_usable_size(sp) < need + extra) {
        sp = zrealloc_usable(sp, need + extra, NULL, NULL);
        o.ms = sp + SPACK_HDR_SIZE;
        o.seq = o.ms + (size_t)o.cap * o.msw;
        o.flags = o.seq + (size_t)o.cap * o.seqw;
        o.off = o.flags + o.cap;
        o.data = sp + ostart;
    }
    spWr32(sp + 4, ncap);
    sp[16] = nmsw;
    sp[17] = nseqw;
    sp[18] = noffw;
    spackCols n;
    spColsGet(sp, &n);
    memmove(n.data, o.data, dlen);
    if (noffw == o.offw) {
        memmove(n.off, o.off, (size_t)o.n * o.offw);
    } else {
        for (long i = (long)o.n - 1; i >= 0; i--)
            spWrW(n.off + (size_t)i * noffw, noffw, spRdW(o.off + (size_t)i * o.offw, o.offw));
    }
    memmove(n.flags, o.flags, o.n);
    if (nseqw == o.seqw) {
        memmove(n.seq, o.seq, (size_t)o.n * o.seqw);
    } else {
        for (long i = (long)o.n - 1; i >= 0; i--)
            spWrW(n.seq + (size_t)i * nseqw, nseqw, spRdW(o.seq + (size_t)i * o.seqw, o.seqw));
    }
    if (nmsw != o.msw) {
        for (long i = (long)o.n - 1; i >= 0; i--)
            spWrW(n.ms + (size_t)i * nmsw, nmsw, spRdW(o.ms + (size_t)i * o.msw, o.msw));
    }
    spWr32(sp, need);
    return sp;
}

/* Drop unused slots down to 'ncap' (>= the slots in use), keeping the
 * allocation. Every region only moves down, so they are copied front to
 * back. */
static void spShrinkCap(unsigned char *sp, uint32_t ncap) {
    spackCols o;
    spColsGet(sp, &o);
    size_t dlen = spBytes(sp) - (o.data - sp);
    spWr32(sp + 4, ncap);
    spackCols n;
    spColsGet(sp, &n);
    memmove(n.seq, o.seq, (size_t)o.n * o.seqw);
    memmove(n.flags, o.flags, o.n);
    memmove(n.off, o.off, (size_t)o.n * o.offw);
    memmove(n.data, o.data, dlen);
    spWr32(sp, (n.data - sp) + dlen);
}

/* Slots to keep when 'want' do not fit in the allocation: the 'n' in use,
 * plus one for each further record of 'avg' bytes that fits, together with
 * its slot, in the 'room' bytes left. */
static uint32_t spFitCap(size_t room, uint32_t n, uint32_t want, size_t w, size_t avg) {
    size_t more = room / (w + avg);
    return more < (size_t)(want - n) ? n + (uint32_t)more : want;
}

/* Make room in 'sp' for one more slot, with the columns at the given
 * widths, and for a record of 'reclen' bytes. Reserved slots must never
 * cost a bigger allocation: it grows for the slots in use only, and the
 * unused slots kept are those that fit, with records of the average size,
 * in what is left. Out of line, so that the common append stays small. */
static __attribute__((noinline)) unsigned char *spMakeRoom(unsigned char *sp, int nmsw, int nseqw,
                                                           int noffw, size_t reclen)
{
    spackCols c;
    spColsGet(sp, &c);
    size_t dlen = spBytes(sp) - (c.data - sp);
    size_t w = spSlotWidth(nmsw, nseqw, noffw);
    size_t body = SPACK_HDR_SIZE + dlen + reclen; /* All but the slots. */
    size_t usable = zmalloc_usable_size(sp);
    uint32_t n1 = c.n + 1;
    uint32_t ncap = c.n == c.cap ? c.cap * 2 : c.cap;
    if (body + (size_t)ncap * w > usable) {
        size_t min = body + (size_t)n1 * w;
        if (min > usable) {
            sp = zrealloc_usable(sp, min, &usable, NULL);
            spColsGet(sp, &c);
        }
        size_t mlen = c.n ? spRdW(c.off, c.offw) : dlen;
        ncap = spFitCap(usable - min, n1, ncap, w, (dlen + reclen - mlen) / n1);
        if (ncap < c.cap) {
            spShrinkCap(sp, ncap);
            spColsGet(sp, &c);
        }
    }
    if (nmsw != c.msw || nseqw != c.seqw || noffw != c.offw || ncap != c.cap)
        sp = spExpand(sp, ncap, nmsw, nseqw, noffw, reclen);
    assert(spBytes(sp) + reclen <= usable);
    return sp;
}

/* Append an entry. 'vals' holds the values (samefields) or the interleaved
 * fields and values, prepared by spValFrom*(); 'reclen' is the size of the
 * record: the sum of their sizes, plus spVarSize(numfields) when not
 * samefields. The entry ID must be greater than every ID in the node. */
unsigned char *spAppend(unsigned char *sp, uint64_t master_ms, uint64_t master_seq,
                        uint64_t ms, uint64_t seq, int samefields,
                        int64_t numfields, const spVal *vals, size_t reclen)
{
    spackCols c;
    spColsGet(sp, &c);
    uint64_t dms = ms - master_ms;
    uint64_t dseq = dms ? seq : seq - master_seq;
    size_t dlen = spBytes(sp) - (c.data - sp);
    int nmsw = spWidthFor(dms), nseqw = spWidthFor(dseq);
    if (nmsw < c.msw) nmsw = c.msw;
    if (nseqw < c.seqw) nseqw = c.seqw;
    int noffw = dlen > 65535 ? 4 : c.offw;
    if (nmsw != c.msw || nseqw != c.seqw || noffw != c.offw || c.n == c.cap ||
        spBytes(sp) + reclen > zmalloc_usable_size(sp))
    {
        sp = spMakeRoom(sp, nmsw, nseqw, noffw, reclen);
        spColsGet(sp, &c);
    }
    size_t nb = spBytes(sp) + reclen;
    uint32_t i = c.n;
    spWrW(c.ms + (size_t)i * c.msw, c.msw, dms);
    spWrW(c.seq + (size_t)i * c.seqw, c.seqw, dseq);
    c.flags[i] = samefields ? SPACK_FLAG_SAMEFIELDS : 0;
    spWrW(c.off + (size_t)i * c.offw, c.offw, dlen);
    unsigned char *p = c.data + dlen;
    int64_t nvals = numfields;
    if (!samefields) {
        p = spWriteVar(p, numfields);
        nvals = numfields * 2;
    }
    for (int64_t j = 0; j < nvals; j++) p = spWriteVal(p, &vals[j]);
    assert((size_t)(p - sp) == nb);
    spWr32(sp, nb);
    spWr32(sp + 8, spLive(sp) + 1);
    return sp;
}

/* Drop the unused slots and shrink the allocation, when the node is sealed. */
unsigned char *spCompact(unsigned char *sp) {
    spackCols c;
    spColsGet(sp, &c);
    if (c.cap != c.n) spShrinkCap(sp, c.n);
    return zrealloc_usable(sp, spBytes(sp), NULL, NULL);
}

/* A compacted copy of a node that has unused slots, for saving the tail
 * node without its reserved slots. NULL if the node has none. */
unsigned char *spCompactCopy(const unsigned char *sp) {
    spackCols o;
    spColsGet(sp, &o);
    if (o.cap == o.n) return NULL;
    size_t dlen = spBytes(sp) - (o.data - sp);
    size_t start = SPACK_HDR_SIZE + (size_t)o.n * spSlotWidth(o.msw, o.seqw, o.offw);
    unsigned char *cp = zmalloc(start + dlen);
    memcpy(cp, sp, SPACK_HDR_SIZE);
    spWr32(cp, start + dlen);
    spWr32(cp + 4, o.n);
    spackCols n;
    spColsGet(cp, &n);
    memcpy(n.ms, o.ms, (size_t)o.n * o.msw);
    memcpy(n.seq, o.seq, (size_t)o.n * o.seqw);
    memcpy(n.flags, o.flags, o.n);
    memcpy(n.off, o.off, (size_t)o.n * o.offw);
    memcpy(n.data, o.data, dlen);
    return cp;
}

/* Bytes in use without the reserved slots: what stream-node-max-bytes is
 * compared against. */
size_t spContentBytes(const unsigned char *sp) {
    spackCols c;
    spColsGet(sp, &c);
    return spBytes(sp) - (size_t)(c.cap - c.n) * spSlotWidth(c.msw, c.seqw, c.offw);
}

/* Skip a field or value without reading past 'end'. NULL if it overruns
 * or uses an encoding the writer never produces. */
static const unsigned char *spSkipValueSafe(const unsigned char *p, const unsigned char *end) {
    if (p >= end) return NULL;
    size_t avail = end - p, hdr, len;
    unsigned char b = *p;
    if (b < 0x80) {
        hdr = 1;
        len = b;
    } else if (b < 0xc0) {
        if (avail < 2) return NULL;
        hdr = 2;
        len = ((size_t)(b & 0x3f) << 8) | p[1];
        if (len < 128) return NULL;
    } else if (b < 0xd0) {
        int k = b - 0xc0;
        if (k != 1 && k != 2 && k != 3 && k != 4 && k != 8) return NULL;
        hdr = 1;
        len = k;
    } else if (b < 0xf0) {
        hdr = 1;
        len = 0;
    } else if (b == 0xf0) {
        if (avail < 5) return NULL;
        hdr = 5;
        len = spRd32(p + 1);
        if (len < 16384) return NULL;
    } else {
        return NULL;
    }
    if (avail < hdr || avail - hdr < len) return NULL;
    return p + hdr + len;
}

static const unsigned char *spReadVarSafe(const unsigned char *p, const unsigned char *end, uint64_t *v) {
    uint64_t r = 0;
    int shift = 0;
    while (p < end && (*p & 0x80)) {
        if (shift > 56) return NULL;
        r |= (uint64_t)(*p & 0x7f) << shift;
        shift += 7;
        p++;
    }
    if (p >= end) return NULL;
    *v = r | ((uint64_t)*p << shift);
    return p + 1;
}

/* Check a node from an untrusted source (RDB, RESTORE): header, columns,
 * ID order, record bounds and counters. Returns 1 if the readers can use it
 * without further checks. */
int spValidate(const unsigned char *sp, size_t size, uint64_t master_ms, uint64_t master_seq) {
    if (size < SPACK_HDR_SIZE || spRd32(sp) != size) return 0;
    uint64_t cap = spRd32(sp + 4), live = spRd32(sp + 8), deleted = spRd32(sp + 12);
    int msw = sp[16], seqw = sp[17], offw = sp[18];
    if (!spWidthValid(msw) || !spWidthValid(seqw) || (offw != 2 && offw != 4) || sp[19] != 0)
        return 0;
    uint64_t n = live + deleted;
    if (live == 0 || n > cap) return 0;
    uint64_t start = SPACK_HDR_SIZE + cap * spSlotWidth(msw, seqw, offw);
    if (start > size) return 0;
    uint64_t dlen = size - start;

    spackCols c;
    spColsGet(sp, &c);
    const unsigned char *end = sp + size;
    uint64_t mfields;
    const unsigned char *p = spReadVarSafe(c.data, end, &mfields);
    if (p == NULL || mfields > dlen) return 0;
    for (uint64_t j = 0; j < mfields; j++)
        if ((p = spSkipValueSafe(p, end)) == NULL) return 0;

    uint64_t expect_off = p - c.data, prev_ms = 0, prev_seq = 0, ndeleted = 0;
    for (uint64_t i = 0; i < n; i++) {
        int flags = c.flags[i];
        if (flags & ~(SPACK_FLAG_DELETED | SPACK_FLAG_SAMEFIELDS)) return 0;
        if (flags & SPACK_FLAG_DELETED) ndeleted++;

        uint64_t d = spRdW(c.ms + i * msw, msw), q = spRdW(c.seq + i * seqw, seqw);
        if (i == 0) {
            if (d != 0 || q != 0) return 0;
        } else if (d < prev_ms || (d == prev_ms && q <= prev_seq)) {
            return 0;
        }
        if (d > UINT64_MAX - master_ms) return 0;
        if (d == 0 && q > UINT64_MAX - master_seq) return 0;
        prev_ms = d;
        prev_seq = q;

        if (spRdW(c.off + i * offw, offw) != expect_off) return 0;
        const unsigned char *r = c.data + expect_off;
        uint64_t nvals = mfields;
        if (!(flags & SPACK_FLAG_SAMEFIELDS)) {
            if ((r = spReadVarSafe(r, end, &nvals)) == NULL || nvals > dlen) return 0;
            nvals *= 2;
        }
        for (uint64_t j = 0; j < nvals; j++)
            if ((r = spSkipValueSafe(r, end)) == NULL) return 0;
        expect_off = r - c.data;
    }
    if (expect_off != dlen || ndeleted != deleted) return 0;
    return 1;
}
