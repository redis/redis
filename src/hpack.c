/* Hpack -- A compact encoding for small hashes.
 *
 * This file implements small hashes stored in a single allocation, with
 * find/append/replace/delete operations, a one-pass builder and conversion
 * from and to a listpack. A lookup scans a one-byte tag per field and
 * compares only the fields whose tag matches.
 *
 * Copyright (c) 2026-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

/* Representation of an hpack as implemented in this file. In the diagrams a
 * string entry is written as "name" and every other byte in hex.
 *
 * HPACK STRUCTURE
 * ---------------
 * An hpack is a single allocation in four parts, with no pointer inside, so
 * it is copied, moved, defragged and saved as it is. There is one tag per
 * pair and one length byte per field and per value, and the entries follow
 * back to back, in the order a listpack would keep them:
 *
 *    0        8         8+n              8+3n                      bytes
 *   +--------+---------+----------------+-------------------------+
 *   | header |  tags   |      lens      |          data           |
 *   +--------+---------+----------------+-------------------------+
 *              t0 t1 ..  f0 v0 f1 v1 ..   f0 v0 f1 v1 ..
 *
 * The header is the total bytes (u32), the pair count n (u16), a flags byte
 * and a reserved byte, both 0. HSET user name alice age 30 city paris zip
 * 75001 makes this 48-byte hpack:
 *
 *   header  30 00 00 00 04 00 00 00   bytes 48, count 4, flags 0, reserved 0
 *   tags    5c 3e 8c 19
 *   lens    04 05 03 81 04 05 03 83
 *   data    "name" "alice" "age" 1e "city" "paris" "zip" f9 24 01
 *           0      4       9     12 13     17      22    25       (offsets)
 *
 * ENTRIES
 * -------
 * The length byte of an entry tells a string from an integer, and the bytes
 * the entry takes in the data area:
 *
 *    bit 7  bits 6..0
 *   +-----+-----------+
 *   |  0  |    len    |   a string of len bytes, 0 to 127
 *   +-----+-----------+
 *   |  1  |     w     |   a signed little-endian integer of w bytes, 1 to 8
 *   +-----+-----------+
 *
 * A string is stored as an integer when it is the canonical form of an
 * int64 (the string2ll() rule, the same as a listpack's), in the fewest
 * bytes that hold it, and as a string otherwise. Here as length byte, data:
 *
 *   "30"     81 1e             "128"    82 80 00
 *   "-129"   82 7f ff          "75001"  83 f9 24 01
 *   "007"    03 "007"          "1.5"    03 "1.5"
 *
 * So every field has one stored form, and two fields are the same exactly
 * when their stored forms are: the checks for a repeated field compare bytes
 * and never format an integer. No offset is stored. The data offset of pair
 * i is the sum of the sizes in lens[0..2i), which hpSumLens() adds (16 bytes
 * at a time with SSE2), and a walk (hpPos, the hash iterator) keeps a
 * running offset instead.
 *
 * LOOKUP
 * ------
 * A field's tag is the top byte of the XXH3 hash of its string form, so an
 * integer field has the tag of its decimal string. A lookup hashes the field
 * once, compares the tags (16 at a time with SSE2) and looks only at the
 * pairs whose tag matches, adding up the lens on the way to find their
 * offsets:
 *
 *   hpFind(user, "city"), tag("city") = 8c
 *
 *   tags    5c 3e 8c 19                only pair 2 has tag 8c
 *   lens    04 05 03 81 04 05 03 83
 *           '----+----' |
 *                |      pair 2 at offset 4+5 + 3+1 = 13
 *                lens[0..4) of pairs 0 and 1
 *
 *   data[13..17) is "city": found, index 2, offset 13.
 *
 * When two fields share a tag, both are compared, so a lookup is a linear
 * scan at worst, which is what a listpack does on every lookup. A string
 * over HP_MAX_LEN bytes can't be a field (a canonical integer is shorter),
 * so hpFind() returns without hashing it.
 *
 * APPEND, REPLACE AND DELETE
 * --------------------------
 * A new pair goes at the end. The allocation grows by its two entries and 3
 * bytes, and the data and then the lens move up to make room for its tag and
 * its two length bytes:
 *
 *   append (f2, v2):
 *
 *   [header][t0 t1][l0 l1 l2 l3][f0 v0 f1 v1]
 *   [header][t0 t1 t2][l0 l1 l2 l3 l4 l5][f0 v0 f1 v1 f2 v2]
 *
 * A delete moves every part down, the tags first, and closes the gap, so the
 * pairs stay in insertion order. An overwrite keeps the pair where it is: a
 * value that takes as many bytes is written in place, any other moves the
 * data after it.
 *
 *   delete pair 1:
 *
 *   [header][t0 t1 t2][l0 l1 l2 l3 l4 l5][f0 v0 f1 v1 f2 v2]
 *   [header][t0 t2][l0 l1 l4 l5][f0 v0 f2 v2]
 *
 * HSET looks the field up with hpFindForSet(), which also returns its tag,
 * so the field is hashed once whether it is overwritten or appended.
 *
 * BUILDER
 * -------
 * An HSET of two or more fields on an empty hpack builds it in one pass
 * (hpBuildStart(), hpBuildAdd(), hpBuildFinish()): each field is hashed
 * once, a repeated field keeps its first position and takes the last value,
 * and the hpack is allocated once, at its final size. Up to HP_SCAN_PAIRS
 * pairs a repeat is looked for by scanning the tags. Above that the fields
 * seen so far are chained by tag, newest first, and only the field's chain
 * is compared:
 *
 *   head[t] = 9  -->  next[9] = 4  -->  next[4] = 0xffff (end of chain)
 *
 * The listpack conversion finds repeats the same way, and so does the deep
 * RDB check up to HP_TAG_CHAIN_PAIRS pairs (see RDB AND RESTORE).
 *
 * LISTPACK CONVERSION
 * -------------------
 * A listpack hash becomes an hpack in one walk (hpFromListpackTake()): each
 * entry is validated as it is read, since a listpack loaded without deep
 * sanitization may be corrupt, and each field gets its tag and is checked
 * for a repeat as it comes. An entry never takes more bytes in an hpack than
 * in a listpack, which spends an encoding byte and a backlen byte on it, so
 * the hpack fits in the listpack's size plus a tag per pair and one byte:
 *
 *   HSET small name alice age 30 as a listpack (27 bytes):
 *
 *   1b 00 00 00 04 00  84 "name" 05  85 "alice" 06  83 "age" 04  1e 01  ff
 *   header             each entry: encoding, data, backlen              end
 *
 *   and as an hpack (27 bytes):
 *
 *   1b 00 00 00 02 00 00 00  5c 3e  04 05 03 81  "name" "alice" "age" 1e
 *   header                   tags   lens         data
 *
 * A small hash whose entries are all integers or strings of up to 63 bytes,
 * the common case, takes a faster walk that falls back to the general one
 * for anything else.
 * The hpack is written into the listpack's own allocation, which it rarely
 * outgrows. A listpack that can't be an hpack (a repeated
 * field, an entry over HP_MAX_LEN bytes, too many pairs, corruption) is left
 * as it is. The other way, hpWriteListpack() writes, in one pass into one
 * buffer, the bytes lpAppend() calls would build (lpWriteStringEntry(),
 * lpWriteIntegerEntry()).
 *
 * RDB AND RESTORE
 * ---------------
 * RDB_TYPE_HASH_HPACK saves the blob as it is, tags included, so the tag
 * hash and its seed are part of the format. A load always checks the layout
 * (hpValidateIntegrity()), because every access relies on it: the header,
 * the parts inside the blob, the integer widths and the entry sizes adding
 * up to the data area. Deep sanitization also checks the canonical forms,
 * the tags and that no field repeats. A payload chooses its tags, so above
 * HP_TAG_CHAIN_PAIRS pairs a repeat is looked for by a hash with a random
 * seed instead, as a listpack's deep check does with a dict: about one
 * compare per field, whatever the payload. Without deep sanitization the
 * entries are trusted, as a listpack's are, but the tags are computed again
 * (hpComputeTags()): a wrong saved tag would hide its field from lookups,
 * and an HSET of that field would then add it a second time.
 */

#include <stdlib.h>
#include <string.h>

#include "hpack.h"
#include "zmalloc.h"
#include "listpack.h"
#include "util.h"
#include "redisassert.h"
#include "dict.h" /* dictGenHashFunction(), for the deep RDB check. */

#if defined(__SSE2__)
#include <emmintrin.h>
#endif

/* The tag hash. It needs no strength against collisions: fields with one
 * tag only cost a compare each on a lookup (see LOOKUP above). So it is
 * XXH3, several times cheaper than the siphash of dict.c on short fields.
 * The seed is fixed and part of the RDB format (see RDB AND RESTORE). */
#define XXH_INLINE_ALL
#include "xxhash.h"
#define HP_TAG_SEED 0x9e3779b97f4a7c15ULL

/* -------------------------------------------------------------------------
 * Small helpers
 * ---------------------------------------------------------------------- */

static inline void hpSetBytes(unsigned char *hp, uint32_t v) {
    v = intrev32ifbe(v);
    memcpy(hp, &v, 4);
}

static inline void hpSetCount(unsigned char *hp, unsigned int v) {
    uint16_t x = intrev16ifbe((uint16_t)v);
    memcpy(hp + 4, &x, 2);
}

static inline unsigned char hpTagFor(const unsigned char *s, size_t len) {
    return (unsigned char)(XXH3_64bits_withSeed(s, len, HP_TAG_SEED) >> 56);
}

/* Smallest number of bytes that holds 'v' as a signed integer. */
static inline unsigned int hpIntWidth(int64_t v) {
    for (unsigned int w = 1; w < 8; w++) {
        int64_t lim = (int64_t)1 << (8 * w - 1);
        if (v >= -lim && v < lim) return w;
    }
    return 8;
}

static inline void hpStoreInt(unsigned char *p, int64_t v, unsigned int w) {
    uint64_t u = (uint64_t)v;
    for (unsigned int k = 0; k < w; k++) p[k] = (unsigned char)(u >> (8 * k));
}

/* Sum of the entry sizes lens[a..b). */
static inline size_t hpSumLens(const unsigned char *lens, size_t a, size_t b) {
    size_t sum = 0;
    size_t k = a;
#if defined(__SSE2__)
    if (b - a >= 16) {
        const __m128i mask = _mm_set1_epi8(HP_LEN_MASK);
        const __m128i zero = _mm_setzero_si128();
        __m128i acc = zero;
        for (; k + 16 <= b; k += 16) {
            __m128i v = _mm_and_si128(_mm_loadu_si128((const __m128i *)(lens + k)), mask);
            acc = _mm_add_epi64(acc, _mm_sad_epu8(v, zero));
        }
        uint64_t part[2];
        _mm_storeu_si128((__m128i *)part, acc);
        sum = part[0] + part[1];
    }
#endif
    for (; k < b; k++) sum += lens[k] & HP_LEN_MASK;
    return sum;
}

size_t hpPairOffset(const unsigned char *hp, unsigned int i) {
    return hpSumLens(hpLens(hp), 0, 2 * (size_t)i);
}

const unsigned char *hpEntryString(const unsigned char *hp, unsigned int k, size_t off,
                                   unsigned char *buf, size_t *len)
{
    unsigned char l = hpLens(hp)[k];
    const unsigned char *p = hpData(hp) + off;
    if (l & HP_LEN_INT) {
        *len = ll2string((char *)buf, HP_ENTRY_BUF, hpLoadInt(p, l & HP_LEN_MASK));
        return buf;
    }
    *len = l;
    return p;
}

/* Whether a string is the canonical form of an int64 (the string2ll() rule,
 * the same as lpStringToInt64()), which an hpack stores as an integer. */
static inline int hpIsInt(const unsigned char *s, size_t len, long long *v) {
    return len < LONG_STR_SIZE && string2ll((const char *)s, len, v);
}

/* A canonical int64 is at most LONG_STR_SIZE - 1 bytes, so a string fits an
 * hpack entry exactly when it is at most HP_MAX_LEN bytes. */
static_assert(HP_MAX_LEN >= LONG_STR_SIZE - 1, "a canonical int64 must fit HP_MAX_LEN");

/* String (s, len) the way an hpack stores it: an integer sets e->sval to NULL
 * and e->lval, a string sets e->sval and e->slen. Returns the bytes it takes
 * in the data area. */
static inline unsigned int hpEntryOf(const unsigned char *s, size_t len, listpackEntry *e) {
    long long v;
    if (hpIsInt(s, len, &v)) {
        e->sval = NULL;
        e->slen = 0;
        e->lval = v;
        return hpIntWidth(v);
    }
    assert(len <= HP_MAX_LEN);
    /* A NULL sval means an integer, so an empty string needs a pointer. */
    e->sval = (unsigned char *)(s ? s : (const unsigned char *)"");
    e->slen = (unsigned int)len;
    e->lval = 0;
    return (unsigned int)len;
}

/* Bytes entry 'e' takes in the data area. */
static inline unsigned int hpEntrySize(const listpackEntry *e) {
    return e->sval ? e->slen : hpIntWidth(e->lval);
}

/* Write entry 'e' at 'p'. Returns its lens[] byte. */
static inline unsigned char hpWriteEntry(unsigned char *p, const listpackEntry *e) {
    if (e->sval) {
        memcpy(p, e->sval, e->slen);
        return (unsigned char)e->slen;
    }
    const unsigned int w = hpIntWidth(e->lval);
    hpStoreInt(p, e->lval, w);
    return HP_LEN_INT | w;
}

/* Whether two entries, in hpEntryOf() form, are the same. A canonical
 * integer always has the integer form, so equal strings have equal forms. */
static inline int hpSameEntry(const listpackEntry *a, const listpackEntry *b) {
    if (a->sval == NULL || b->sval == NULL)
        return a->sval == NULL && b->sval == NULL && a->lval == b->lval;
    return a->slen == b->slen && memcmp(a->sval, b->sval, a->slen) == 0;
}

/* Whether entry k, at data offset 'off' of the sections 'lens' and 'data',
 * is 'e'. Takes the sections, not the hpack, so it also works on one whose
 * header is not written yet. */
static inline int hpRawEntryIs(const unsigned char *lens, const unsigned char *data,
                               size_t k, size_t off, const listpackEntry *e)
{
    const unsigned char l = lens[k];
    if (l & HP_LEN_INT) return e->sval == NULL && hpLoadInt(data + off, l & HP_LEN_MASK) == e->lval;
    return e->sval != NULL && l == e->slen && memcmp(data + off, e->sval, l) == 0;
}

/* -------------------------------------------------------------------------
 * Creation
 * ---------------------------------------------------------------------- */

unsigned char *hpNew(void) {
    unsigned char *hp = zmalloc(HP_HDR_SIZE);
    hpSetBytes(hp, HP_HDR_SIZE);
    hpSetCount(hp, 0);
    hp[6] = 0;
    hp[7] = 0;
    return hp;
}

void hpFree(unsigned char *hp) {
    zfree(hp);
}

unsigned char *hpDup(const unsigned char *hp) {
    size_t n = hpBytes(hp);
    unsigned char *copy = zmalloc(n);
    memcpy(copy, hp, n);
    return copy;
}

/* -------------------------------------------------------------------------
 * Lookup
 * ---------------------------------------------------------------------- */

/* The lookup, for a field that may be there. */
static inline long hpFindTagged(const unsigned char *hp, const unsigned char *f, size_t len,
                                unsigned char tag, size_t *offp)
{
    const unsigned int n = hpCount(hp);
    const unsigned char *tags = hpTags(hp);
    const unsigned char *lens = tags + n;
    const unsigned char *data = lens + 2 * (size_t)n;
    const unsigned char *end = hp + hpBytes(hp);
    int isint = -1;
    long long ival = 0;
    size_t scanned = 0; /* Pairs whose sizes are in 'off'. */
    size_t off = 0;

    for (unsigned int base = 0; base < n; base += 16) {
        unsigned int chunk = n - base < 16 ? n - base : 16;
        unsigned int mask;
#if defined(__SSE2__)
        __m128i v;
        if (tags + base + 16 <= end) {
            v = _mm_loadu_si128((const __m128i *)(tags + base));
        } else {
            unsigned char tmp[16] = {0};
            memcpy(tmp, tags + base, chunk);
            v = _mm_loadu_si128((const __m128i *)tmp);
        }
        mask = (unsigned int)_mm_movemask_epi8(_mm_cmpeq_epi8(v, _mm_set1_epi8((char)tag)));
        if (chunk < 16) mask &= (1u << chunk) - 1;
#else
        (void)end;
        mask = 0;
        for (unsigned int k = 0; k < chunk; k++)
            if (tags[base + k] == tag) mask |= 1u << k;
#endif
        while (mask) {
            unsigned int j = base + (unsigned int)__builtin_ctz(mask);
            mask &= mask - 1;
            off += hpSumLens(lens, 2 * scanned, 2 * (size_t)j);
            scanned = j;
            unsigned char l = lens[2 * (size_t)j];
            if (l & HP_LEN_INT) {
                if (isint < 0) isint = hpIsInt(f, len, &ival);
                if (!isint || hpLoadInt(data + off, l & HP_LEN_MASK) != ival) continue;
            } else if (l != len || memcmp(data + off, f, len) != 0) {
                continue;
            }
            if (offp) *offp = off;
            return j;
        }
    }
    return -1;
}

long hpFind(const unsigned char *hp, const unsigned char *f, size_t len, size_t *off) {
    /* No hash for what can't be there. */
    if (hpCount(hp) == 0 || len > HP_MAX_LEN) return -1;
    return hpFindTagged(hp, f, len, hpTagFor(f, len), off);
}

long hpFindForSet(const unsigned char *hp, const unsigned char *f, size_t len,
                  size_t *off, unsigned char *tag)
{
    /* Comparing the fields one by one instead of hashing was measured to pay
     * only for a hot hpack of 4 to 8 fields, and to cost up to 60% on a cold
     * miss, so every lookup hashes. */
    *tag = hpTagFor(f, len);
    if (hpCount(hp) == 0 || len > HP_MAX_LEN) return -1;
    return hpFindTagged(hp, f, len, *tag, off);
}

/* -------------------------------------------------------------------------
 * Writes
 * ---------------------------------------------------------------------- */

unsigned char *hpAppend(unsigned char *hp, const unsigned char *f, size_t flen,
                        const unsigned char *v, size_t vlen, unsigned char tag)
{
    listpackEntry fe, ve;
    const unsigned int fsize = hpEntryOf(f, flen, &fe);
    const unsigned int vsize = hpEntryOf(v, vlen, &ve);
    const unsigned int n = hpCount(hp);
    assert(n < HP_MAX_COUNT);
    const size_t bytes = hpBytes(hp);
    const size_t l = HP_HDR_SIZE + n, m = l + 2 * (size_t)n;
    const size_t datalen = bytes - m;
    const size_t nbytes = bytes + 3 + fsize + vsize;
    assert(nbytes <= UINT32_MAX);

    /* The new pair's bytes are the caller's, never inside 'hp', so the
     * realloc can't move them. Sections move up, the last one first. */
    hp = zrealloc(hp, nbytes);
    memmove(hp + m + 3, hp + m, datalen);
    memmove(hp + l + 1, hp + l, 2 * (size_t)n);
    hp[HP_HDR_SIZE + n] = tag;
    unsigned char *p = hp + m + 3 + datalen;
    hp[l + 1 + 2 * (size_t)n] = hpWriteEntry(p, &fe);
    hp[l + 2 + 2 * (size_t)n] = hpWriteEntry(p + fsize, &ve);
    hpSetBytes(hp, (uint32_t)nbytes);
    hpSetCount(hp, n + 1);
    return hp;
}

/* Replace value i with entry 'e', which takes 'esize' bytes. */
static unsigned char *hpReplaceValueEntry(unsigned char *hp, unsigned int i, size_t off,
                                          const listpackEntry *e, unsigned int esize)
{
    const unsigned int n = hpCount(hp);
    assert(i < n);
    unsigned char *lens = hpLens(hp);
    const size_t voff = off + (lens[2 * (size_t)i] & HP_LEN_MASK);
    const unsigned int osize = lens[2 * (size_t)i + 1] & HP_LEN_MASK;
    const size_t m = HP_HDR_SIZE + 3 * (size_t)n;
    if (esize == osize) {
        lens[2 * (size_t)i + 1] = hpWriteEntry(hp + m + voff, e);
        return hp;
    }
    const size_t bytes = hpBytes(hp);
    const size_t tail = bytes - (m + voff + osize);
    const size_t nbytes = bytes - osize + esize;
    assert(nbytes <= UINT32_MAX);
    if (esize > osize) {
        hp = zrealloc(hp, nbytes);
        memmove(hp + m + voff + esize, hp + m + voff + osize, tail);
    } else {
        memmove(hp + m + voff + esize, hp + m + voff + osize, tail);
        hp = zrealloc(hp, nbytes);
    }
    hpLens(hp)[2 * (size_t)i + 1] = hpWriteEntry(hp + m + voff, e);
    hpSetBytes(hp, (uint32_t)nbytes);
    return hp;
}

unsigned char *hpReplaceValue(unsigned char *hp, unsigned int i, size_t off,
                              const unsigned char *v, size_t vlen)
{
    listpackEntry e;
    const unsigned int esize = hpEntryOf(v, vlen, &e);
    return hpReplaceValueEntry(hp, i, off, &e, esize);
}

unsigned char *hpReplaceValueInt(unsigned char *hp, unsigned int i, size_t off, long long lv) {
    listpackEntry e = {.sval = NULL, .slen = 0, .lval = lv};
    return hpReplaceValueEntry(hp, i, off, &e, hpIntWidth(lv));
}

unsigned char *hpDeleteAt(unsigned char *hp, unsigned int i, size_t off) {
    const unsigned int n = hpCount(hp);
    assert(i < n);
    const size_t bytes = hpBytes(hp);
    const size_t l = HP_HDR_SIZE + n, m = l + 2 * (size_t)n;
    const unsigned char *lens = hp + l;
    const size_t psize = (lens[2 * (size_t)i] & HP_LEN_MASK) + (lens[2 * (size_t)i + 1] & HP_LEN_MASK);
    const unsigned int tail = n - i - 1;
    const size_t l2 = l - 1, m2 = m - 3;
    const size_t nbytes = bytes - 3 - psize;

    /* Every section moves down, so shift them from the first to the last. */
    memmove(hp + HP_HDR_SIZE + i, hp + HP_HDR_SIZE + i + 1, tail);
    memmove(hp + l2, hp + l, 2 * (size_t)i);
    memmove(hp + l2 + 2 * (size_t)i, hp + l + 2 * (size_t)i + 2, 2 * (size_t)tail);
    memmove(hp + m2, hp + m, off);
    memmove(hp + m2 + off, hp + m + off + psize, bytes - m - off - psize);
    hpSetBytes(hp, (uint32_t)nbytes);
    hpSetCount(hp, n - 1);
    return zrealloc(hp, nbytes);
}

/* -------------------------------------------------------------------------
 * Builder
 * ---------------------------------------------------------------------- */

#define HP_STACK_PAIRS 512

/* The fields seen so far in a walk, chained by tag, so a repeat is looked
 * for among the fields with its tag only. Small sets of fields are scanned
 * instead, which saves clearing 'head'. */
typedef struct {
    uint16_t head[256]; /* Last field seen with each tag, 0xffff if none. */
    uint16_t *next;     /* The field seen before it with the same tag. */
    uint16_t stack[HP_STACK_PAIRS];
} hpTagChains;

static void hpTagChainsInit(hpTagChains *tc, unsigned int n) {
    memset(tc->head, 0xff, sizeof(tc->head)); /* 0xffff is no field, as n <= 65535. */
    tc->next = n > HP_STACK_PAIRS ? zmalloc(sizeof(*tc->next) * n) : tc->stack;
}

static inline void hpTagChainsAdd(hpTagChains *tc, unsigned char tag, unsigned int i) {
    tc->next[i] = tc->head[tag];
    tc->head[tag] = (uint16_t)i;
}

static void hpTagChainsFree(hpTagChains *tc) {
    if (tc->next != tc->stack) zfree(tc->next);
}

/* Up to this many pairs, a repeat is looked for by scanning the tags. */
#define HP_SCAN_PAIRS 16

struct hpBuilder {
    listpackEntry *fields, *values;
    unsigned char *tags;
    /* Above HP_SCAN_PAIRS pairs, the fields chained by tag as in
     * hpTagChains, else NULL. */
    uint16_t *head, *next;
    size_t data; /* Bytes of the entries so far. */
    unsigned int max, count;
};

hpBuilder *hpBuildStart(unsigned int n) {
    assert(n <= HP_MAX_COUNT);
    /* One allocation: the builder, the entries, the chains if any, the tags. */
    const size_t chains = n > HP_SCAN_PAIRS ? sizeof(uint16_t) * (256 + (size_t)n) : 0;
    hpBuilder *b = zmalloc(sizeof(*b) + 2 * sizeof(listpackEntry) * (size_t)n + chains + n);
    unsigned char *p = (unsigned char *)(b + 1);
    b->fields = (listpackEntry *)p;
    p += sizeof(listpackEntry) * (size_t)n;
    b->values = (listpackEntry *)p;
    p += sizeof(listpackEntry) * (size_t)n;
    b->head = b->next = NULL;
    if (chains) {
        b->head = (uint16_t *)p;
        b->next = b->head + 256;
        memset(b->head, 0xff, sizeof(uint16_t) * 256); /* 0xffff is no field. */
        p += chains;
    }
    b->tags = p;
    b->data = 0;
    b->max = n;
    b->count = 0;
    return b;
}

void hpBuildAdd(hpBuilder *b, const unsigned char *f, size_t flen,
                const unsigned char *v, size_t vlen)
{
    listpackEntry fe;
    const unsigned int fsize = hpEntryOf(f, flen, &fe);
    const unsigned char tag = hpTagFor(f, flen);
    long found = -1;
    if (b->head) {
        for (uint16_t j = b->head[tag]; j != 0xffff; j = b->next[j]) {
            if (hpSameEntry(&b->fields[j], &fe)) {
                found = j;
                break;
            }
        }
    } else {
        for (unsigned int j = 0; j < b->count; j++) {
            if (b->tags[j] == tag && hpSameEntry(&b->fields[j], &fe)) {
                found = j;
                break;
            }
        }
    }
    if (found >= 0) {
        /* The field keeps its first position and takes the last value. */
        b->data -= hpEntrySize(&b->values[found]);
        b->data += hpEntryOf(v, vlen, &b->values[found]);
        return;
    }
    assert(b->count < b->max);
    const unsigned int i = b->count++;
    b->fields[i] = fe;
    b->tags[i] = tag;
    b->data += fsize + hpEntryOf(v, vlen, &b->values[i]);
    if (b->head) {
        b->next[i] = b->head[tag];
        b->head[tag] = (uint16_t)i;
    }
}

unsigned int hpBuildCount(const hpBuilder *b) {
    return b->count;
}

unsigned char *hpBuildFinish(hpBuilder *b) {
    const unsigned int n = b->count;
    const size_t nbytes = HP_HDR_SIZE + 3 * (size_t)n + b->data;
    unsigned char *hp = zmalloc(nbytes);
    hpSetBytes(hp, (uint32_t)nbytes);
    hpSetCount(hp, n);
    hp[6] = hp[7] = 0;
    memcpy(hpTags(hp), b->tags, n);
    unsigned char *lens = hpLens(hp), *p = hpData(hp);
    for (unsigned int i = 0; i < n; i++) {
        lens[2 * i] = hpWriteEntry(p, &b->fields[i]);
        p += lens[2 * i] & HP_LEN_MASK;
        lens[2 * i + 1] = hpWriteEntry(p, &b->values[i]);
        p += lens[2 * i + 1] & HP_LEN_MASK;
    }
    zfree(b);
    return hp;
}

/* -------------------------------------------------------------------------
 * Listpack conversion
 * ---------------------------------------------------------------------- */

/* Read and validate the next listpack entry into 'e', in hpEntryOf() form.
 * Returns its size in an hpack, or -1 if the entry is corrupt, missing, or
 * too long for an hpack. */
static inline int hpReadListpackEntry(unsigned char *lp, unsigned char **p, size_t lpbytes,
                                      listpackEntry *e)
{
    unsigned char *vstr = NULL; /* Always set: p is an entry, not the end. */
    unsigned int vlen = 0;
    long long vll = 0;
    unsigned char *q = *p;
    if (q == NULL || *q == 0xFF) return -1;

    /* The two shortest encodings, which small hashes are mostly made of,
     * checked as lpValidateNext() does: the entry and its one-byte backlen
     * end at the terminator at the latest, and the backlen is the entry's
     * size. 'q' is at least LP_HDR_SIZE into the listpack and before its
     * last byte, as the walk starts at the first entry and stops at the
     * terminator. */
    const unsigned char *last = lp + lpbytes - 1;
    if ((q[0] & 0x80) == 0) { /* 7-bit unsigned integer: 1 byte. */
        if (q + 2 > last || q[1] != 1) return -1;
        *p = q + 2;
        e->sval = NULL;
        e->slen = 0;
        e->lval = q[0];
        return 1;
    }
    if ((q[0] & 0xC0) == 0x80) { /* String of up to 63 bytes: 1 + len bytes. */
        const unsigned int len = q[0] & 0x3F;
        if (q + 2 + len > last || q[1 + len] != 1 + len) return -1;
        *p = q + 2 + len;
        return (int)hpEntryOf(q + 1, len, e);
    }

    if (!lpValidateNextValue(lp, p, lpbytes, &vstr, &vlen, &vll)) return -1;
    if (vstr) {
        /* A canonical integer is stored as one, like a listpack would. */
        if (vlen > HP_MAX_LEN) return -1;
        return (int)hpEntryOf(vstr, vlen, e);
    }
    e->sval = NULL;
    e->slen = 0;
    e->lval = vll;
    return (int)hpIntWidth(vll);
}

/* The upper bound of the hpack made of 'lp', or 0 if the
 * listpack can't be one (an odd or too high entry count). Sets *np to the
 * pairs. An hpack entry takes no more than its listpack entry (one length
 * byte against a header and a backlen of at least one byte each), so the
 * listpack size plus a tag per pair and the longer header is enough. */
static size_t hpListpackConvBound(unsigned char *lp, unsigned int *np) {
    const size_t lpbytes = lpBytes(lp);
    unsigned char *p;
    unsigned long entries = 0;

    /* Every entry is validated by the writer: a listpack loaded without deep
     * sanitization may be corrupt, and must stay a listpack then, not assert
     * here. The header count sizes the walk; a listpack too long for it is
     * counted first. */
    const unsigned int hdrcount = (unsigned int)lp[4] | ((unsigned int)lp[5] << 8);
    if (hdrcount != UINT16_MAX) {
        entries = hdrcount;
    } else {
        p = lpValidateFirst(lp);
        while (p && *p != 0xFF) {
            unsigned char *q = p;
            if (!lpValidateNext(lp, &q, lpbytes)) return 0;
            entries++;
            p = q;
        }
    }
    if (entries % 2 || entries / 2 > HP_MAX_COUNT) return 0;
    const unsigned int n = entries / 2;
    const size_t bound = lpbytes + n + 1;
    if (bound < HP_HDR_SIZE + 3 * (size_t)n) return 0; /* Count past the end. */
    *np = n;
    return bound;
}

/* Write the hpack of 'lp', which has 'n' pairs, into 'hp', 'bound' bytes
 * from hpListpackConvBound(). One walk checks and writes everything: each
 * entry is validated and read in one step, and each field gets its tag and
 * is checked for a repeat as it comes. Returns the hpack's size, or 0 if
 * the listpack can't be an hpack. */
static size_t hpWriteFromListpack(unsigned char *lp, unsigned int n, unsigned char *hp, size_t bound) {
    const size_t lpbytes = lpBytes(lp);
    unsigned char *p;
    unsigned char *tags = hp + HP_HDR_SIZE, *lens = tags + n, *data = lens + 2 * (size_t)n;
    hpTagChains chains;
    uint32_t stack_offs[HP_STACK_PAIRS];
    uint32_t *offs = NULL;
    const int chained = n > HP_SCAN_PAIRS;
    if (chained) {
        hpTagChainsInit(&chains, n);
        offs = n > HP_STACK_PAIRS ? zmalloc(sizeof(*offs) * n) : stack_offs;
    }
    size_t off = 0;
    int ok = 0;

    p = lpValidateFirst(lp);
    for (unsigned int i = 0; i < n; i++) {
        listpackEntry fe, ve;
        /* The field. A count higher than the entries is corruption. */
        int fsize = hpReadListpackEntry(lp, &p, lpbytes, &fe);
        if (fsize < 0) goto done;
        unsigned char ibuf[LONG_STR_SIZE];
        const unsigned char *fs = fe.sval;
        size_t fl = fe.slen;
        if (!fs) {
            fl = ll2string((char *)ibuf, sizeof(ibuf), fe.lval);
            fs = ibuf;
        }
        const unsigned char tag = hpTagFor(fs, fl);

        /* A field must not repeat. The earlier fields are read back from
         * the hpack being written. */
        if (chained) {
            for (uint16_t j = chains.head[tag]; j != 0xffff; j = chains.next[j])
                if (hpRawEntryIs(lens, data, 2 * (size_t)j, offs[j], &fe)) goto done;
            hpTagChainsAdd(&chains, tag, i);
            offs[i] = (uint32_t)off;
        } else {
            size_t joff = 0;
            for (unsigned int j = 0; j < i; j++) {
                if (tags[j] == tag && hpRawEntryIs(lens, data, 2 * (size_t)j, joff, &fe)) goto done;
                joff += (lens[2 * j] & HP_LEN_MASK) + (lens[2 * j + 1] & HP_LEN_MASK);
            }
        }

        /* The value. */
        int vsize = hpReadListpackEntry(lp, &p, lpbytes, &ve);
        if (vsize < 0) goto done;
        /* Can't overflow 'bound' (see above), but a corrupt listpack must
         * not make it write past the end either way. */
        if ((size_t)(data - hp) + off + fsize + vsize > bound) goto done;
        tags[i] = tag;
        lens[2 * i] = hpWriteEntry(data + off, &fe);
        off += fsize;
        lens[2 * i + 1] = hpWriteEntry(data + off, &ve);
        off += vsize;
    }
    /* So is a count lower than the entries. */
    if (p == NULL || *p == 0xFF) ok = 1;

done:
    if (chained) {
        hpTagChainsFree(&chains);
        if (offs != stack_offs) zfree(offs);
    }
    if (!ok) return 0;
    const size_t nbytes = (size_t)(data - hp) + off;
    hpSetBytes(hp, (uint32_t)nbytes);
    hpSetCount(hp, n);
    hp[6] = hp[7] = 0;
    return nbytes;
}

/* Written on the stack up to this size, then copied where it goes. */
#define HP_CONV_STACK 4096

/* The fast writer takes the common small hash: up to HP_FAST_PAIRS pairs
 * whose entries are all integers or strings of up to 63 bytes, the
 * listpack's shortest string encoding. Anything else, a repeated field
 * and corruption included, makes it return 0 and is left to the general
 * writer, which decides. It writes into the HP_CONV_STACK buffer, which such
 * entries can't overflow, corrupt or not, so the walk checks only that each
 * entry ends before the terminator. It doesn't read the backlens, which the
 * hpack doesn't keep. A RESTORE of an older payload runs it on every call:
 * on a hash of 3 short pairs it takes half the instructions of the general
 * writer. */
#define HP_FAST_PAIRS 16
#define HP_FAST_SLACK 16 /* A copy may write this many bytes past an entry. */
static_assert(HP_HDR_SIZE + 3 * HP_FAST_PAIRS + 2 * HP_FAST_PAIRS * 63 + HP_FAST_SLACK <=
              HP_CONV_STACK, "the stack buffer must hold the fast writer's output");

/* hpTagFor() with XXH3's short path inline: XXH3_64bits_withSeed() returns
 * the same hash for up to 16 bytes, through a call and a dispatch on the
 * length. */
static inline unsigned char hpFastTag(const unsigned char *s, size_t len) {
    if (likely(len <= 16))
        return (unsigned char)(XXH3_len_0to16_64b(s, len, XXH3_kSecret, HP_TAG_SEED) >> 56);
    return hpTagFor(s, len);
}

/* The decimal form of 'v', -9999 to 9999, at 'buf', as ll2string() writes
 * it. Returns its length. */
static inline unsigned int hpSmallIntString(int v, unsigned char *buf) {
    unsigned char *p = buf;
    unsigned int u = (unsigned int)v;
    if (v < 0) {
        *p++ = '-';
        u = (unsigned int)-v;
    }
    if (u >= 1000) {
        *p++ = '0' + u / 1000;
        u %= 1000;
        goto hundreds;
    }
    if (u >= 100) {
hundreds:
        *p++ = '0' + u / 100;
        u %= 100;
        goto tens;
    }
    if (u >= 10) {
tens:
        *p++ = '0' + u / 10;
        u %= 10;
    }
    *p++ = '0' + u;
    return (unsigned int)(p - buf);
}

/* Read the integer entry at *pp, before the terminator at 'last', and move
 * *pp past it. Returns 0 for any other entry, the terminator included. */
static inline int hpFastInt(const unsigned char **pp, const unsigned char *last, int64_t *v) {
    const unsigned char *q = *pp;
    const unsigned int b = q[0];
    if (b < 0x80) { /* 7-bit unsigned integer, and its backlen. */
        if (q + 2 > last) return 0;
        *v = b;
        *pp = q + 2;
        return 1;
    }
    if ((b & 0xE0) == 0xC0) { /* 13-bit signed integer, and its backlen. */
        if (q + 3 > last) return 0;
        const int x = (int)(((b & 0x1F) << 8) | q[1]);
        *v = x >= (1 << 12) ? x - (1 << 13) : x;
        *pp = q + 3;
        return 1;
    }
    /* 0xF1 to 0xF4: a 16, 24, 32 or 64-bit signed little-endian integer,
     * and its backlen. */
    static const unsigned char width[4] = {2, 3, 4, 8};
    if (b < 0xF1 || b > 0xF4) return 0;
    const unsigned int w = width[b - 0xF1];
    if (q + w + 2 > last) return 0;
    *v = hpLoadInt(q + 1, w);
    *pp = q + w + 2;
    return 1;
}

/* Write integer 'v' at 'd' in its smallest width. Returns its lens[] byte. */
static inline unsigned char hpFastWriteInt(unsigned char *d, int64_t v) {
    const unsigned int w = hpIntWidth(v);
    hpStoreInt(d, v, w);
    return HP_LEN_INT | w;
}

/* Write the listpack string (s, len), at most 63 bytes, at 'd' the way an
 * hpack stores it, and return its lens[] byte. It is an integer if it is the
 * canonical form of an int64, which a listpack written by Redis never holds
 * as a string but a payload can, so only a string that starts with '-' or a
 * digit is parsed. The one compare also takes '.' and '/', which aren't
 * numbers, and reads the backlen (1) of an empty string, which it rejects.
 * A string with 8 or 16 bytes after its start, before the end of the
 * listpack 'end', is copied with one move of that size: the extra bytes go
 * where the next entries go, or into HP_FAST_SLACK. */
static inline unsigned char hpFastWriteString(unsigned char *d, const unsigned char *s,
                                              unsigned int len, const unsigned char *end)
{
    long long v;
    if (unlikely((unsigned char)(s[0] - '-') <= '9' - '-') && hpIsInt(s, len, &v))
        return hpFastWriteInt(d, v);
    if (len <= 8 && s + 8 <= end) {
        uint64_t x;
        memcpy(&x, s, 8);
        memcpy(d, &x, 8);
    } else if (len <= 16 && s + 16 <= end) {
        unsigned char x[16];
        memcpy(x, s, 16);
        memcpy(d, x, 16);
    } else {
        memcpy(d, s, len);
    }
    return (unsigned char)len;
}

/* Whether field i, just written at 'd' with lens[] byte 'lf' and tag 'tag',
 * repeats one of the fields before it. The stored forms are canonical, so a
 * repeat has the same tag, length byte and bytes. Called only when a field's
 * tag was seen before. */
static __attribute__((noinline)) int
hpFastRepeat(const unsigned char *tags, const unsigned char *lens, const unsigned char *data,
             unsigned int i, unsigned char tag, unsigned char lf, const unsigned char *d)
{
    for (unsigned int j = 0; j < i; j++) {
        if (tags[j] == tag && lens[2 * j] == lf &&
            memcmp(data + hpSumLens(lens, 0, 2 * (size_t)j), d, lf & HP_LEN_MASK) == 0)
            return 1;
    }
    return 0;
}

static inline size_t hpLpBytes(const unsigned char *lp) {
    return (size_t)lp[0] | ((size_t)lp[1] << 8) | ((size_t)lp[2] << 16) | ((size_t)lp[3] << 24);
}

/* The fast writer (see above), into the HP_CONV_STACK buffer 'hp'. Returns
 * the hpack's size, or 0 if the general writer must decide. Out of line on
 * purpose: inlined into hpFromListpackTake(), 'hp' is its stack buffer, and
 * with _FORTIFY_SOURCE=3, the default of Ubuntu's GCC, the compiler then
 * keeps the bytes left in the buffer up to date at every step of the walk,
 * for the checked copies: 10% more instructions on 3 pairs, 90% on 50. */
static __attribute__((noinline)) size_t
hpWriteFromListpackFast(const unsigned char *lp, unsigned int n, unsigned char *hp) {
    const unsigned char *end = lp + hpLpBytes(lp), *last = end - 1;
    const unsigned char *p = lp + 6; /* After the listpack header. */
    unsigned char *tags = hp + HP_HDR_SIZE, *lens = tags + n, *data = lens + 2 * (size_t)n;
    unsigned char *d = data;
    uint64_t seen[4] = {0, 0, 0, 0}; /* The tags so far, a bit each. */

    for (unsigned int i = 0; i < n; i++) {
        unsigned char tag, lf, lv;
        int64_t v;

        /* The field, and the tag of its string form. A listpack string is
         * that form even when it is stored as an integer. */
        unsigned int b = p[0];
        if ((b & 0xC0) == 0x80) { /* String of up to 63 bytes. */
            const unsigned int l = b & 0x3F;
            const unsigned char *s = p + 1;
            p = s + l + 1; /* After its backlen. */
            if (p > last) return 0;
            tag = hpFastTag(s, l);
            lf = hpFastWriteString(d, s, l, end);
        } else {
            if (!hpFastInt(&p, last, &v)) return 0;
            unsigned char buf[HP_ENTRY_BUF];
            const size_t len = v >= -9999 && v <= 9999 ? hpSmallIntString((int)v, buf)
                                                       : (size_t)ll2string((char *)buf, sizeof(buf), v);
            tag = hpTagFor(buf, len);
            lf = hpFastWriteInt(d, v);
        }
        const uint64_t bit = (uint64_t)1 << (tag & 63);
        if (unlikely(seen[tag >> 6] & bit) && hpFastRepeat(tags, lens, data, i, tag, lf, d))
            return 0;
        seen[tag >> 6] |= bit;
        tags[i] = tag;
        lens[2 * i] = lf;
        d += lf & HP_LEN_MASK;

        /* The value. */
        b = p[0];
        if ((b & 0xC0) == 0x80) {
            const unsigned int l = b & 0x3F;
            const unsigned char *s = p + 1;
            p = s + l + 1;
            if (p > last) return 0;
            lv = hpFastWriteString(d, s, l, end);
        } else {
            if (!hpFastInt(&p, last, &v)) return 0;
            lv = hpFastWriteInt(d, v);
        }
        lens[2 * i + 1] = lv;
        d += lv & HP_LEN_MASK;
    }
    if (*p != 0xFF) return 0; /* More entries than the header count. */
    const size_t nbytes = (size_t)(d - hp);
    hpSetBytes(hp, (uint32_t)nbytes);
    hpSetCount(hp, n);
    hp[6] = hp[7] = 0;
    return nbytes;
}

unsigned char *hpFromListpackTake(unsigned char *lp) {
    unsigned char stackbuf[HP_CONV_STACK];
    unsigned int n;
    const size_t bound = hpListpackConvBound(lp, &n);
    if (bound == 0) return NULL;
    unsigned char *buf = stackbuf;
    size_t nbytes = n <= HP_FAST_PAIRS ? hpWriteFromListpackFast(lp, n, buf) : 0;
    if (nbytes == 0) {
        if (bound > sizeof(stackbuf)) buf = zmalloc(bound);
        nbytes = hpWriteFromListpack(lp, n, buf, bound);
        if (nbytes == 0) {
            if (buf != stackbuf) zfree(buf);
            return NULL;
        }
    }
    /* Into the listpack's own allocation, which an hpack rarely outgrows.
     * It shrinks only when it would leave a size class: classes are at
     * least 16 bytes apart up to 128 bytes and wider above, so less than 16
     * bytes left over never frees anything, and a realloc call costs as much
     * as the rest of a small conversion. A listpack is allocated at its size
     * (the RDB loader allocates exactly the bytes it reads), so an hpack that
     * rounds up to the same multiple of 16 is in its size class, and the
     * allocator isn't asked. */
    const size_t lpbytes = hpLpBytes(lp);
    if (nbytes > lpbytes) lp = zrealloc(lp, nbytes);
    memcpy(lp, buf, nbytes);
    if (nbytes < lpbytes && (nbytes + 15) / 16 != (lpbytes + 15) / 16 &&
        zmalloc_usable_size(lp) - nbytes >= 16)
        lp = zrealloc(lp, nbytes);
    if (buf != stackbuf) zfree(buf);
    return lp;
}

unsigned char *hpFromListpackLoad(unsigned char *lp, size_t size, size_t max_pairs) {
    /* lpValidateIntegrity() without deep: the header can be read, its size
     * is the allocation's, and the last byte is the terminator. */
    if (size < 7 || hpLpBytes(lp) != size || lp[size - 1] != 0xFF) return NULL;
    const unsigned int count = (unsigned int)lp[4] | ((unsigned int)lp[5] << 8);
    if (count == 0 || count == UINT16_MAX || count / 2 > max_pairs) return NULL;
    return hpFromListpackTake(lp);
}

/* hpWriteListpack() writes the listpack hpToListpack() returns into 'buf',
 * which must hold hpListpackBound() bytes, and returns its size. A string
 * entry takes its bytes plus at most LP_WRITE_STRING_MAX(0), an integer
 * entry at most LP_WRITE_INTEGER_MAX, which is no more. */
static_assert(LP_WRITE_INTEGER_MAX <= LP_WRITE_STRING_MAX(0),
              "an integer entry must fit the bound of an empty string entry");

static size_t hpListpackBound(const unsigned char *hp) {
    const size_t datalen = hpBytes(hp) - (size_t)(hpData(hp) - hp);
    return LP_WRITE_START + 1 + datalen + 2 * (size_t)hpCount(hp) * LP_WRITE_STRING_MAX(0);
}

static size_t hpWriteListpack(const unsigned char *hp, unsigned char *buf) {
    const unsigned int n = hpCount(hp);
    const unsigned char *lens = hpLens(hp), *dp = hpData(hp);
    unsigned char *p = buf + LP_WRITE_START;
    for (unsigned int k = 0; k < 2 * n; k++) {
        const unsigned char l = lens[k];
        const unsigned int sz = l & HP_LEN_MASK;
        if (l & HP_LEN_INT) p = lpWriteIntegerEntry(p, hpLoadInt(dp, sz));
        else p = lpWriteStringEntry(p, dp, sz);
        dp += sz;
    }
    return lpWriteFinish(buf, p, 2 * (unsigned long)n);
}

unsigned char *hpToListpack(const unsigned char *hp) {
    unsigned char *lp = zmalloc(hpListpackBound(hp));
    size_t bytes = hpWriteListpack(hp, lp);
    return zrealloc(lp, bytes);
}

/* -------------------------------------------------------------------------
 * Checks shared by the RDB loader and the debug self-check
 * ---------------------------------------------------------------------- */

/* The layout of an hpack of 'size' bytes, at least HP_HDR_SIZE: the header,
 * every section inside the blob, integer entries 1 to 8 bytes wide and entry
 * sizes that fill the data area exactly. Returns NULL if it is valid, else
 * what is wrong. */
static const char *hpCheckLayout(const unsigned char *hp, size_t size) {
    if (hpBytes(hp) != size) return "bytes do not match the size";
    if (hp[6] != 0 || hp[7] != 0) return "flags not zero";
    const unsigned int n = hpCount(hp);
    const size_t fixed = HP_HDR_SIZE + 3 * (size_t)n;
    if (fixed > size) return "sections past the end";
    const unsigned char *lens = hpLens(hp);
    for (size_t k = 0; k < 2 * (size_t)n; k++) {
        const unsigned int w = lens[k] & HP_LEN_MASK;
        if ((lens[k] & HP_LEN_INT) && (w < 1 || w > 8)) return "bad integer width";
    }
    if (hpSumLens(lens, 0, 2 * (size_t)n) != size - fixed) return "entry sizes do not add up";
    return NULL;
}

/* Whether the entry with lens[] byte 'l', whose bytes are at 'p', is stored
 * the way hpEntryOf() stores it: an integer in its smallest width, a string
 * only when it is not the canonical form of an int64. */
static inline int hpEntryCanonical(const unsigned char *p, unsigned char l) {
    const unsigned int sz = l & HP_LEN_MASK;
    long long v;
    if (l & HP_LEN_INT) return hpIntWidth(hpLoadInt(p, sz)) == sz;
    return !hpIsInt(p, sz, &v);
}

/* -------------------------------------------------------------------------
 * RDB loading
 * ---------------------------------------------------------------------- */

/* Up to this many pairs, the deep check looks for a repeated field in the
 * chain of its tag, and above it in a chain by a keyed hash (see
 * hpValidateIntegrity()). One chain of all the fields takes n * (n - 1) / 2
 * compares, 8128 here. */
#define HP_TAG_CHAIN_PAIRS 128

int hpValidateIntegrity(const unsigned char *hp, size_t size, int deep) {
    /* The header and the sections inside the blob: every access relies on
     * them. A shallow check stops here and trusts the entries, as a
     * listpack's does. */
    if (size < HP_HDR_SIZE || hpCheckLayout(hp, size) != NULL) return 0;
    if (!deep) return 1;
    const unsigned int n = hpCount(hp);
    const unsigned char *tags = hpTags(hp), *lens = hpLens(hp), *data = hpData(hp);

    /* No repeated field. Up to HP_TAG_CHAIN_PAIRS pairs a repeat is looked
     * for in its tag's chain, as the listpack conversion does. Above that
     * the tags can't be relied on to spread the fields: they are 8 bits of a
     * hash whose seed is part of the format, so a payload can give every
     * field the same tag, and one chain of 65535 fields takes 2 billion
     * compares. The fields are chained instead by the hash of dict.c, whose
     * seed is random, into at least as many chains as pairs. */
    hpTagChains chains;
    hpTagChainsInit(&chains, n);
    uint16_t *head = chains.head;
    size_t mask = 0xff;
    if (n > HP_TAG_CHAIN_PAIRS) {
        while (mask + 1 < n) mask = mask << 1 | 1;
        head = zmalloc(sizeof(*head) * (mask + 1));
        memset(head, 0xff, sizeof(*head) * (mask + 1)); /* 0xffff is no field. */
    }
    uint32_t stack_offs[HP_STACK_PAIRS];
    uint32_t *offs = n > HP_STACK_PAIRS ? zmalloc(sizeof(*offs) * n) : stack_offs;
    size_t off = 0;
    int valid = 0;

    for (unsigned int i = 0; i < n; i++) {
        const unsigned char lf = lens[2 * i], lv = lens[2 * i + 1];
        const unsigned char tag = tags[i];
        /* The canonical forms hpWriteEntry() writes, and the tags. */
        if (!hpEntryCanonical(data + off, lf) ||
            !hpEntryCanonical(data + off + (lf & HP_LEN_MASK), lv))
            goto done;
        unsigned char buf[HP_ENTRY_BUF];
        size_t slen;
        const unsigned char *s = hpEntryString(hp, 2 * i, off, buf, &slen);
        if (tag != hpTagFor(s, slen)) goto done;
        /* With canonical forms and right tags, a repeat is the same entry,
         * length byte and bytes, in the same chain: the stored forms are
         * hashed and compared, with no integer formatting. */
        const unsigned int fsize = lf & HP_LEN_MASK;
        const size_t c = head == chains.head
                             ? tag
                             : (size_t)(dictGenHashFunction(data + off, fsize) ^ lf) & mask;
        for (uint16_t j = head[c]; j != 0xffff; j = chains.next[j]) {
            if (lens[2 * (size_t)j] == lf &&
                memcmp(data + offs[j], data + off, fsize) == 0) goto done;
        }
        chains.next[i] = head[c];
        head[c] = (uint16_t)i;
        offs[i] = (uint32_t)off;
        off += fsize + (lv & HP_LEN_MASK);
    }
    valid = 1;

done:
    if (head != chains.head) zfree(head);
    hpTagChainsFree(&chains);
    if (offs != stack_offs) zfree(offs);
    return valid;
}

void hpComputeTags(unsigned char *hp) {
    const unsigned int n = hpCount(hp);
    unsigned char *tags = hpTags(hp);
    const unsigned char *lens = hpLens(hp);
    size_t off = 0;
    for (unsigned int i = 0; i < n; i++) {
        unsigned char buf[HP_ENTRY_BUF];
        size_t slen;
        const unsigned char *s = hpEntryString(hp, 2 * i, off, buf, &slen);
        tags[i] = hpTagFor(s, slen);
        off += (lens[2 * i] & HP_LEN_MASK) + (lens[2 * i + 1] & HP_LEN_MASK);
    }
}

/* -------------------------------------------------------------------------
 * Self-check
 * ---------------------------------------------------------------------- */

/* Returns 1 if valid, else 0 and sets *err. */
static int hpValidate(const unsigned char *hp, const char **err) {
#define HP_FAIL(msg) do { if (err) *err = (msg); return 0; } while (0)
    const size_t bytes = hpBytes(hp);
    if (bytes < HP_HDR_SIZE) HP_FAIL("bytes below header size");
    const char *layout = hpCheckLayout(hp, bytes);
    if (layout) HP_FAIL(layout);
    const unsigned int n = hpCount(hp);
    const unsigned char *tags = hpTags(hp), *lens = hpLens(hp), *data = hpData(hp);
    size_t off = 0;
    for (unsigned int i = 0; i < n; i++) {
        const unsigned char lf = lens[2 * i], lv = lens[2 * i + 1];
        if (!hpEntryCanonical(data + off, lf) ||
            !hpEntryCanonical(data + off + (lf & HP_LEN_MASK), lv))
            HP_FAIL("entry not in its canonical form");
        unsigned char buf[HP_ENTRY_BUF];
        size_t slen, foff = 0;
        const unsigned char *s = hpEntryString(hp, 2 * i, off, buf, &slen);
        if (tags[i] != hpTagFor(s, slen)) HP_FAIL("tag mismatch");
        if (hpFind(hp, s, slen, &foff) != (long)i || foff != off) HP_FAIL("field lookup mismatch");
        off += (lf & HP_LEN_MASK) + (lv & HP_LEN_MASK);
    }
    return 1;
#undef HP_FAIL
}

void hpVerify(const unsigned char *hp) {
    const char *err = NULL;
    if (!hpValidate(hp, &err)) {
        _serverAssert(err, __FILE__, __LINE__);
    }
}
