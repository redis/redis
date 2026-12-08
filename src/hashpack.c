/* hashpack.c -- a compact encoding for small hashes and small sorted sets.
 * See hashpack.h for the layout and the API.
 *
 * Copyright (c) 2026-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "hashpack.h"
#include "zmalloc.h"
#include "listpack.h"
#include "util.h"
#include "redisassert.h"
#include "dict.h" /* dictGenHashFunction(), dictHashFunctionSeed64(). */
#include "fast_float_strtod.h"

#if defined(__SSE2__)
#include <emmintrin.h>
#endif

/* Each kind has its own code: an exported function of a kind, such as
 * hashpackFind_hash(), calls a body written once for both, such as
 * findImpl(), with its kind as a constant, and the compiler folds the other
 * kind's branches away. A function that isn't on a hot path, such as
 * hashpackToListpack(), takes the kind at run time and calls the body of
 * that kind.
 *
 * How the shared helpers below are inlined matters on the hot paths. With
 * LTO, GCC weighs inlining against one growth budget for the whole server,
 * so a helper can stop being inlined when unrelated code changes: with
 * plain static inline helpers shared by two files, HSET ran about 3% more
 * instructions. They are small, so they are always inlined
 * (HASHPACK_INLINE, see hashpack.h).
 *
 * hashpackEntryOf() is the exception: always inlined, it makes
 * hashpackReplaceValue() too big to be inlined into hashTypeSet() (about 2%
 * on HSET). It is plain static inline with HASHPACK_NO_ICF instead: LTO's
 * identical code folding would otherwise merge its copies into one function,
 * which it then stops inlining. no_icf is a GCC attribute; other compilers
 * get none. */
#if defined(__has_attribute)
#if __has_attribute(no_icf)
#define HASHPACK_NO_ICF __attribute__((no_icf))
#endif
#endif
#ifndef HASHPACK_NO_ICF
#define HASHPACK_NO_ICF
#endif

/* =========================================================================
 * Shared helpers
 * ========================================================================= */

/* -------------------------------------------------------------------------
 * Header
 * ---------------------------------------------------------------------- */

HASHPACK_INLINE void hashpackSetBytes(unsigned char *pk, uint32_t v) {
    v = intrev32ifbe(v);
    memcpy(pk, &v, 4);
}

HASHPACK_INLINE void hashpackSetCount(unsigned char *pk, unsigned int v) {
    uint16_t x = intrev16ifbe((uint16_t)v);
    memcpy(pk + 4, &x, 2);
}

/* -------------------------------------------------------------------------
 * Entries
 * ---------------------------------------------------------------------- */

/* Smallest number of bytes that holds 'v' as a signed integer. */
HASHPACK_INLINE unsigned int hashpackIntWidth(int64_t v) {
    for (unsigned int w = 1; w < 8; w++) {
        int64_t lim = (int64_t)1 << (8 * w - 1);
        if (v >= -lim && v < lim) return w;
    }
    return 8;
}

HASHPACK_INLINE void hashpackStoreInt(unsigned char *p, int64_t v, unsigned int w) {
    uint64_t u = (uint64_t)v;
    for (unsigned int k = 0; k < w; k++) p[k] = (unsigned char)(u >> (8 * k));
}

/* Whether a string is the canonical form of an int64 (the string2ll() rule,
 * the same as lpStringToInt64()), which a hashpack stores as an integer. */
HASHPACK_INLINE int hashpackIsInt(const unsigned char *s, size_t len, long long *v) {
    return len < LONG_STR_SIZE && string2ll((const char *)s, len, v);
}

/* A canonical int64 is at most LONG_STR_SIZE - 1 bytes, so a string fits a
 * hashpack entry exactly when it is at most HASHPACK_MAX_LEN bytes. */
static_assert(HASHPACK_MAX_LEN >= LONG_STR_SIZE - 1, "a canonical int64 must fit HASHPACK_MAX_LEN");

/* String (s, len) the way a hashpack stores it: an integer sets e->sval to NULL
 * and e->lval, a string sets e->sval and e->slen. Returns the bytes it takes
 * in the data area. */
HASHPACK_INLINE unsigned int entryOfBody(const unsigned char *s, size_t len, listpackEntry *e) {
    long long v;
    if (hashpackIsInt(s, len, &v)) {
        e->sval = NULL;
        e->slen = 0;
        e->lval = v;
        return hashpackIntWidth(v);
    }
    assert(len <= HASHPACK_MAX_LEN);
    /* A NULL sval means an integer, so an empty string needs a pointer. */
    e->sval = (unsigned char *)(s ? s : (const unsigned char *)"");
    e->slen = (unsigned int)len;
    e->lval = 0;
    return (unsigned int)len;
}

/* entryOfBody() as hashpackEntryOf() for the hash code and as zsetEntryOf()
 * for the sorted set code: a copy for each kind's callers, as when the two
 * kinds were two files. With one copy for both, GCC stops inlining it into
 * hashpackReplaceValue() once that is inlined into hashTypeSet(). */
static inline HASHPACK_NO_ICF unsigned int hashpackEntryOf(const unsigned char *s, size_t len,
                                                            listpackEntry *e)
{
    return entryOfBody(s, len, e);
}

static inline HASHPACK_NO_ICF unsigned int zsetEntryOf(const unsigned char *s, size_t len,
                                                        listpackEntry *e)
{
    return entryOfBody(s, len, e);
}

/* Bytes entry 'e' takes in the data area. */
HASHPACK_INLINE unsigned int hashpackEntrySize(const listpackEntry *e) {
    return e->sval ? e->slen : hashpackIntWidth(e->lval);
}

/* Write entry 'e' at 'p'. Returns its lens byte. */
HASHPACK_INLINE unsigned char hashpackWriteEntry(unsigned char *p, const listpackEntry *e) {
    if (e->sval) {
        memcpy(p, e->sval, e->slen);
        return (unsigned char)e->slen;
    }
    const unsigned int w = hashpackIntWidth(e->lval);
    hashpackStoreInt(p, e->lval, w);
    return HASHPACK_LEN_INT | w;
}

/* Whether two entries, in hashpackEntryOf() form, are the same. A canonical
 * integer always has the integer form, so equal strings have equal forms. */
HASHPACK_INLINE int hashpackSameEntry(const listpackEntry *a, const listpackEntry *b) {
    if (a->sval == NULL || b->sval == NULL)
        return a->sval == NULL && b->sval == NULL && a->lval == b->lval;
    return a->slen == b->slen && memcmp(a->sval, b->sval, a->slen) == 0;
}

/* Whether entry k, at data offset 'off' of the sections 'lens' and 'data',
 * is 'e'. Takes the sections, not the hashpack, so it also works on one whose
 * header is not written yet. */
HASHPACK_INLINE int hashpackRawEntryIs(const unsigned char *lens, const unsigned char *data,
                                       size_t k, size_t off, const listpackEntry *e)
{
    const unsigned char l = lens[k];
    if (l & HASHPACK_LEN_INT)
        return e->sval == NULL && hashpackLoadInt(data + off, l & HASHPACK_LEN_MASK) == e->lval;
    return e->sval != NULL && l == e->slen && memcmp(data + off, e->sval, l) == 0;
}

/* Whether the entry with lens byte 'l', whose bytes are at 'p', is stored the
 * way hashpackEntryOf() stores it: an integer in its smallest width, a string only
 * when it is not the canonical form of an int64. */
HASHPACK_INLINE int hashpackEntryCanonical(const unsigned char *p, unsigned char l) {
    const unsigned int sz = l & HASHPACK_LEN_MASK;
    long long v;
    if (l & HASHPACK_LEN_INT) return hashpackIntWidth(hashpackLoadInt(p, sz)) == sz;
    return !hashpackIsInt(p, sz, &v);
}

/* String form of the entry with lens byte 'l' at 'p'. Integers are formatted
 * into 'buf', which must hold HASHPACK_ENTRY_BUF bytes. Strings point at 'p'. */
HASHPACK_INLINE const unsigned char *hashpackEntryStr(unsigned char l, const unsigned char *p,
                                                      unsigned char *buf, size_t *len)
{
    if (l & HASHPACK_LEN_INT) {
        const int64_t v = hashpackLoadInt(p, l & HASHPACK_LEN_MASK);
        *len = ll2string((char *)buf, HASHPACK_ENTRY_BUF, v);
        return buf;
    }
    *len = l;
    return p;
}

/* -------------------------------------------------------------------------
 * Lengths and lookup
 * ---------------------------------------------------------------------- */

/* Sum of the entry sizes lens[a..b), 16 at a time with SSE2. */
HASHPACK_INLINE size_t hashpackSumLens(const unsigned char *lens, size_t a, size_t b) {
    size_t sum = 0;
    size_t k = a;
#if defined(__SSE2__)
    if (b - a >= 16) {
        const __m128i mask = _mm_set1_epi8(HASHPACK_LEN_MASK);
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
    for (; k < b; k++) sum += lens[k] & HASHPACK_LEN_MASK;
    return sum;
}

/* The lookup of key (s, len), which hashes to 'tag', among the 'n' items of
 * a hashpack whose sections are 'tags', 'lens' and 'data', and which ends at
 * 'end'. Item i's key is entry 'stride' * i. Returns the item's index and
 * sets *offp, if not NULL, to its key's data offset, or returns -1. Tags are
 * compared 16 at a time (SSE2, a byte loop elsewhere), and only the keys
 * whose tag matches are read; the offsets of the items skipped are added up
 * on the way. */
HASHPACK_INLINE long hashpackFindTagged(const unsigned char *tags, const unsigned char *lens,
                                        const unsigned char *data, const unsigned char *end,
                                        unsigned int n, unsigned int stride,
                                        const unsigned char *s, size_t len, unsigned char tag,
                                        size_t *offp)
{
    int isint = -1;
    long long ival = 0;
    size_t scanned = 0; /* Items whose sizes are in 'off'. */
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
            off += hashpackSumLens(lens, stride * scanned, stride * (size_t)j);
            scanned = j;
            unsigned char l = lens[stride * (size_t)j];
            if (l & HASHPACK_LEN_INT) {
                if (isint < 0) isint = hashpackIsInt(s, len, &ival);
                if (!isint || hashpackLoadInt(data + off, l & HASHPACK_LEN_MASK) != ival) continue;
            } else if (l != len || memcmp(data + off, s, len) != 0) {
                continue;
            }
            if (offp) *offp = off;
            return j;
        }
    }
    return -1;
}

/* -------------------------------------------------------------------------
 * Tag chains
 * ---------------------------------------------------------------------- */

#define HASHPACK_STACK_ITEMS 512

/* The keys seen so far in a walk, chained by tag, so a repeat is looked for
 * among the keys with its tag only. */
typedef struct {
    uint16_t head[256]; /* Last key seen with each tag, 0xffff if none. */
    uint16_t *next;     /* The key seen before it with the same tag. */
    uint16_t stack[HASHPACK_STACK_ITEMS];
} hashpackTagChains;

static inline void hashpackTagChainsInit(hashpackTagChains *tc, unsigned int n) {
    memset(tc->head, 0xff, sizeof(tc->head)); /* 0xffff is no key, as n <= 65535. */
    tc->next = n > HASHPACK_STACK_ITEMS ? zmalloc(sizeof(*tc->next) * n) : tc->stack;
}

HASHPACK_INLINE void hashpackTagChainsAdd(hashpackTagChains *tc, unsigned char tag,
                                          unsigned int i)
{
    tc->next[i] = tc->head[tag];
    tc->head[tag] = (uint16_t)i;
}

static inline void hashpackTagChainsFree(hashpackTagChains *tc) {
    if (tc->next != tc->stack) zfree(tc->next);
}

/* -------------------------------------------------------------------------
 * Checks
 * ---------------------------------------------------------------------- */

/* The 'k' lens bytes at 'lens': integer entries 1 to 8 bytes wide, and sizes
 * that add up to 'datalen'. Returns NULL if so, else what is wrong. */
static inline const char *hashpackCheckLens(const unsigned char *lens, size_t k, size_t datalen) {
    for (size_t i = 0; i < k; i++) {
        const unsigned int w = lens[i] & HASHPACK_LEN_MASK;
        if ((lens[i] & HASHPACK_LEN_INT) && (w < 1 || w > 8)) return "bad integer width";
    }
    if (hashpackSumLens(lens, 0, k) != datalen) return "entry sizes do not add up";
    return NULL;
}

/* -------------------------------------------------------------------------
 * Tag hash
 *
 * XXH3, several times cheaper than the siphash of dict.c on short keys. The
 * tag needs no strength against collisions for lookups: keys with one tag
 * cost a compare each, a linear scan at worst, as every listpack lookup is.
 * ---------------------------------------------------------------------- */

#define XXH_INLINE_ALL
#include "xxhash.h"

HASHPACK_INLINE unsigned char hashpackTagXXH3(const unsigned char *s, size_t len, uint64_t seed) {
    return (unsigned char)(XXH3_64bits_withSeed(s, len, seed) >> 56);
}

/* HASHES
 * ======
 * In the diagrams a string entry is written as "name" and every other byte
 * in hex.
 *
 * STRUCTURE
 * ---------
 * A hash is a single allocation in four parts, with no pointer inside, so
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
 * 75001 makes this 48-byte hashpack:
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
 * i is the sum of the sizes in lens[0..2i), which hashpackSumLens() adds (16 bytes
 * at a time with SSE2), and a walk (hashpackPos, the hash iterator) keeps a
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
 *   hashpackFind(user, "city"), tag("city") = 8c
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
 * over HASHPACK_MAX_LEN bytes can't be a field (a canonical integer is shorter),
 * so hashpackFind() returns without hashing it.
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
 * HSET looks the field up with hashpackFindForInsert(), which also sets its tag,
 * so the field is hashed once whether it is overwritten or appended.
 *
 * BUILDER
 * -------
 * An HSET of two or more fields on an empty hash builds it in one pass
 * (hashpackBuildStart(), hashpackBuildAdd(), hashpackBuildFinish()): each field is hashed
 * once, a repeated field keeps its first position and takes the last value,
 * and the hashpack is allocated once, at its final size. Up to HASHPACK_SCAN_PAIRS
 * pairs a repeat is looked for by scanning the tags. Above that the fields
 * seen so far are chained by tag, newest first, and only the field's chain
 * is compared:
 *
 *   head[t] = 9  -->  next[9] = 4  -->  next[4] = 0xffff (end of chain)
 *
 * The listpack conversion finds repeats the same way, and so does the deep
 * RDB check up to HASHPACK_TAG_CHAIN_PAIRS pairs (see RDB AND RESTORE).
 *
 * LISTPACK CONVERSION
 * -------------------
 * A listpack hash becomes a hashpack in one walk (hashpackFromListpack()): each
 * entry is validated as it is read, since a listpack loaded without deep
 * sanitization may be corrupt, and each field gets its tag and is checked
 * for a repeat as it comes. An entry never takes more bytes in a hashpack than
 * in a listpack, which spends an encoding byte and a backlen byte on it, so
 * the hashpack fits in the listpack's size plus a tag per pair and one byte:
 *
 *   HSET small name alice age 30 as a listpack (27 bytes):
 *
 *   1b 00 00 00 04 00  84 "name" 05  85 "alice" 06  83 "age" 04  1e 01  ff
 *   header             each entry: encoding, data, backlen              end
 *
 *   and as a hashpack (27 bytes):
 *
 *   1b 00 00 00 02 00 00 00  5c 3e  04 05 03 81  "name" "alice" "age" 1e
 *   header                   tags   lens         data
 *
 * A small hash whose entries are all integers or strings of up to 63 bytes,
 * the common case, takes a faster walk that falls back to the general one
 * for anything else.
 * The hashpack is written into the listpack's own allocation, which it rarely
 * outgrows. A listpack that can't be a hashpack (a repeated
 * field, an entry over HASHPACK_MAX_LEN bytes, too many pairs, corruption) is left
 * as it is. The other way, hashpackToListpack() writes, in one pass into one
 * buffer, the bytes lpAppend() calls would build (lpWriteStringEntry(),
 * lpWriteIntegerEntry()).
 *
 * RDB AND RESTORE
 * ---------------
 * RDB_TYPE_HASH_HASHPACK saves the blob as it is, tags included, so the tag
 * hash and its seed are part of the format. A load always checks the layout
 * (hashpackValidateIntegrity()), because every access relies on it: the header,
 * the parts inside the blob, the integer widths and the entry sizes adding
 * up to the data area. Deep sanitization also checks the canonical forms,
 * the tags and that no field repeats. A payload chooses its tags, so above
 * HASHPACK_TAG_CHAIN_PAIRS pairs a repeat is looked for by a hash with a random
 * seed instead, as a listpack's deep check does with a dict: about one
 * compare per field, whatever the payload. Without deep sanitization the
 * entries are trusted, as a listpack's are, but the tags are computed again
 * (hashpackComputeTags()): a wrong saved tag would hide its field from lookups,
 * and an HSET of that field would then add it a second time.
 */

/* SORTED SETS
 * ===========
 * A sorted set is a hashpack ordered by (score, member) exactly like the
 * listpack encoding, but stored as columns, so that most commands read only
 * the bytes they need: a lookup reads tags and members, a score range reads
 * scores, and a rank is an index. After ZADD k 1 a 2 bb 300 42 (the tags
 * depend on the hash seed):
 *
 *   header   18 00 00 00  03 00  02  00   24 bytes, 3 members, tier 2
 *   scores   01 00 | 02 00 | 2c 01        1, 2 and 300 as 2-byte integers
 *   tags     ff    | 81    | 7b
 *   lens     01    | 02    | 81           strings of 1 and 2 bytes, then
 *                                         an integer of 1 byte
 *   members  61    | 62 62 | 2a           "a", "bb", 42
 *
 * The scores share one tier (see SCORES in hashpack.h), which changes with
 * them. In the example:
 *
 *   ZADD k 1.5 c   tier 2 -> text, W = 4 (tier 0x44)
 *                  01 31 00 00 | 03 31 2e 35 | 01 32 00 00 | 03 33 30 30
 *                  "1"           "1.5"         "2"           "300"
 *   ZREM k c       text -> tier 2 again
 *
 * LOOKUP
 * ------
 * hashpackFind() compares the member's tag with 16 tags at a time and reads
 * members only where the tag matches. The index of the match is the
 * member's rank:
 *
 *   ZSCORE k bb    tag("bb") = 81
 *
 *   tags     ff  81  7b      only index 1 matches: members 0 and 2 aren't read
 *   lens     01  02  81      member 1 is a 2-byte string at offset 1
 *   members  61 [62 62] 2a   it is "bb": rank 1, and score slot 1 holds 2
 *
 * Score ranges binary-search the score column (scoreBound()), and so do lex
 * ranges on a set whose scores are all equal (t_zset.c).
 *
 * RDB
 * ---
 * RDB_TYPE_ZSET_HASHPACK is the blob as it is, tags included. The tags depend
 * on the hash seed, which changes between runs, so loading computes them
 * again (hashpackValidateIntegrity()).
 */

/* =========================================================================
 * Kinds
 * ========================================================================= */

/* A hash's tag hash is hashpackTagXXH3() with a fixed seed, which is part of
 * the RDB format (see RDB AND RESTORE). A sorted set's uses the random seed
 * of the dict hash, so a payload can't choose its members' tags. */
#define HASH_TAG_SEED 0x9e3779b97f4a7c15ULL

static inline unsigned char hashTagFor(const unsigned char *s, size_t len) {
    return hashpackTagXXH3(s, len, HASH_TAG_SEED);
}

static inline unsigned char zsetTagFor(const unsigned char *s, size_t len) {
    return hashpackTagXXH3(s, len, dictHashFunctionSeed64());
}

HASHPACK_INLINE unsigned char tagFor(hashpackKind k, const unsigned char *s, size_t len) {
    return k == HASHPACK_HASH ? hashTagFor(s, len) : zsetTagFor(s, len);
}

/* =========================================================================
 * Creation
 * ========================================================================= */

unsigned char *hashpackNew(hashpackKind k) {
    unsigned char *pk = zmalloc(HASHPACK_HDR_SIZE);
    hashpackSetBytes(pk, HASHPACK_HDR_SIZE);
    hashpackSetCount(pk, 0);
    pk[6] = k == HASHPACK_ZSET ? 1 : 0; /* A sorted set starts in integer tier 1. */
    pk[7] = 0;
    return pk;
}

void hashpackFree(unsigned char *pk) {
    zfree(pk);
}

unsigned char *hashpackDup(const unsigned char *pk) {
    size_t n = hashpackBytes(pk);
    unsigned char *copy = zmalloc(n);
    memcpy(copy, pk, n);
    return copy;
}

/* =========================================================================
 * Offsets and string forms
 * ========================================================================= */

size_t hashpackItemOffset_hash(const unsigned char *pk, unsigned int i) {
    return hashpackSumLens(hashpackLens(HASHPACK_HASH, pk), 0, 2 * (size_t)i);
}

size_t hashpackItemOffset_zset(const unsigned char *pk, unsigned int i) {
    return hashpackSumLens(hashpackLens(HASHPACK_ZSET, pk), 0, i);
}

const unsigned char *hashpackKeyString_hash(const unsigned char *pk, unsigned int i, size_t off,
                                            unsigned char *buf, size_t *len)
{
    return hashpackEntryStr(hashpackLens(HASHPACK_HASH, pk)[2 * (size_t)i],
                            hashpackData(HASHPACK_HASH, pk) + off, buf, len);
}

const unsigned char *hashpackKeyString_zset(const unsigned char *pk, unsigned int i, size_t off,
                                            unsigned char *buf, size_t *len)
{
    return hashpackEntryStr(hashpackLens(HASHPACK_ZSET, pk)[i], hashpackData(HASHPACK_ZSET, pk) + off,
                            buf, len);
}

const unsigned char *hashpackValueString(const unsigned char *pk, unsigned int i, size_t off,
                                         unsigned char *buf, size_t *len)
{
    return hashpackEntryStr(hashpackLens(HASHPACK_HASH, pk)[2 * (size_t)i + 1],
                            hashpackData(HASHPACK_HASH, pk) + off + hashpackKeySize(HASHPACK_HASH, pk, i),
                            buf, len);
}

/* =========================================================================
 * Lookup
 * ========================================================================= */

/* The lookup of a key that may be there, whose tag is 'tag'. */
HASHPACK_INLINE long findImpl(hashpackKind k, const unsigned char *pk, const unsigned char *s,
                              size_t len, unsigned char tag, size_t *offp)
{
    const unsigned int n = hashpackCount(pk);
    const unsigned char *tags = hashpackTags(k, pk);
    const unsigned char *lens = tags + n;
    const unsigned char *data = lens + (size_t)hashpackStride(k) * n;
    return hashpackFindTagged(tags, lens, data, pk + hashpackBytes(pk), n, hashpackStride(k), s, len,
                              tag, offp);
}

/* findImpl() of each kind, plain static inline as when the two kinds were
 * two files. Forced into the lookups below, it makes them too big for GCC
 * to inline them into hashTypeSet() and zsetAdd() (2-3% on HSET); on its
 * own it is inlined where it pays. A sorted set's lookup also returns the
 * score, so t_zset.c doesn't decode it out of line. */
static inline long hashFindTagged(const unsigned char *pk, const unsigned char *s, size_t len,
                                  unsigned char tag, size_t *off)
{
    return findImpl(HASHPACK_HASH, pk, s, len, tag, off);
}

static inline long zsetFindTagged(const unsigned char *pk, const unsigned char *s, size_t len,
                                  unsigned char tag, size_t *off, double *score)
{
    long j = findImpl(HASHPACK_ZSET, pk, s, len, tag, off);
    if (j >= 0 && score) *score = hashpackScoreAt(pk, (unsigned int)j);
    return j;
}

long hashpackFind_hash(const unsigned char *pk, const unsigned char *s, size_t len, size_t *off) {
    /* No hash for what can't be there. */
    if (hashpackCount(pk) == 0 || len > HASHPACK_MAX_LEN) return -1;
    return hashFindTagged(pk, s, len, hashTagFor(s, len), off);
}

long hashpackFind_zset(const unsigned char *pk, const unsigned char *s, size_t len, size_t *off) {
    if (hashpackCount(pk) == 0 || len > HASHPACK_MAX_LEN) return -1;
    return zsetFindTagged(pk, s, len, zsetTagFor(s, len), off, NULL);
}

/* Comparing the keys one by one instead of hashing was measured to pay only
 * for a hot hash of 4 to 8 fields, and to cost up to 60% on a cold miss, so
 * every lookup hashes. */
long hashpackFindForInsert_hash(const unsigned char *pk, const unsigned char *s, size_t len,
                                size_t *off, unsigned char *tag)
{
    *tag = hashTagFor(s, len);
    if (hashpackCount(pk) == 0 || len > HASHPACK_MAX_LEN) return -1;
    return hashFindTagged(pk, s, len, *tag, off);
}

long hashpackFindForInsert_zset(const unsigned char *pk, const unsigned char *s, size_t len,
                                size_t *off, unsigned char *tag)
{
    /* A member too long for a hashpack isn't there, and the caller converts
     * the set before it inserts one, so it isn't hashed. */
    if (len > HASHPACK_MAX_LEN) {
        *tag = 0;
        return -1;
    }
    *tag = zsetTagFor(s, len);
    if (hashpackCount(pk) == 0) return -1;
    return zsetFindTagged(pk, s, len, *tag, off, NULL);
}

unsigned char hashpackKeyTag_hash(const unsigned char *s, size_t len) {
    return hashTagFor(s, len);
}

unsigned char hashpackKeyTag_zset(const unsigned char *s, size_t len) {
    return zsetTagFor(s, len);
}

long hashpackFindScore(const unsigned char *pk, const unsigned char *s, size_t len, double *score) {
    if (hashpackCount(pk) == 0 || len > HASHPACK_MAX_LEN) return -1;
    return zsetFindTagged(pk, s, len, zsetTagFor(s, len), NULL, score);
}

long hashpackFindScoreTag(const unsigned char *pk, const unsigned char *s, size_t len,
                          unsigned char tag, double *score)
{
    if (hashpackCount(pk) == 0 || len > HASHPACK_MAX_LEN) return -1;
    return zsetFindTagged(pk, s, len, tag, NULL, score);
}

/* =========================================================================
 * Scores
 * ========================================================================= */

/* Store score 's' in the slot at 'p'. In the text tier, 'txt' and 'tlen'
 * are its d2string() text when the caller has it already; with tlen 0 the
 * text is formatted here. */
static inline void scoreEncodeText(unsigned char *p, unsigned int tier, double s,
                                   const char *txt, size_t tlen)
{
    if (tier & HASHPACK_TIER_TEXT) {
        char buf[MAX_D2STRING_CHARS];
        unsigned int w = hashpackTierWidth(tier);
        if (tlen == 0) {
            tlen = (size_t)d2string(buf, sizeof(buf), s);
            txt = buf;
        }
        assert(tlen + 1 <= w);
        p[0] = (unsigned char)tlen;
        memcpy(p + 1, txt, tlen);
        memset(p + 1 + tlen, 0, w - 1 - tlen);
    } else {
        hashpackStoreInt(p, (int64_t)s, tier);
    }
}

static inline void scoreEncode(unsigned char *p, unsigned int tier, double s) {
    scoreEncodeText(p, tier, s, NULL, 0);
}

/* Rewrite the slot at 'op' of tier 'ot' as a slot of tier 'nt' at 'np', for
 * hashpackWiden() and narrowLost(). A text slot that stays text moves as
 * text, without a parse and a format. The two slots may overlap: the old one
 * is read before the new one is written. */
static inline void scoreMoveSlot(unsigned char *np, unsigned int nt,
                                 const unsigned char *op, unsigned int ot)
{
    if ((ot & HASHPACK_TIER_TEXT) && (nt & HASHPACK_TIER_TEXT)) {
        unsigned char tmp[HASHPACK_TEXT_MAX + 1];
        memcpy(tmp, op, (size_t)op[0] + 1);
        scoreEncodeText(np, nt, 0, (const char *)tmp + 1, tmp[0]);
    } else {
        scoreEncode(np, nt, hashpackDecodeScore(op, ot));
    }
}

/* The integer tiers hold the integral scores from -2^62 to 2^62: the ones
 * d2string() prints as integers (see double2ll()), so the ones a listpack
 * stores as integer entries. */
#define SCORE_INT_LIMIT 4611686018427387904.0

/* The integer tier that holds 'v': its width, as there are no 5 and 7 byte
 * tiers. */
static inline unsigned int scoreIntTier(int64_t v) {
    const unsigned int w = hashpackIntWidth(v);
    return w == 5 || w == 7 ? w + 1 : w;
}

/* The text tier whose slots hold texts of up to 'len' bytes. */
static inline unsigned int scoreTextTier(size_t len) {
    return HASHPACK_TIER_TEXT | (unsigned int)(len + 1);
}

/* Whether an integer tier holds 's', and its value as an integer if so. */
static inline int scoreIsInt(double s, int64_t *v) {
    if (!(s >= -SCORE_INT_LIMIT && s <= SCORE_INT_LIMIT)) return 0; /* NaN too. */
    *v = (int64_t)s;
    return (double)*v == s;
}

/* Whether the score whose d2string() text this is is one an integer tier
 * holds: an integer from -2^62 to 2^62, without a parse. Digits alone are
 * not enough, as d2string() prints -1.2345678901234567e23 as
 * -123456789012345670000000. */
static inline int scoreTextIsInt(const unsigned char *s, size_t len) {
    const size_t k = len && s[0] == '-', digits = len - k;
    if (digits == 0 || digits > 19) return 0;
    for (size_t j = k; j < len; j++)
        if (s[j] < '0' || s[j] > '9') return 0;
    return digits < 19 || memcmp(s + k, "4611686018427387904", 19) <= 0;
}

/* The tier 's' needs. For the text tier its text goes to 'buf', which holds
 * MAX_D2STRING_CHARS, and its length to *len; otherwise *len is 0. */
static unsigned int scoreTierForText(double s, char *buf, size_t *len) {
    int64_t v = 0;
    *len = 0;
    if (scoreIsInt(s, &v)) return scoreIntTier(v);
    *len = (size_t)d2string(buf, MAX_D2STRING_CHARS, s);
    assert(*len >= 1 && *len <= HASHPACK_TEXT_MAX);
    return scoreTextTier(*len);
}

const char *hashpackScoreString(const unsigned char *pk, unsigned int i, char *buf, size_t *len) {
    const unsigned char *t = hashpackScoreText(pk, i, len);
    if (t) return (const char *)t;
    /* What d2string() prints for an integer tier's score: the integer. */
    *len = ll2string(buf, HASHPACK_SCORE_BUF, (long long)hashpackScoreAt(pk, i));
    return buf;
}

/* The tier a set now in tier 'cur' needs to hold 's'. In a text tier every
 * score is text, integral ones too, so their text must fit the slot. */
static unsigned int scoreTierNeeded(unsigned int cur, double s, char *buf, size_t *len) {
    unsigned int t = scoreTierForText(s, buf, len);
    if ((cur & HASHPACK_TIER_TEXT) && !(t & HASHPACK_TIER_TEXT)) {
        *len = (size_t)d2string(buf, MAX_D2STRING_CHARS, s);
        t = scoreTextTier(*len);
    }
    return t;
}

/* Compare two byte strings the way sdscmp() does: memcmp() over the shorter
 * length, then the shorter string first. */
static inline int cmpBytes(const void *a, size_t alen, const void *b, size_t blen) {
    int cmp = memcmp(a, b, alen < blen ? alen : blen);
    if (cmp != 0) return cmp;
    return (alen > blen) - (alen < blen);
}

/* Compare member i with a string, like zzlCompareElements(). */
static int zsetCompareMember(const unsigned char *pk, unsigned int i, size_t off,
                             const unsigned char *s, size_t len)
{
    unsigned char buf[HASHPACK_ENTRY_BUF];
    size_t mlen;
    const unsigned char *m = hashpackKeyString(HASHPACK_ZSET, pk, i, off, buf, &mlen);
    return cmpBytes(m, mlen, s, len);
}

/* First index in [lo, hi) whose score is above 'min', or at least 'min'
 * when 'minex' is 0. */
static inline unsigned int scoreBound(const unsigned char *pk, unsigned int lo, unsigned int hi,
                                      double min, int minex)
{
    const unsigned int tier = hashpackScoreTier(pk), w = hashpackTierWidth(tier);
    const unsigned char *sc = hashpackSlots(pk);
    while (lo < hi) {
        unsigned int mid = lo + (hi - lo) / 2;
        double s = hashpackDecodeScore(sc + (size_t)mid * w, tier);
        if (minex ? s > min : s >= min) hi = mid; else lo = mid + 1;
    }
    return lo;
}

/* First index q in [lo, hi) whose (score, member) sorts after the given pair. */
static unsigned int zsetSearch(const unsigned char *pk, unsigned int lo, unsigned int hi,
                               double score, const unsigned char *ele, size_t len)
{
    const unsigned int tier = hashpackScoreTier(pk), w = hashpackTierWidth(tier);
    const unsigned char *sc = hashpackSlots(pk);
    unsigned int q = scoreBound(pk, lo, hi, score, 0);
    if (q < hi && hashpackDecodeScore(sc + (size_t)q * w, tier) == score) {
        size_t off = hashpackItemOffset(HASHPACK_ZSET, pk, q);
        while (q < hi && hashpackDecodeScore(sc + (size_t)q * w, tier) == score &&
               zsetCompareMember(pk, q, off, ele, len) < 0)
        {
            off += hashpackKeySize(HASHPACK_ZSET, pk, q);
            q++;
        }
    }
    return q;
}

/* Index of the first member whose score passes the lower bound. */
unsigned int hashpackScoreLowerBound(const unsigned char *pk, double min, int minex) {
    return scoreBound(pk, 0, hashpackCount(pk), min, minex);
}

/* Index of the first member whose score fails the upper bound: the first
 * that passes the opposite lower bound. Every score fails a NaN 'max', which
 * a module can pass. */
unsigned int hashpackScoreUpperBound(const unsigned char *pk, double max, int maxex) {
    if (isnan(max)) return 0;
    return scoreBound(pk, 0, hashpackCount(pk), max, !maxex);
}

long hashpackFirstInRange(const unsigned char *pk, double min, int minex, double max, int maxex) {
    unsigned int n = hashpackCount(pk);
    if (min > max || (min == max && (minex || maxex))) return -1;
    unsigned int q = hashpackScoreLowerBound(pk, min, minex);
    if (q >= n) return -1;
    double s = hashpackScoreAt(pk, q);
    if (maxex ? s < max : s <= max) return q;
    return -1;
}

long hashpackLastInRange(const unsigned char *pk, double min, int minex, double max, int maxex) {
    if (min > max || (min == max && (minex || maxex))) return -1;
    unsigned int q = hashpackScoreUpperBound(pk, max, maxex);
    if (q == 0) return -1;
    double s = hashpackScoreAt(pk, q - 1);
    if (minex ? s > min : s >= min) return q - 1;
    return -1;
}

unsigned char *hashpackWiden(unsigned char *pk, unsigned int tier) {
    unsigned int ot = hashpackScoreTier(pk);
    if (tier <= ot) return pk;
    unsigned int n = hashpackCount(pk);
    if ((tier & HASHPACK_TIER_TEXT) && !(ot & HASHPACK_TIER_TEXT)) {
        size_t maxlen = 0;
        for (unsigned int i = 0; i < n; i++) {
            size_t l = sdigits10((int64_t)hashpackScoreAt(pk, i));
            if (l > maxlen) maxlen = l;
        }
        if (maxlen + 1 > hashpackTierWidth(tier)) tier = scoreTextTier(maxlen);
        /* The sections below only grow. The text of the widest score of an
         * integer tier never fits its integer slot, so this only guards. */
        if (hashpackTierWidth(tier) < hashpackTierWidth(ot))
            tier = HASHPACK_TIER_TEXT | hashpackTierWidth(ot);
    }
    unsigned int ow = hashpackTierWidth(ot), nw = hashpackTierWidth(tier);
    size_t bytes = hashpackBytes(pk);
    size_t t = HASHPACK_HDR_SIZE + (size_t)n * ow;
    size_t nbytes = bytes + (size_t)n * (nw - ow);
    assert(nbytes <= UINT32_MAX);

    pk = zrealloc(pk, nbytes);
    /* Tags, lengths and members move up by the growth of the scores. */
    memmove(pk + HASHPACK_HDR_SIZE + (size_t)n * nw, pk + t, bytes - t);
    /* The scores grow, so rewrite them from the last one down. A wider tier
     * than a text tier is a text tier too. */
    for (unsigned int i = n; i-- > 0;)
        scoreMoveSlot(pk + HASHPACK_HDR_SIZE + (size_t)i * nw, tier,
                      pk + HASHPACK_HDR_SIZE + (size_t)i * ow, ot);
    pk[6] = (unsigned char)tier;
    hashpackSetBytes(pk, (uint32_t)nbytes);
    return pk;
}

/* =========================================================================
 * Insert
 * ========================================================================= */

/* Insert an item at index 'pos', with its entries at data offset 'off': key
 * 'ke' of 'ksize' bytes, and in a hash value 've' of 'vsize' bytes, in a
 * sorted set score 'score' ('txt' and 'tlen' as for scoreEncodeText()),
 * which the tier must already hold. A hash appends: 'pos' is the count and
 * 'off' the end of the data, so the moves of what follows fold away. The
 * sections are shifted from the last to the first, so nothing is
 * overwritten before it moves, and the new item's bytes are the caller's,
 * never inside 'pk', so the realloc can't move them. */
HASHPACK_INLINE unsigned char *insertImpl(hashpackKind k, unsigned char *pk, unsigned int pos,
                                          size_t off, const listpackEntry *ke, unsigned int ksize,
                                          const listpackEntry *ve, unsigned int vsize, double score,
                                          const char *txt, size_t tlen, unsigned char tag)
{
    const unsigned int n = hashpackCount(pk), S = hashpackStride(k), w = hashpackSlotWidth(k, pk);
    assert(n < HASHPACK_MAX_COUNT);
    const size_t bytes = hashpackBytes(pk);
    const size_t t = HASHPACK_HDR_SIZE + (size_t)n * w, l = t + n, m = l + (size_t)S * n;
    const size_t datalen = bytes - m;
    const size_t esize = ksize + (S == 2 ? vsize : 0), grow = w + 1 + S;
    const size_t nbytes = bytes + grow + esize;
    const size_t t2 = t + w, l2 = l + w + 1, m2 = m + grow;
    assert(nbytes <= UINT32_MAX);

    pk = zrealloc(pk, nbytes);
    /* Entries. */
    memmove(pk + m2 + off + esize, pk + m + off, datalen - off);
    memmove(pk + m2, pk + m, off);
    unsigned char *d = pk + m2 + off;
    /* Lengths. */
    memmove(pk + l2 + (size_t)S * (pos + 1), pk + l + (size_t)S * pos, (size_t)S * (n - pos));
    memmove(pk + l2, pk + l, (size_t)S * pos);
    pk[l2 + (size_t)S * pos] = hashpackWriteEntry(d, ke);
    if (S == 2) pk[l2 + (size_t)S * pos + 1] = hashpackWriteEntry(d + ksize, ve);
    /* Tags. With no slots they stay where they are up to 'pos'. */
    memmove(pk + t2 + pos + 1, pk + t + pos, n - pos);
    if (k == HASHPACK_ZSET) memmove(pk + t2, pk + t, pos);
    pk[t2 + pos] = tag;
    /* Slots. */
    if (k == HASHPACK_ZSET) {
        memmove(pk + HASHPACK_HDR_SIZE + (size_t)(pos + 1) * w, pk + HASHPACK_HDR_SIZE + (size_t)pos * w,
                (size_t)(n - pos) * w);
        scoreEncodeText(pk + HASHPACK_HDR_SIZE + (size_t)pos * w, hashpackScoreTier(pk), score, txt, tlen);
    }
    hashpackSetBytes(pk, (uint32_t)nbytes);
    hashpackSetCount(pk, n + 1);
    return pk;
}

unsigned char *hashpackAppend(unsigned char *pk, const unsigned char *f, size_t flen,
                              const unsigned char *v, size_t vlen, unsigned char tag)
{
    listpackEntry fe, ve;
    const unsigned int fsize = hashpackEntryOf(f, flen, &fe);
    const unsigned int vsize = hashpackEntryOf(v, vlen, &ve);
    const unsigned int n = hashpackCount(pk);
    const size_t datalen = hashpackBytes(pk) - (HASHPACK_HDR_SIZE + 3 * (size_t)n);
    return insertImpl(HASHPACK_HASH, pk, n, datalen, &fe, fsize, &ve, vsize, 0, NULL, 0, tag);
}

unsigned char *hashpackInsertSorted(unsigned char *pk, double score, const unsigned char *ele,
                                    size_t len, unsigned char tag)
{
    if (score == 0) score = 0; /* -0.0 is stored as 0, like the listpack does. */
    char txt[MAX_D2STRING_CHARS];
    size_t tlen;
    unsigned int need = scoreTierNeeded(hashpackScoreTier(pk), score, txt, &tlen);
    if (need > hashpackScoreTier(pk)) pk = hashpackWiden(pk, need);

    listpackEntry e;
    const unsigned int msize = zsetEntryOf(ele, len, &e);
    unsigned int pos = zsetSearch(pk, 0, hashpackCount(pk), score, ele, len);
    size_t off = hashpackItemOffset(HASHPACK_ZSET, pk, pos);
    return insertImpl(HASHPACK_ZSET, pk, pos, off, &e, msize, NULL, 0, score, txt, tlen, tag);
}

/* =========================================================================
 * Replace a hash value
 * ========================================================================= */

/* Replace value i with entry 'e', which takes 'esize' bytes. */
static unsigned char *replaceValueEntry(unsigned char *pk, unsigned int i, size_t off,
                                        const listpackEntry *e, unsigned int esize)
{
    const unsigned int n = hashpackCount(pk);
    assert(i < n);
    unsigned char *lens = hashpackLens(HASHPACK_HASH, pk);
    const size_t voff = off + (lens[2 * (size_t)i] & HASHPACK_LEN_MASK);
    const unsigned int osize = lens[2 * (size_t)i + 1] & HASHPACK_LEN_MASK;
    const size_t m = HASHPACK_HDR_SIZE + 3 * (size_t)n;
    if (esize == osize) {
        lens[2 * (size_t)i + 1] = hashpackWriteEntry(pk + m + voff, e);
        return pk;
    }
    const size_t bytes = hashpackBytes(pk);
    const size_t tail = bytes - (m + voff + osize);
    const size_t nbytes = bytes - osize + esize;
    assert(nbytes <= UINT32_MAX);
    if (esize > osize) {
        pk = zrealloc(pk, nbytes);
        memmove(pk + m + voff + esize, pk + m + voff + osize, tail);
    } else {
        memmove(pk + m + voff + esize, pk + m + voff + osize, tail);
        pk = zrealloc(pk, nbytes);
    }
    hashpackLens(HASHPACK_HASH, pk)[2 * (size_t)i + 1] = hashpackWriteEntry(pk + m + voff, e);
    hashpackSetBytes(pk, (uint32_t)nbytes);
    return pk;
}

unsigned char *hashpackReplaceValue(unsigned char *pk, unsigned int i, size_t off,
                                    const unsigned char *v, size_t vlen)
{
    listpackEntry e;
    const unsigned int esize = hashpackEntryOf(v, vlen, &e);
    return replaceValueEntry(pk, i, off, &e, esize);
}

unsigned char *hashpackReplaceValueInt(unsigned char *pk, unsigned int i, size_t off, long long lv) {
    listpackEntry e = {.sval = NULL, .slen = 0, .lval = lv};
    return replaceValueEntry(pk, i, off, &e, hashpackIntWidth(lv));
}

/* =========================================================================
 * Narrowing a sorted set
 *
 * The tier is the narrowest one that holds the scores: in an integer tier
 * some score needs its full width; in a text tier some text fills the slots
 * and some score is one that no integer tier holds. A delete or an update
 * that takes away the last score with one of these properties narrows the
 * set, so a wide score that came and went costs nothing afterwards.
 * ========================================================================= */

#define LOST_WIDTH 1 /* The score filling the slot width may be gone. */
#define LOST_TEXT 2  /* The last score no integer tier holds may be gone. */

/* What a text-tier slot of width 'w' has of what the tier is as wide for. */
static inline int textSlotHas(const unsigned char *p, unsigned int w) {
    return (p[0] + 1u == w ? LOST_WIDTH : 0) | (scoreTextIsInt(p + 1, p[0]) ? 0 : LOST_TEXT);
}

/* What removing score i of an integer tier may take from the tier. */
static inline int scoreLoses(const unsigned char *pk, unsigned int i) {
    const unsigned int n = hashpackCount(pk), tier = hashpackScoreTier(pk), w = hashpackTierWidth(tier);
    const unsigned char *p = hashpackSlots(pk) + (size_t)i * w;
    /* Sorted, so only the first or the last score can need the widest
     * integer, and nothing is narrower than tier 1. */
    if (tier == 1 || (i != 0 && i + 1 != n)) return 0;
    return scoreIntTier(hashpackLoadInt(p, w)) == tier ? LOST_WIDTH : 0;
}

/* Clear from 'lost' what the text-tier slots next to [a, b) still have: a
 * neighbour is usually a score of about the same size, which spares the
 * scan in narrowLost(). */
static inline int neighboursKeep(const unsigned char *pk, unsigned int a, unsigned int b, int lost) {
    const unsigned int n = hashpackCount(pk), w = hashpackTierWidth(hashpackScoreTier(pk));
    const unsigned char *sc = hashpackSlots(pk);
    if (lost && b < n) lost &= ~textSlotHas(sc + (size_t)b * w, w);
    if (lost && a > 0) lost &= ~textSlotHas(sc + (size_t)(a - 1) * w, w);
    return lost;
}

/* What replacing score i with 's', whose text in a text tier is 'tlen'
 * bytes long, may take from the tier, which already holds 's'. */
static int scoreReplaceLoses(const unsigned char *pk, unsigned int i, double s, size_t tlen) {
    const unsigned int tier = hashpackScoreTier(pk), w = hashpackTierWidth(tier);
    if (!(tier & HASHPACK_TIER_TEXT)) {
        /* An integer tier that holds 's' holds it as an integer. */
        if (scoreIntTier((int64_t)s) == tier) return 0;
        return scoreLoses(pk, i);
    }
    const unsigned char *p = hashpackSlots(pk) + (size_t)i * w;
    int lost = 0;
    int64_t v = 0;
    if (p[0] + 1u == w && tlen + 1 != w) lost |= LOST_WIDTH;
    if (!scoreTextIsInt(p + 1, p[0]) && scoreIsInt(s, &v)) lost |= LOST_TEXT;
    return neighboursKeep(pk, i, i + 1, lost);
}

/* What deleting the 'cnt' scores from index 'first' may take from the tier. */
static int deleteLoses(const unsigned char *pk, unsigned int first, unsigned int cnt) {
    const unsigned int n = hashpackCount(pk), tier = hashpackScoreTier(pk), w = hashpackTierWidth(tier);
    int lost = 0;
    if (tier & HASHPACK_TIER_TEXT) {
        const unsigned char *sc = hashpackSlots(pk);
        for (unsigned int i = first; i < first + cnt && lost != (LOST_WIDTH | LOST_TEXT); i++)
            lost |= textSlotHas(sc + (size_t)i * w, w);
        lost = neighboursKeep(pk, first, first + cnt, lost);
    } else if (tier > 1 && (first == 0 || first + cnt == n)) {
        lost = LOST_WIDTH; /* An end goes: narrowLost() checks the new ends. */
    }
    return lost;
}

/* Narrow the tier if what 'lost' says may be gone is gone. What wasn't lost
 * is known to be there still. */
static unsigned char *narrowLost(unsigned char *pk, int lost) {
    const unsigned int n = hashpackCount(pk), ot = hashpackScoreTier(pk), ow = hashpackTierWidth(ot);
    const unsigned char *sc = hashpackSlots(pk);
    unsigned int nt;
    if (n == 0) {
        pk[6] = 1; /* No score slots: nothing moves. */
        return pk;
    }
    if (ot & HASHPACK_TIER_TEXT) {
        int wide = !(lost & LOST_WIDTH), text = !(lost & LOST_TEXT);
        if (wide && text) return pk;
        /* Look for a score that still has it, from both ends inward: the
         * scores of the largest magnitude, often the longest texts, first.
         * Only a set that narrows is scanned to the end. */
        size_t maxlen = 0;
        for (unsigned int j = 0; j < n && !(wide && text); j++) {
            const unsigned int i = (j & 1) ? n - 1 - j / 2 : j / 2;
            const unsigned char *p = sc + (size_t)i * ow;
            if (p[0] > maxlen) maxlen = p[0];
            if (!wide) wide = p[0] + 1u == ow;
            if (!text) text = !scoreTextIsInt(p + 1, p[0]);
        }
        if (wide && text) return pk;
        nt = wide ? ot : scoreTextTier(maxlen);
        if (!text) {
            /* Every text reads as an integer. An integer tier holds them,
             * unless one is out of its range: a sorted set loaded without
             * deep sanitization may hold any digits. */
            unsigned int it = 1;
            int ok = 1;
            for (unsigned int i = 0; i < n && ok; i++) {
                const unsigned char *p = sc + (size_t)i * ow;
                int64_t v = 0;
                ok = scoreIsInt(fast_float_strtod((const char *)p + 1, p[0], NULL), &v);
                if (ok && scoreIntTier(v) > it) it = scoreIntTier(v);
            }
            if (ok) nt = it;
        }
    } else {
        if (!(lost & LOST_WIDTH)) return pk;
        /* Sorted, so the integers that need the most bytes are at the ends. */
        const unsigned int t0 = scoreIntTier(hashpackLoadInt(sc, ow));
        const unsigned int t1 = scoreIntTier(hashpackLoadInt(sc + (size_t)(n - 1) * ow, ow));
        nt = t0 > t1 ? t0 : t1;
    }
    const unsigned int nw = hashpackTierWidth(nt);
    if (nt >= ot || nw >= ow) return pk;

    const size_t bytes = hashpackBytes(pk), t = HASHPACK_HDR_SIZE + (size_t)n * ow;
    const size_t nbytes = bytes - (size_t)n * (ow - nw);
    /* The slots shrink, so rewrite them from the first one up: each one is
     * read before anything is written over it. */
    for (unsigned int i = 0; i < n; i++)
        scoreMoveSlot(pk + HASHPACK_HDR_SIZE + (size_t)i * nw, nt,
                      pk + HASHPACK_HDR_SIZE + (size_t)i * ow, ot);
    /* Tags, lengths and members move down by what the scores gave up. */
    memmove(pk + HASHPACK_HDR_SIZE + (size_t)n * nw, pk + t, bytes - t);
    pk[6] = (unsigned char)nt;
    hashpackSetBytes(pk, (uint32_t)nbytes);
    return zrealloc(pk, nbytes);
}

unsigned char *hashpackNarrow(unsigned char *pk) {
    return narrowLost(pk, LOST_WIDTH | LOST_TEXT);
}

/* =========================================================================
 * Delete
 * ========================================================================= */

/* Delete the 'cnt' items from index 'first', whose data starts at offset
 * 'offa'. Every section moves down, so they are shifted from the first to
 * the last. */
HASHPACK_INLINE unsigned char *deleteImpl(hashpackKind k, unsigned char *pk, unsigned int first,
                                          unsigned int cnt, size_t offa)
{
    const unsigned int n = hashpackCount(pk), S = hashpackStride(k), w = hashpackSlotWidth(k, pk);
    assert(first + cnt <= n);
    const int lost = k == HASHPACK_ZSET ? deleteLoses(pk, first, cnt) : 0;
    const size_t bytes = hashpackBytes(pk);
    const size_t t = HASHPACK_HDR_SIZE + (size_t)n * w, l = t + n, m = l + (size_t)S * n;
    const size_t offb = offa + hashpackSumLens(pk + l, (size_t)S * first, (size_t)S * (first + cnt));
    const unsigned int n2 = n - cnt, tail = n - first - cnt;
    const size_t t2 = HASHPACK_HDR_SIZE + (size_t)n2 * w, l2 = t2 + n2, m2 = l2 + (size_t)S * n2;
    const size_t nbytes = bytes - (size_t)cnt * (w + 1 + S) - (offb - offa);

    if (k == HASHPACK_ZSET) {
        memmove(pk + HASHPACK_HDR_SIZE + (size_t)first * w,
                pk + HASHPACK_HDR_SIZE + (size_t)(first + cnt) * w, (size_t)tail * w);
        memmove(pk + t2, pk + t, first); /* With no slots the tags before stay. */
    }
    memmove(pk + t2 + first, pk + t + first + cnt, tail);
    memmove(pk + l2, pk + l, (size_t)S * first);
    memmove(pk + l2 + (size_t)S * first, pk + l + (size_t)S * (first + cnt), (size_t)S * tail);
    memmove(pk + m2, pk + m, offa);
    memmove(pk + m2 + offa, pk + m + offb, (bytes - m) - offb);
    hashpackSetBytes(pk, (uint32_t)nbytes);
    hashpackSetCount(pk, n2);
    pk = zrealloc(pk, nbytes);
    return lost ? narrowLost(pk, lost) : pk;
}

unsigned char *hashpackDeleteAt_hash(unsigned char *pk, unsigned int i, size_t off) {
    return deleteImpl(HASHPACK_HASH, pk, i, 1, off);
}

unsigned char *hashpackDeleteAt_zset(unsigned char *pk, unsigned int i, size_t off) {
    return deleteImpl(HASHPACK_ZSET, pk, i, 1, off);
}

unsigned char *hashpackDeleteRange_hash(unsigned char *pk, unsigned int first, unsigned int n) {
    if (n == 0) return pk;
    return deleteImpl(HASHPACK_HASH, pk, first, n, hashpackItemOffset(HASHPACK_HASH, pk, first));
}

unsigned char *hashpackDeleteRange_zset(unsigned char *pk, unsigned int first, unsigned int n) {
    if (n == 0) return pk;
    return deleteImpl(HASHPACK_ZSET, pk, first, n, hashpackItemOffset(HASHPACK_ZSET, pk, first));
}

/* =========================================================================
 * Update a score
 * ========================================================================= */

unsigned char *hashpackUpdateScore(unsigned char *pk, unsigned int i, double score, unsigned int *newidx) {
    if (score == 0) score = 0;
    char txt[MAX_D2STRING_CHARS];
    size_t tlen;
    unsigned int need = scoreTierNeeded(hashpackScoreTier(pk), score, txt, &tlen);
    if (need > hashpackScoreTier(pk)) pk = hashpackWiden(pk, need);
    /* The old score may have been the one the tier is as wide for, even
     * after widening: replacing 100000 with 0.5 sizes the text slots for
     * "100000" first. */
    const int lost = scoreReplaceLoses(pk, i, score, tlen);

    const unsigned int n = hashpackCount(pk), tier = hashpackScoreTier(pk), w = hashpackTierWidth(tier);
    unsigned char *sc = hashpackSlots(pk), *tags = hashpackTags(HASHPACK_ZSET, pk);
    unsigned char *lens = hashpackLens(HASHPACK_ZSET, pk), *blob = hashpackData(HASHPACK_ZSET, pk);
    const size_t offi = hashpackItemOffset(HASHPACK_ZSET, pk, i);
    const unsigned int sz = lens[i] & HASHPACK_LEN_MASK;

    /* The member's string form, for comparisons with its new neighbours. */
    unsigned char sbuf[HASHPACK_ENTRY_BUF], mstr[HASHPACK_ENTRY_BUF];
    size_t mlen;
    const unsigned char *m = hashpackKeyString(HASHPACK_ZSET, pk, i, offi, sbuf, &mlen);
    memcpy(mstr, m, mlen);

    int left = 0, right = 0;
    if (i > 0) {
        double ps = hashpackDecodeScore(sc + (size_t)(i - 1) * w, tier);
        left = ps > score ||
               (ps == score &&
                zsetCompareMember(pk, i - 1, offi - hashpackKeySize(HASHPACK_ZSET, pk, i - 1), mstr, mlen) > 0);
    }
    if (!left && i + 1 < n) {
        double ns = hashpackDecodeScore(sc + (size_t)(i + 1) * w, tier);
        right = ns < score || (ns == score && zsetCompareMember(pk, i + 1, offi + sz, mstr, mlen) < 0);
    }

    if (!left && !right) {
        scoreEncodeText(sc + (size_t)i * w, tier, score, txt, tlen);
        if (newidx) *newidx = i;
        return lost ? narrowLost(pk, lost) : pk;
    }

    const unsigned char tag = tags[i], lenbyte = lens[i];
    unsigned char raw[HASHPACK_ENTRY_BUF];
    memcpy(raw, blob + offi, sz);
    unsigned int k;
    if (right) {
        /* Members i+1 .. q-1 move down one place, the member goes to q-1. */
        unsigned int q = zsetSearch(pk, i + 1, n, score, mstr, mlen);
        size_t offq = offi + hashpackSumLens(lens, i, q);
        k = q - 1;
        memmove(sc + (size_t)i * w, sc + (size_t)(i + 1) * w, (size_t)(k - i) * w);
        memmove(tags + i, tags + i + 1, k - i);
        memmove(lens + i, lens + i + 1, k - i);
        memmove(blob + offi, blob + offi + sz, offq - offi - sz);
        memcpy(blob + offq - sz, raw, sz);
    } else {
        /* Members q .. i-1 move up one place, the member goes to q. */
        unsigned int q = zsetSearch(pk, 0, i, score, mstr, mlen);
        size_t offq = hashpackSumLens(lens, 0, q);
        k = q;
        memmove(sc + (size_t)(q + 1) * w, sc + (size_t)q * w, (size_t)(i - q) * w);
        memmove(tags + q + 1, tags + q, i - q);
        memmove(lens + q + 1, lens + q, i - q);
        memmove(blob + offq + sz, blob + offq, offi - offq);
        memcpy(blob + offq, raw, sz);
    }
    scoreEncodeText(sc + (size_t)k * w, tier, score, txt, tlen);
    tags[k] = tag;
    lens[k] = lenbyte;
    if (newidx) *newidx = k;
    return lost ? narrowLost(pk, lost) : pk;
}

/* =========================================================================
 * Builder
 * ========================================================================= */

/* Up to this many hash pairs, the builder looks for a repeat by scanning the
 * tags. */
#define HASHPACK_SCAN_PAIRS 16

/* Up to this many items, the listpack conversion of a sorted set collects
 * them on the stack. */
#define COLLECT_STACK_ITEMS 256

/* The items gathered before a hashpack is written in one pass, by the
 * builder and by the listpack conversion of a sorted set. */
struct hashpackBuilder {
    hashpackKind kind;
    unsigned int max, count;
    size_t data;             /* Bytes of the entries so far. */
    listpackEntry *keys;     /* In hashpackEntryOf() form. */
    unsigned char *tags;
    /* A hash: the values, and above HASHPACK_SCAN_PAIRS pairs the fields
     * chained by tag as in hashpackTagChains, else NULL. */
    listpackEntry *values;
    uint16_t *head, *next;
    /* A sorted set: the scores, the text of each one no integer tier holds
     * (length 0 for the others), the widest tier one needs so far, and the
     * longest integer score text. */
    double *scores;
    char (*txt)[HASHPACK_TEXT_MAX];
    unsigned char *tl;
    unsigned int tier;
    size_t maxintlen;
};

/* Write the hashpack of the items collected, or return NULL if it would be
 * too big. */
HASHPACK_INLINE unsigned char *buildWriteImpl(hashpackKind k, const hashpackBuilder *b) {
    const unsigned int n = b->count, S = hashpackStride(k);
    unsigned int tier = 0, w = 0;
    if (k == HASHPACK_ZSET) {
        tier = b->tier;
        /* In a text tier the integer scores are text too. */
        if ((tier & HASHPACK_TIER_TEXT) && b->maxintlen + 1 > hashpackTierWidth(tier))
            tier = scoreTextTier(b->maxintlen);
        w = hashpackTierWidth(tier);
    }
    const size_t nbytes = HASHPACK_HDR_SIZE + (size_t)n * (w + 1 + S) + b->data;
    if (nbytes > UINT32_MAX) return NULL;
    unsigned char *pk = zmalloc(nbytes);
    hashpackSetBytes(pk, (uint32_t)nbytes);
    hashpackSetCount(pk, n);
    pk[6] = (unsigned char)tier;
    pk[7] = 0;

    unsigned char *sc = hashpackSlots(pk), *lens = hashpackLens(k, pk), *d = hashpackData(k, pk);
    if (n) memcpy(hashpackTags(k, pk), b->tags, n);
    for (unsigned int i = 0; i < n; i++) {
        lens[(size_t)S * i] = hashpackWriteEntry(d, &b->keys[i]);
        d += lens[(size_t)S * i] & HASHPACK_LEN_MASK;
        if (S == 2) {
            lens[2 * (size_t)i + 1] = hashpackWriteEntry(d, &b->values[i]);
            d += lens[2 * (size_t)i + 1] & HASHPACK_LEN_MASK;
        }
        if (k == HASHPACK_ZSET)
            scoreEncodeText(sc + (size_t)i * w, tier, b->scores[i], b->txt[i], b->tl[i]);
    }
    return pk;
}

hashpackBuilder *hashpackBuildStart(hashpackKind k, unsigned int n) {
    assert(n <= HASHPACK_MAX_COUNT);
    /* One allocation for the builder and its arrays, widest alignment
     * first: the entries, then a hash's chains or a sorted set's scores. */
    const size_t chains = k == HASHPACK_HASH && n > HASHPACK_SCAN_PAIRS ? sizeof(uint16_t) * (256 + (size_t)n) : 0;
    const size_t per = k == HASHPACK_HASH ? 2 * sizeof(listpackEntry) + 1
                                          : sizeof(listpackEntry) + sizeof(double) + HASHPACK_TEXT_MAX + 2;
    hashpackBuilder *b = zmalloc(sizeof(*b) + (size_t)n * per + chains);
    memset(b, 0, sizeof(*b));
    b->kind = k;
    b->max = n;
    unsigned char *p = (unsigned char *)(b + 1);
    b->keys = (listpackEntry *)p;
    p += sizeof(listpackEntry) * (size_t)n;
    if (k == HASHPACK_HASH) {
        b->values = (listpackEntry *)p;
        p += sizeof(listpackEntry) * (size_t)n;
        if (chains) {
            b->head = (uint16_t *)p;
            b->next = b->head + 256;
            memset(b->head, 0xff, sizeof(uint16_t) * 256); /* 0xffff is no field. */
            p += chains;
        }
        b->tags = p;
    } else {
        b->scores = (double *)p;
        p += sizeof(double) * (size_t)n;
        b->txt = (char (*)[HASHPACK_TEXT_MAX])p;
        p += (size_t)HASHPACK_TEXT_MAX * n;
        b->tl = p;
        b->tags = p + n;
        b->tier = 1;
    }
    return b;
}

void hashpackBuildAdd(hashpackBuilder *b, const unsigned char *f, size_t flen,
                      const unsigned char *v, size_t vlen)
{
    listpackEntry fe;
    const unsigned int fsize = hashpackEntryOf(f, flen, &fe);
    const unsigned char tag = hashTagFor(f, flen);
    long found = -1;
    if (b->head) {
        for (uint16_t j = b->head[tag]; j != 0xffff; j = b->next[j]) {
            if (hashpackSameEntry(&b->keys[j], &fe)) {
                found = j;
                break;
            }
        }
    } else {
        for (unsigned int j = 0; j < b->count; j++) {
            if (b->tags[j] == tag && hashpackSameEntry(&b->keys[j], &fe)) {
                found = j;
                break;
            }
        }
    }
    if (found >= 0) {
        /* The field keeps its first position and takes the last value. */
        b->data -= hashpackEntrySize(&b->values[found]);
        b->data += hashpackEntryOf(v, vlen, &b->values[found]);
        return;
    }
    assert(b->count < b->max);
    const unsigned int i = b->count++;
    b->keys[i] = fe;
    b->tags[i] = tag;
    b->data += fsize + hashpackEntryOf(v, vlen, &b->values[i]);
    if (b->head) {
        b->next[i] = b->head[tag];
        b->head[tag] = (uint16_t)i;
    }
}

/* Record score i of a sorted set, without -0.0 or NaN. */
static void collectScore(hashpackBuilder *b, unsigned int i, double s) {
    char buf[MAX_D2STRING_CHARS];
    size_t blen;
    unsigned int t = scoreTierForText(s, buf, &blen);
    b->scores[i] = s;
    b->tl[i] = (unsigned char)blen;
    if (blen) {
        memcpy(b->txt[i], buf, blen);
    } else {
        size_t il = sdigits10((int64_t)s);
        if (il > b->maxintlen) b->maxintlen = il;
    }
    if (t > b->tier) b->tier = t;
}

void hashpackBuildAddScore(hashpackBuilder *b, double score, const unsigned char *ele, size_t len) {
    assert(b->count < b->max);
    const unsigned int i = b->count++;
    b->data += zsetEntryOf(ele, len, &b->keys[i]);
    b->tags[i] = zsetTagFor(ele, len);
    if (score == 0) score = 0; /* -0.0 is stored as 0, like hashpackInsertSorted() does. */
    collectScore(b, i, score);
}

unsigned int hashpackBuildCount(const hashpackBuilder *b) {
    return b->count;
}

unsigned char *hashpackBuildFinish(hashpackBuilder *b) {
    unsigned char *pk;
    if (b->kind == HASHPACK_HASH) {
        pk = buildWriteImpl(HASHPACK_HASH, b);
    } else {
        assert(b->count == b->max);
        pk = buildWriteImpl(HASHPACK_ZSET, b);
    }
    assert(pk != NULL); /* 65535 items of 127-byte entries are far below 4 GB. */
    zfree(b);
    return pk;
}

/* =========================================================================
 * Listpack conversion
 * ========================================================================= */

/* The pairs of listpack 'lp' into *np. Every entry is validated as it is
 * read: a listpack loaded without deep sanitization may be corrupt, and
 * must stay a listpack then, not assert here. The header count sizes the
 * walk; a listpack too long for it is counted first. Returns 0, or -1 if the
 * entries can't be the pairs of a hashpack (an odd or too high count). */
static int listpackPairs(unsigned char *lp, unsigned int *np) {
    const size_t lpbytes = lpBytes(lp);
    unsigned long entries = 0;
    const unsigned int hdrcount = (unsigned int)lp[4] | ((unsigned int)lp[5] << 8);
    if (hdrcount != UINT16_MAX) {
        entries = hdrcount;
    } else {
        unsigned char *p = lpValidateFirst(lp);
        while (p && *p != 0xFF) {
            unsigned char *q = p;
            if (!lpValidateNext(lp, &q, lpbytes)) return -1;
            entries++;
            p = q;
        }
    }
    if (entries % 2 || entries / 2 > HASHPACK_MAX_COUNT) return -1;
    *np = entries / 2;
    return 0;
}

/* Read and validate the next listpack entry into 'e', in hashpackEntryOf()
 * form. Returns its size in a hashpack, or -1 if the entry is corrupt,
 * missing, or too long for a hashpack. */
static inline int readListpackEntry(unsigned char *lp, unsigned char **p, size_t lpbytes,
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
        return (int)hashpackEntryOf(q + 1, len, e);
    }

    if (!lpValidateNextValue(lp, p, lpbytes, &vstr, &vlen, &vll)) return -1;
    if (vstr) {
        /* A canonical integer is stored as one, like a listpack would. */
        if (vlen > HASHPACK_MAX_LEN) return -1;
        return (int)hashpackEntryOf(vstr, vlen, e);
    }
    e->sval = NULL;
    e->slen = 0;
    e->lval = vll;
    return (int)hashpackIntWidth(vll);
}

/* Write the hash hashpack of 'lp', which has 'n' pairs, into 'pk', 'bound'
 * bytes. One walk checks and writes everything: each entry is validated and
 * read in one step, and each field gets its tag and is checked for a repeat
 * as it comes. Returns the hashpack's size, or 0 if the listpack can't be
 * one. */
static size_t hashWriteFromListpack(unsigned char *lp, unsigned int n, unsigned char *pk, size_t bound) {
    const size_t lpbytes = lpBytes(lp);
    unsigned char *p;
    unsigned char *tags = pk + HASHPACK_HDR_SIZE, *lens = tags + n, *data = lens + 2 * (size_t)n;
    hashpackTagChains chains;
    uint32_t stack_offs[HASHPACK_STACK_ITEMS];
    uint32_t *offs = NULL;
    const int chained = n > HASHPACK_SCAN_PAIRS;
    if (chained) {
        hashpackTagChainsInit(&chains, n);
        offs = n > HASHPACK_STACK_ITEMS ? zmalloc(sizeof(*offs) * n) : stack_offs;
    }
    size_t off = 0;
    int ok = 0;

    p = lpValidateFirst(lp);
    for (unsigned int i = 0; i < n; i++) {
        listpackEntry fe, ve;
        /* The field. A count higher than the entries is corruption. */
        int fsize = readListpackEntry(lp, &p, lpbytes, &fe);
        if (fsize < 0) goto done;
        unsigned char ibuf[LONG_STR_SIZE];
        const unsigned char *fs = fe.sval;
        size_t fl = fe.slen;
        if (!fs) {
            fl = ll2string((char *)ibuf, sizeof(ibuf), fe.lval);
            fs = ibuf;
        }
        const unsigned char tag = hashTagFor(fs, fl);

        /* A field must not repeat. The earlier fields are read back from
         * the hashpack being written. */
        if (chained) {
            for (uint16_t j = chains.head[tag]; j != 0xffff; j = chains.next[j])
                if (hashpackRawEntryIs(lens, data, 2 * (size_t)j, offs[j], &fe)) goto done;
            hashpackTagChainsAdd(&chains, tag, i);
            offs[i] = (uint32_t)off;
        } else {
            size_t joff = 0;
            for (unsigned int j = 0; j < i; j++) {
                if (tags[j] == tag && hashpackRawEntryIs(lens, data, 2 * (size_t)j, joff, &fe)) goto done;
                joff += (lens[2 * j] & HASHPACK_LEN_MASK) + (lens[2 * j + 1] & HASHPACK_LEN_MASK);
            }
        }

        /* The value. */
        int vsize = readListpackEntry(lp, &p, lpbytes, &ve);
        if (vsize < 0) goto done;
        /* Can't overflow 'bound' (see hashFromListpack()), but a corrupt
         * listpack must not make it write past the end either way. */
        if ((size_t)(data - pk) + off + fsize + vsize > bound) goto done;
        tags[i] = tag;
        lens[2 * i] = hashpackWriteEntry(data + off, &fe);
        off += fsize;
        lens[2 * i + 1] = hashpackWriteEntry(data + off, &ve);
        off += vsize;
    }
    /* So is a count lower than the entries. */
    if (p == NULL || *p == 0xFF) ok = 1;

done:
    if (chained) {
        hashpackTagChainsFree(&chains);
        if (offs != stack_offs) zfree(offs);
    }
    if (!ok) return 0;
    const size_t nbytes = (size_t)(data - pk) + off;
    hashpackSetBytes(pk, (uint32_t)nbytes);
    hashpackSetCount(pk, n);
    pk[6] = pk[7] = 0;
    return nbytes;
}

/* Written on the stack up to this size, then copied where it goes. */
#define HASHPACK_CONV_STACK 4096

/* The fast writer takes the common small hash: up to FAST_PAIRS pairs whose
 * entries are all integers or strings of up to 63 bytes, the listpack's
 * shortest string encoding. Anything else, a repeated field and corruption
 * included, makes it return 0 and is left to the general writer, which
 * decides. It writes into the HASHPACK_CONV_STACK buffer, which such entries
 * can't overflow, corrupt or not, so the walk checks only that each entry
 * ends before the terminator. It doesn't read the backlens, which the
 * hashpack doesn't keep. A RESTORE of an older payload runs it on every
 * call: on a hash of 3 short pairs it takes half the instructions of the
 * general writer. */
#define FAST_PAIRS 16
#define FAST_SLACK 16 /* A copy may write this many bytes past an entry. */
static_assert(HASHPACK_HDR_SIZE + 3 * FAST_PAIRS + 2 * FAST_PAIRS * 63 + FAST_SLACK <= HASHPACK_CONV_STACK,
              "the stack buffer must hold the fast writer's output");

/* hashTagFor() with XXH3's short path inline: XXH3_64bits_withSeed() returns
 * the same hash for up to 16 bytes, through a call and a dispatch on the
 * length. */
static inline unsigned char hashFastTag(const unsigned char *s, size_t len) {
    if (likely(len <= 16))
        return (unsigned char)(XXH3_len_0to16_64b(s, len, XXH3_kSecret, HASH_TAG_SEED) >> 56);
    return hashTagFor(s, len);
}

/* The decimal form of 'v', -9999 to 9999, at 'buf', as ll2string() writes
 * it. Returns its length. */
static inline unsigned int smallIntString(int v, unsigned char *buf) {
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
static inline int fastInt(const unsigned char **pp, const unsigned char *last, int64_t *v) {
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
    *v = hashpackLoadInt(q + 1, w);
    *pp = q + w + 2;
    return 1;
}

/* Write integer 'v' at 'd' in its smallest width. Returns its lens[] byte. */
static inline unsigned char fastWriteInt(unsigned char *d, int64_t v) {
    const unsigned int w = hashpackIntWidth(v);
    hashpackStoreInt(d, v, w);
    return HASHPACK_LEN_INT | w;
}

/* Write the listpack string (s, len), at most 63 bytes, at 'd' the way a
 * hashpack stores it, and return its lens[] byte. It is an integer if it is
 * the canonical form of an int64, which a listpack written by Redis never
 * holds as a string but a payload can, so only a string that starts with
 * '-' or a digit is parsed. The one compare also takes '.' and '/', which
 * aren't numbers, and reads the backlen (1) of an empty string, which it
 * rejects. A string with 8 or 16 bytes after its start, before the end of
 * the listpack 'end', is copied with one move of that size: the extra bytes
 * go where the next entries go, or into FAST_SLACK. */
static inline unsigned char fastWriteString(unsigned char *d, const unsigned char *s,
                                            unsigned int len, const unsigned char *end)
{
    long long v;
    if (unlikely((unsigned char)(s[0] - '-') <= '9' - '-') && hashpackIsInt(s, len, &v))
        return fastWriteInt(d, v);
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
hashFastRepeat(const unsigned char *tags, const unsigned char *lens, const unsigned char *data,
               unsigned int i, unsigned char tag, unsigned char lf, const unsigned char *d)
{
    for (unsigned int j = 0; j < i; j++) {
        if (tags[j] == tag && lens[2 * j] == lf &&
            memcmp(data + hashpackSumLens(lens, 0, 2 * (size_t)j), d, lf & HASHPACK_LEN_MASK) == 0)
            return 1;
    }
    return 0;
}

static inline size_t lpBytesOf(const unsigned char *lp) {
    return (size_t)lp[0] | ((size_t)lp[1] << 8) | ((size_t)lp[2] << 16) | ((size_t)lp[3] << 24);
}

/* The fast writer (see above), into the HASHPACK_CONV_STACK buffer 'pk'.
 * Returns the hashpack's size, or 0 if the general writer must decide. Out
 * of line on purpose: inlined into hashFromListpack(), 'pk' is its stack
 * buffer, and with _FORTIFY_SOURCE=3, the default of Ubuntu's GCC, the
 * compiler then keeps the bytes left in the buffer up to date at every step
 * of the walk, for the checked copies: 10% more instructions on 3 pairs, 90%
 * on 50. */
static __attribute__((noinline)) size_t
hashWriteFromListpackFast(const unsigned char *lp, unsigned int n, unsigned char *pk) {
    const unsigned char *end = lp + lpBytesOf(lp), *last = end - 1;
    const unsigned char *p = lp + 6; /* After the listpack header. */
    unsigned char *tags = pk + HASHPACK_HDR_SIZE, *lens = tags + n, *data = lens + 2 * (size_t)n;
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
            tag = hashFastTag(s, l);
            lf = fastWriteString(d, s, l, end);
        } else {
            if (!fastInt(&p, last, &v)) return 0;
            unsigned char buf[HASHPACK_ENTRY_BUF];
            const size_t len = v >= -9999 && v <= 9999 ? smallIntString((int)v, buf)
                                                       : (size_t)ll2string((char *)buf, sizeof(buf), v);
            tag = hashTagFor(buf, len);
            lf = fastWriteInt(d, v);
        }
        const uint64_t bit = (uint64_t)1 << (tag & 63);
        if (unlikely(seen[tag >> 6] & bit) && hashFastRepeat(tags, lens, data, i, tag, lf, d))
            return 0;
        seen[tag >> 6] |= bit;
        tags[i] = tag;
        lens[2 * i] = lf;
        d += lf & HASHPACK_LEN_MASK;

        /* The value. */
        b = p[0];
        if ((b & 0xC0) == 0x80) {
            const unsigned int l = b & 0x3F;
            const unsigned char *s = p + 1;
            p = s + l + 1;
            if (p > last) return 0;
            lv = fastWriteString(d, s, l, end);
        } else {
            if (!fastInt(&p, last, &v)) return 0;
            lv = fastWriteInt(d, v);
        }
        lens[2 * i + 1] = lv;
        d += lv & HASHPACK_LEN_MASK;
    }
    if (*p != 0xFF) return 0; /* More entries than the header count. */
    const size_t nbytes = (size_t)(d - pk);
    hashpackSetBytes(pk, (uint32_t)nbytes);
    hashpackSetCount(pk, n);
    pk[6] = pk[7] = 0;
    return nbytes;
}

/* The hash hashpack of 'lp', written into the listpack's own allocation,
 * which it rarely outgrows, or NULL. An entry never takes more bytes in a
 * hashpack than in a listpack (one length byte against a header and a
 * backlen of at least one byte each), so the listpack size plus a tag per
 * pair and the longer header is enough. */
static unsigned char *hashFromListpack(unsigned char *lp) {
    unsigned char stackbuf[HASHPACK_CONV_STACK];
    unsigned int n;
    if (listpackPairs(lp, &n) < 0) return NULL;
    const size_t lpbytes = lpBytesOf(lp);
    const size_t bound = lpbytes + n + 1;
    if (bound < HASHPACK_HDR_SIZE + 3 * (size_t)n) return NULL; /* Count past the end. */
    unsigned char *buf = stackbuf;
    size_t nbytes = n <= FAST_PAIRS ? hashWriteFromListpackFast(lp, n, buf) : 0;
    if (nbytes == 0) {
        if (bound > sizeof(stackbuf)) buf = zmalloc(bound);
        nbytes = hashWriteFromListpack(lp, n, buf, bound);
        if (nbytes == 0) {
            if (buf != stackbuf) zfree(buf);
            return NULL;
        }
    }
    /* It shrinks only when it would leave a size class: classes are at
     * least 16 bytes apart up to 128 bytes and wider above, so less than 16
     * bytes left over never frees anything, and a realloc call costs as much
     * as the rest of a small conversion. A listpack is allocated at its size
     * (the RDB loader allocates exactly the bytes it reads), so a hashpack
     * that rounds up to the same multiple of 16 is in its size class, and
     * the allocator isn't asked. */
    if (nbytes > lpbytes) lp = zrealloc(lp, nbytes);
    memcpy(lp, buf, nbytes);
    if (nbytes < lpbytes && (nbytes + 15) / 16 != (lpbytes + 15) / 16 &&
        zmalloc_usable_size(lp) - nbytes >= 16)
        lp = zrealloc(lp, nbytes);
    if (buf != stackbuf) zfree(buf);
    return lp;
}

/* Compare two members by their string form, like zzlCompareElements(). */
static int zsetCompareEntries(const listpackEntry *a, const listpackEntry *b) {
    unsigned char abuf[LONG_STR_SIZE], bbuf[LONG_STR_SIZE];
    const unsigned char *as = a->sval, *bs = b->sval;
    size_t al = a->slen, bl = b->slen;
    if (!as) {
        al = ll2string((char *)abuf, sizeof(abuf), a->lval);
        as = abuf;
    }
    if (!bs) {
        bl = ll2string((char *)bbuf, sizeof(bbuf), b->lval);
        bs = bbuf;
    }
    return cmpBytes(as, al, bs, bl);
}

/* The sorted set hashpack of 'lp', a new allocation, or NULL. One walk over
 * the listpack checks and collects everything: each entry is validated and
 * read in one step, and each member gets its tag and is checked for a repeat
 * (in its tag's chain) and for order as it comes. The hashpack is then
 * written from what was collected. */
static unsigned char *zsetFromListpack(unsigned char *lp) {
    const size_t lpbytes = lpBytes(lp);
    unsigned int n;
    if (listpackPairs(lp, &n) < 0) return NULL;

    listpackEntry stack_members[COLLECT_STACK_ITEMS];
    double stack_scores[COLLECT_STACK_ITEMS];
    /* The canonical text of each non-integer score: the listpack may hold
     * text an older version formatted differently, and replies copy it. */
    char stack_txt[COLLECT_STACK_ITEMS][HASHPACK_TEXT_MAX];
    unsigned char stack_tl[COLLECT_STACK_ITEMS], stack_tags[COLLECT_STACK_ITEMS];
    const int heap = n > COLLECT_STACK_ITEMS;
    hashpackBuilder c;
    memset(&c, 0, sizeof(c));
    c.kind = HASHPACK_ZSET;
    c.max = c.count = n;
    c.keys = heap ? zmalloc(sizeof(*c.keys) * n) : stack_members;
    c.scores = heap ? zmalloc(sizeof(*c.scores) * n) : stack_scores;
    c.txt = heap ? zmalloc(sizeof(*c.txt) * n) : stack_txt;
    c.tl = heap ? zmalloc(n) : stack_tl;
    c.tags = heap ? zmalloc(n) : stack_tags;
    c.tier = 1;
    hashpackTagChains chains;
    hashpackTagChainsInit(&chains, n);
    unsigned char *pk = NULL;

    unsigned char *p = lpValidateFirst(lp);
    for (unsigned int i = 0; i < n; i++) {
        unsigned char *vstr;
        unsigned int vlen = 0;
        long long vll = 0;

        /* The member. A count higher than the entries is corruption. */
        if (p == NULL || *p == 0xFF) goto done;
        if (!lpValidateNextValue(lp, &p, lpbytes, &vstr, &vlen, &vll)) goto done;
        unsigned char ibuf[LONG_STR_SIZE];
        const unsigned char *ms = vstr;
        size_t ml = vlen;
        if (vstr) {
            if (vlen > HASHPACK_MAX_LEN) goto done;
            /* A canonical integer is stored as one, like a listpack would. */
            c.data += zsetEntryOf(vstr, vlen, &c.keys[i]);
        } else {
            c.keys[i].sval = NULL;
            c.keys[i].slen = 0;
            c.keys[i].lval = vll;
            c.data += hashpackIntWidth(vll);
            ml = ll2string((char *)ibuf, sizeof(ibuf), vll);
            ms = ibuf;
        }

        /* A member may repeat with another score and still be in order. */
        const unsigned char tag = zsetTagFor(ms, ml);
        c.tags[i] = tag;
        for (uint16_t j = chains.head[tag]; j != 0xffff; j = chains.next[j])
            if (hashpackSameEntry(&c.keys[j], &c.keys[i])) goto done;
        hashpackTagChainsAdd(&chains, tag, i);

        /* The score. */
        if (p == NULL || *p == 0xFF) goto done;
        if (!lpValidateNextValue(lp, &p, lpbytes, &vstr, &vlen, &vll)) goto done;
        double s = vstr ? fast_float_strtod((char *)vstr, vlen, NULL) : (double)vll;
        if (isnan(s)) goto done;
        if (s == 0) s = 0;
        /* Strictly ordered by (score, member): a corrupt listpack stays. */
        if (i > 0 && (s < c.scores[i - 1] ||
                      (s == c.scores[i - 1] && zsetCompareEntries(&c.keys[i - 1], &c.keys[i]) >= 0)))
            goto done;
        collectScore(&c, i, s);
    }
    /* So is a count lower than the entries. The writer returns NULL too, for
     * a hashpack that would be too big. */
    if (p == NULL || *p == 0xFF) pk = buildWriteImpl(HASHPACK_ZSET, &c);

done:
    if (heap) {
        zfree(c.keys); zfree(c.scores); zfree(c.txt); zfree(c.tl); zfree(c.tags);
    }
    hashpackTagChainsFree(&chains);
    return pk;
}

unsigned char *hashpackFromListpack(hashpackKind k, unsigned char *lp) {
    if (k == HASHPACK_HASH) return hashFromListpack(lp);
    unsigned char *pk = zsetFromListpack(lp);
    if (pk) zfree(lp);
    return pk;
}

unsigned char *hashpackFromListpackLoad(hashpackKind k, unsigned char *lp, size_t size, size_t max_items) {
    /* lpValidateIntegrity() without deep: the header can be read, its size
     * is the allocation's, and the last byte is the terminator. */
    if (size < 7 || lpBytesOf(lp) != size || lp[size - 1] != 0xFF) return NULL;
    const unsigned int count = (unsigned int)lp[4] | ((unsigned int)lp[5] << 8);
    if (count == 0 || count == UINT16_MAX || count / 2 > max_items) return NULL;
    return hashpackFromListpack(k, lp);
}

/* The listpack of a hashpack is written in one pass into a buffer of
 * listpackBound() bytes. A string entry takes its bytes plus at most
 * LP_WRITE_STRING_MAX(0), an integer entry at most LP_WRITE_INTEGER_MAX,
 * which is no more, and a score at most a string of HASHPACK_TEXT_MAX
 * bytes. */
static_assert(LP_WRITE_INTEGER_MAX <= LP_WRITE_STRING_MAX(0),
              "an integer entry must fit the bound of an empty string entry");

HASHPACK_INLINE size_t listpackBound(hashpackKind k, const unsigned char *pk) {
    const size_t datalen = hashpackBytes(pk) - (size_t)(hashpackData(k, pk) - pk);
    const size_t n = hashpackCount(pk);
    if (k == HASHPACK_HASH) return LP_WRITE_START + 1 + datalen + 2 * n * LP_WRITE_STRING_MAX(0);
    return LP_WRITE_START + 1 + datalen + n * (LP_WRITE_INTEGER_MAX + LP_WRITE_STRING_MAX(HASHPACK_TEXT_MAX));
}

HASHPACK_INLINE unsigned char *toListpackImpl(hashpackKind k, const unsigned char *pk) {
    const unsigned int n = hashpackCount(pk), S = hashpackStride(k);
    const unsigned int tier = hashpackScoreTier(pk), w = hashpackSlotWidth(k, pk);
    const unsigned char *sc = hashpackSlots(pk), *lens = hashpackLens(k, pk), *d = hashpackData(k, pk);
    unsigned char *lp = zmalloc(listpackBound(k, pk));
    unsigned char *p = lp + LP_WRITE_START;
    for (unsigned int i = 0; i < n; i++) {
        for (unsigned int j = 0; j < S; j++) {
            const unsigned char l = lens[(size_t)S * i + j];
            const unsigned int sz = l & HASHPACK_LEN_MASK;
            if (l & HASHPACK_LEN_INT) p = lpWriteIntegerEntry(p, hashpackLoadInt(d, sz));
            else p = lpWriteStringEntry(p, d, sz);
            d += sz;
        }
        if (k == HASHPACK_ZSET) {
            /* A score goes out as zzlInsertAt() stores it. A text score is
             * its d2string() text, which the listpack keeps as an integer
             * entry when it reads as one; an integer tier holds what
             * d2string() prints as an integer. */
            const unsigned char *slot = sc + (size_t)i * w;
            if (tier & HASHPACK_TIER_TEXT) p = lpWriteStringEntry(p, slot + 1, slot[0]);
            else p = lpWriteIntegerEntry(p, hashpackLoadInt(slot, w));
        }
    }
    size_t bytes = lpWriteFinish(lp, p, 2 * (unsigned long)n);
    return zrealloc(lp, bytes);
}

unsigned char *hashpackToListpack(hashpackKind k, const unsigned char *pk) {
    return k == HASHPACK_HASH ? toListpackImpl(HASHPACK_HASH, pk) : toListpackImpl(HASHPACK_ZSET, pk);
}

/* =========================================================================
 * Checks shared by the RDB loader and the debug self-check
 * ========================================================================= */

/* Whether 'tier' is one a sorted set can have. */
static inline int scoreTierValid(unsigned int tier) {
    if (tier & HASHPACK_TIER_TEXT)
        return (tier & ~(HASHPACK_TIER_TEXT | 0x3fu)) == 0 &&
               hashpackTierWidth(tier) >= 2 && hashpackTierWidth(tier) <= HASHPACK_TEXT_MAX + 1;
    return tier == 1 || tier == 2 || tier == 3 || tier == 4 || tier == 6 || tier == 8;
}

/* The layout of a hashpack of 'size' bytes, at least HASHPACK_HDR_SIZE: the
 * header (and a sorted set's tier), every section inside the blob, integer
 * entries 1 to 8 bytes wide and entry sizes that fill the data area exactly.
 * Returns NULL if it is valid, else what is wrong. */
HASHPACK_INLINE const char *checkLayout(hashpackKind k, const unsigned char *pk, size_t size) {
    if (hashpackBytes(pk) != size) return "bytes do not match the size";
    if (k == HASHPACK_HASH) {
        if (pk[6] != 0 || pk[7] != 0) return "flags not zero";
    } else {
        if (!scoreTierValid(hashpackScoreTier(pk))) return "bad tier";
        if (pk[7] != 0) return "flags not zero";
    }
    const unsigned int n = hashpackCount(pk), S = hashpackStride(k);
    const size_t fixed = HASHPACK_HDR_SIZE + (size_t)n * (hashpackSlotWidth(k, pk) + 1 + S);
    if (fixed > size) return "sections past the end";
    return hashpackCheckLens(hashpackLens(k, pk), (size_t)S * n, size - fixed);
}

/* Whether the 'len' bytes at 't' are the text d2string() prints for 'score',
 * which is never -0.0 in a hashpack. */
static inline int scoreTextCanonical(const unsigned char *t, size_t len, double score) {
    char buf[MAX_D2STRING_CHARS];
    if (score == 0 && signbit(score)) return 0;
    const size_t clen = (size_t)d2string(buf, sizeof(buf), score);
    return clen == len && memcmp(buf, t, len) == 0;
}

/* Whether score text read from an RDB file or a RESTORE payload can be copied
 * as it is. Replies, ZSCAN and the AOF rewrite send it, so ZADD and RESP3
 * clients must read it back as the same score. fast_float_strtod() reads
 * inf and infinity, and strtod() also hex, so reject text that only overflows
 * to inf, underflows to 0, or is hex. Formatting it, as deep sanitization
 * does in scoreTextCanonical(), costs a d2string() per score. */
static inline int scoreTextPlain(const unsigned char *t, size_t len, double score) {
    if (isinf(score))
        return (len == 3 && memcmp(t, "inf", 3) == 0) || (len == 4 && memcmp(t, "-inf", 4) == 0);
    if (score == 0) {
        /* Underflow: a zero is a zero mantissa, whatever the exponent. */
        for (size_t k = 0; k < len && (t[k] | 0x20) != 'e'; k++)
            if (t[k] >= '1' && t[k] <= '9') return 0;
    }
    /* Hex, which only strtod() reads: [sign]0x... */
    const size_t h = t[0] == '-' || t[0] == '+';
    return !(h + 1 < len && t[h] == '0' && (t[h + 1] | 0x20) == 'x');
}

/* Whether (score, m) sorts strictly after (pscore, pm), as each member of a
 * sorted set sorts after the one before it. Neither score is NaN. */
static inline int zsetPairAfter(double pscore, const unsigned char *pm, size_t plen,
                                double score, const unsigned char *m, size_t len)
{
    return score > pscore || (score == pscore && cmpBytes(pm, plen, m, len) < 0);
}

/* =========================================================================
 * RDB loading
 * ========================================================================= */

/* Up to this many pairs, the deep check of a hash looks for a repeated field
 * in the chain of its tag, and above it in a chain by a keyed hash (see
 * hashValidateIntegrity()). One chain of all the fields takes
 * n * (n - 1) / 2 compares, 8128 here. */
#define HASHPACK_TAG_CHAIN_PAIRS 128

static int hashValidateIntegrity(const unsigned char *pk, size_t size, int deep) {
    /* The header and the sections inside the blob: every access relies on
     * them. A shallow check stops here and trusts the entries, as a
     * listpack's does. */
    if (size < HASHPACK_HDR_SIZE || checkLayout(HASHPACK_HASH, pk, size) != NULL) return 0;
    if (!deep) return 1;
    const unsigned int n = hashpackCount(pk);
    const unsigned char *tags = hashpackTags(HASHPACK_HASH, pk), *lens = hashpackLens(HASHPACK_HASH, pk);
    const unsigned char *data = hashpackData(HASHPACK_HASH, pk);

    /* No repeated field. Up to HASHPACK_TAG_CHAIN_PAIRS pairs a repeat is
     * looked for in its tag's chain, as the listpack conversion does. Above
     * that the tags can't be relied on to spread the fields: they are 8 bits
     * of a hash whose seed is part of the format, so a payload can give every
     * field the same tag, and one chain of 65535 fields takes 2 billion
     * compares. The fields are chained instead by the hash of dict.c, whose
     * seed is random, into at least as many chains as pairs. */
    hashpackTagChains chains;
    hashpackTagChainsInit(&chains, n);
    uint16_t *head = chains.head;
    size_t mask = 0xff;
    if (n > HASHPACK_TAG_CHAIN_PAIRS) {
        while (mask + 1 < n) mask = mask << 1 | 1;
        head = zmalloc(sizeof(*head) * (mask + 1));
        memset(head, 0xff, sizeof(*head) * (mask + 1)); /* 0xffff is no field. */
    }
    uint32_t stack_offs[HASHPACK_STACK_ITEMS];
    uint32_t *offs = n > HASHPACK_STACK_ITEMS ? zmalloc(sizeof(*offs) * n) : stack_offs;
    size_t off = 0;
    int valid = 0;

    for (unsigned int i = 0; i < n; i++) {
        const unsigned char lf = lens[2 * i], lv = lens[2 * i + 1];
        const unsigned char tag = tags[i];
        /* The canonical forms hashpackWriteEntry() writes, and the tags. */
        if (!hashpackEntryCanonical(data + off, lf) ||
            !hashpackEntryCanonical(data + off + (lf & HASHPACK_LEN_MASK), lv))
            goto done;
        unsigned char buf[HASHPACK_ENTRY_BUF];
        size_t slen;
        const unsigned char *s = hashpackKeyString(HASHPACK_HASH, pk, i, off, buf, &slen);
        if (tag != hashTagFor(s, slen)) goto done;
        /* With canonical forms and right tags, a repeat is the same entry,
         * length byte and bytes, in the same chain: the stored forms are
         * hashed and compared, with no integer formatting. */
        const unsigned int fsize = lf & HASHPACK_LEN_MASK;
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
        off += fsize + (lv & HASHPACK_LEN_MASK);
    }
    valid = 1;

done:
    if (head != chains.head) zfree(head);
    hashpackTagChainsFree(&chains);
    if (offs != stack_offs) zfree(offs);
    return valid;
}

static int zsetValidateIntegrity(unsigned char *pk, size_t size, int deep) {
    /* The header, the tier, and the sections inside the blob. */
    if (size < HASHPACK_HDR_SIZE || checkLayout(HASHPACK_ZSET, pk, size) != NULL) return 0;
    const unsigned int n = hashpackCount(pk), tier = hashpackScoreTier(pk), w = hashpackTierWidth(tier);
    const int text = (tier & HASHPACK_TIER_TEXT) != 0;
    unsigned char *tags = hashpackTags(HASHPACK_ZSET, pk);
    const unsigned char *lens = hashpackLens(HASHPACK_ZSET, pk), *members = hashpackData(HASHPACK_ZSET, pk);

    /* The content every function relies on: strictly ordered by (score,
     * member), no NaN, no repeated member. A repeat is looked for in its
     * tag's chain, as zsetFromListpack() does. */
    hashpackTagChains chains;
    hashpackTagChainsInit(&chains, n);
    uint32_t stack_offs[COLLECT_STACK_ITEMS];
    uint32_t *offs = n > COLLECT_STACK_ITEMS ? zmalloc(sizeof(*offs) * n) : stack_offs;
    /* Member i's string form goes to buf[i & 1], so the previous one stays. */
    unsigned char buf[2][HASHPACK_ENTRY_BUF];
    const unsigned char *prev = NULL;
    size_t prevlen = 0, off = 0;
    double prevscore = 0;
    int valid = 0;

    for (unsigned int i = 0; i < n; i++) {
        const unsigned char l = lens[i];
        size_t slen;
        const unsigned char *s = hashpackKeyString(HASHPACK_ZSET, pk, i, off, buf[i & 1], &slen);
        /* The canonical member forms hashpackWriteEntry() writes. */
        if (deep && !hashpackEntryCanonical(members + off, l)) goto done;

        /* Tags depend on the hash seed, so the saved ones are not read. */
        const unsigned char tag = zsetTagFor(s, slen);
        tags[i] = tag;
        for (uint16_t j = chains.head[tag]; j != 0xffff; j = chains.next[j]) {
            unsigned char jbuf[HASHPACK_ENTRY_BUF];
            size_t jlen;
            const unsigned char *js = hashpackKeyString(HASHPACK_ZSET, pk, j, offs[j], jbuf, &jlen);
            if (jlen == slen && memcmp(js, s, slen) == 0) goto done;
        }
        hashpackTagChainsAdd(&chains, tag, i);
        offs[i] = (uint32_t)off;

        double score;
        const unsigned char *slot = hashpackSlots(pk) + (size_t)i * w;
        if (text) {
            if (slot[0] < 1 || slot[0] > w - 1) goto done;
            /* A number and nothing else: a RESP3 reply copies the text after
             * ',' with no length, so a CR or LF in it would inject a reply.
             * The strtod() fallback skips leading whitespace, which is all at
             * or below ' ', like every control byte, hence the first byte
             * check. The text must also read back as the same score, see
             * scoreTextPlain(). */
            char *end;
            score = fast_float_strtod((const char *)slot + 1, slot[0], &end);
            if (isnan(score) || slot[1] <= ' ' || end != (char *)slot + 1 + slot[0])
                goto done;
            if (deep ? !scoreTextCanonical(slot + 1, slot[0], score)
                     : !scoreTextPlain(slot + 1, slot[0], score)) goto done;
        } else {
            if (tier == 8) {
                /* The integer tiers hold -2^62 to 2^62 (scoreIntTier()), and
                 * widening a set to text relies on it. With 'deep', also
                 * only integers a double holds exactly, as a sorted set
                 * writes. */
                int64_t v = hashpackLoadInt(slot, 8);
                if (v < -((int64_t)1 << 62) || v > ((int64_t)1 << 62)) goto done;
                if (deep && (int64_t)(double)v != v) goto done;
            }
            score = hashpackDecodeScore(slot, tier);
        }
        if (i > 0 && !zsetPairAfter(prevscore, prev, prevlen, score, s, slen)) goto done;
        prevscore = score;
        prev = s;
        prevlen = slen;
        off += l & HASHPACK_LEN_MASK;
    }
    valid = 1;

done:
    hashpackTagChainsFree(&chains);
    if (offs != stack_offs) zfree(offs);
    return valid;
}

int hashpackValidateIntegrity(hashpackKind k, unsigned char *pk, size_t size, int deep) {
    return k == HASHPACK_HASH ? hashValidateIntegrity(pk, size, deep) : zsetValidateIntegrity(pk, size, deep);
}

HASHPACK_INLINE void computeTagsImpl(hashpackKind k, unsigned char *pk) {
    const unsigned int n = hashpackCount(pk);
    unsigned char *tags = hashpackTags(k, pk);
    size_t off = 0;
    for (unsigned int i = 0; i < n; i++) {
        unsigned char buf[HASHPACK_ENTRY_BUF];
        size_t slen;
        const unsigned char *s = hashpackKeyString(k, pk, i, off, buf, &slen);
        tags[i] = tagFor(k, s, slen);
        off += hashpackItemSize(k, pk, i);
    }
}

void hashpackComputeTags(hashpackKind k, unsigned char *pk) {
    if (k == HASHPACK_HASH) computeTagsImpl(HASHPACK_HASH, pk);
    else computeTagsImpl(HASHPACK_ZSET, pk);
}

/* =========================================================================
 * Self-check
 * ========================================================================= */

#define CHECK_FAIL(msg) do { if (err) *err = (msg); goto done; } while (0)

static int hashValidate(const unsigned char *pk, const char **err) {
    int valid = 0;
    const size_t bytes = hashpackBytes(pk);
    if (bytes < HASHPACK_HDR_SIZE) CHECK_FAIL("bytes below header size");
    const char *layout = checkLayout(HASHPACK_HASH, pk, bytes);
    if (layout) CHECK_FAIL(layout);
    const unsigned int n = hashpackCount(pk);
    const unsigned char *tags = hashpackTags(HASHPACK_HASH, pk), *lens = hashpackLens(HASHPACK_HASH, pk);
    const unsigned char *data = hashpackData(HASHPACK_HASH, pk);
    size_t off = 0;
    for (unsigned int i = 0; i < n; i++) {
        const unsigned char lf = lens[2 * i], lv = lens[2 * i + 1];
        if (!hashpackEntryCanonical(data + off, lf) ||
            !hashpackEntryCanonical(data + off + (lf & HASHPACK_LEN_MASK), lv))
            CHECK_FAIL("entry not in its canonical form");
        unsigned char buf[HASHPACK_ENTRY_BUF];
        size_t slen, foff = 0;
        const unsigned char *s = hashpackKeyString(HASHPACK_HASH, pk, i, off, buf, &slen);
        if (tags[i] != hashTagFor(s, slen)) CHECK_FAIL("tag mismatch");
        if (hashpackFind(HASHPACK_HASH, pk, s, slen, &foff) != (long)i || foff != off)
            CHECK_FAIL("field lookup mismatch");
        off += (lf & HASHPACK_LEN_MASK) + (lv & HASHPACK_LEN_MASK);
    }
    valid = 1;
done:
    return valid;
}

static int zsetValidate(const unsigned char *pk, const char **err) {
    const size_t bytes = hashpackBytes(pk);
    unsigned char *copy = NULL;
    int valid = 0;
    if (bytes < HASHPACK_HDR_SIZE) CHECK_FAIL("bytes below header size");
    const unsigned int n = hashpackCount(pk);

    /* What a deep-sanitized load accepts, checked on a copy, which gets the
     * tags this process computes. */
    copy = hashpackDup(pk);
    if (!zsetValidateIntegrity(copy, bytes, 1)) CHECK_FAIL("fails deep sanitization");
    if (memcmp(hashpackTags(HASHPACK_ZSET, copy), hashpackTags(HASHPACK_ZSET, pk), n) != 0)
        CHECK_FAIL("tag mismatch");
    /* The tier is the narrowest that holds the scores, see narrowLost(). */
    copy = hashpackNarrow(copy);
    if (hashpackScoreTier(copy) != hashpackScoreTier(pk)) CHECK_FAIL("tier wider than the scores need");

    hashpackPos pos = {0, 0};
    for (unsigned int i = 0; i < n; i++) {
        unsigned char sbuf[HASHPACK_ENTRY_BUF];
        size_t slen;
        const unsigned char *s = hashpackKeyString(HASHPACK_ZSET, pk, i, pos.off, sbuf, &slen);
        if (hashpackFind(HASHPACK_ZSET, pk, s, slen, NULL) != (long)i) CHECK_FAIL("member lookup mismatch");
        hashpackPosNext(HASHPACK_ZSET, pk, &pos);
    }
    valid = 1;

done:
    if (copy) hashpackFree(copy);
    return valid;
}

#undef CHECK_FAIL

int hashpackValidate(hashpackKind k, const unsigned char *pk, const char **err) {
    return k == HASHPACK_HASH ? hashValidate(pk, err) : zsetValidate(pk, err);
}

void hashpackVerify(hashpackKind k, const unsigned char *pk) {
    const char *err = NULL;
    if (!hashpackValidate(k, pk, &err)) {
        _serverAssert(err, __FILE__, __LINE__);
    }
}

/* =========================================================================
 * Tests
 * ========================================================================= */

#ifdef REDIS_TEST
#include <stdio.h>
#include "testhelp.h"
#include "sds.h"

#define UNUSED(x) (void)(x)

/* A key pool: words, integers in canonical and other forms, the empty
 * string and long strings up to HASHPACK_MAX_LEN bytes. */
static sds *testKeys(int n) {
    sds *keys = zmalloc(sizeof(sds) * n);
    for (int i = 0; i < n; i++) {
        switch (i % 6) {
        case 0: keys[i] = sdscatprintf(sdsempty(), "field:%d", i); break;
        case 1: keys[i] = sdsfromlonglong((long long)i * (i % 4 ? 37 : -1000003)); break;
        case 2: keys[i] = sdscatprintf(sdsempty(), "%03d", i % 100); break; /* "007" stays a string. */
        case 3: keys[i] = i == 3 ? sdsempty() : sdscatprintf(sdsempty(), "k%d", i); break;
        case 4: {
            keys[i] = sdsnewlen(NULL, 64 + i % (HASHPACK_MAX_LEN - 63));
            for (size_t j = 0; j < sdslen(keys[i]); j++) keys[i][j] = 'a' + (i + j) % 26;
            break;
        }
        default: keys[i] = sdsfromlonglong(i % 2 ? INT64_MAX - i : INT64_MIN + i); break;
        }
    }
    return keys;
}

static void testFreeKeys(sds *keys, int n) {
    for (int i = 0; i < n; i++) sdsfree(keys[i]);
    zfree(keys);
}

/* A score that moves between the tiers: small and large integers, halves,
 * thirds, -0.0, and text that needs the widest slots. */
static double testScore(void) {
    switch (rand() % 8) {
    case 0: return rand() % 200 - 100;
    case 1: return (double)((1LL << 40) + rand() % 1000) * (rand() % 2 ? 1 : -1);
    case 2: return rand() % 100 + 0.5;
    case 3: return (rand() % 100) / 3.0;
    case 4: return -0.0;
    case 5: return 1e20 * (rand() % 2 ? 1 : -1);
    case 6: return 4611686018427387904.0 * (rand() % 2 ? 1 : -1); /* 2^62, the integer limit. */
    default: return rand() % 5;
    }
}

typedef struct { sds key, val; double score; } testItem;

static int testItemCmp(const void *a, const void *b) {
    const testItem *x = a, *y = b;
    if (x->score != y->score) return x->score < y->score ? -1 : 1;
    return cmpBytes(x->key, sdslen(x->key), y->key, sdslen(y->key));
}

/* Whether the hashpack holds the model's items, in its order. The test
 * helpers are always inlined, so the kind they are given is a constant. */
HASHPACK_INLINE int testMatches(hashpackKind k, const unsigned char *pk, testItem *items, int n) {
    if ((int)hashpackCount(pk) != n) return 0;
    hashpackPos pos = {0, 0};
    for (int i = 0; i < n; i++) {
        unsigned char buf[HASHPACK_ENTRY_BUF];
        size_t len;
        const unsigned char *s = hashpackKeyString(k, pk, (unsigned int)i, pos.off, buf, &len);
        if (len != sdslen(items[i].key) || memcmp(s, items[i].key, len) != 0) return 0;
        if (k == HASHPACK_HASH) {
            s = hashpackValueString(pk, (unsigned int)i, pos.off, buf, &len);
            if (len != sdslen(items[i].val) || memcmp(s, items[i].val, len) != 0) return 0;
        } else if (hashpackScoreAt(pk, (unsigned int)i) != items[i].score) {
            return 0;
        }
        hashpackPosNext(k, pk, &pos);
    }
    return 1;
}

/* The listpack of a hashpack converts back to the same bytes. */
HASHPACK_INLINE int testRoundTrip(hashpackKind k, const unsigned char *pk) {
    unsigned char *back = hashpackFromListpack(k, hashpackToListpack(k, pk));
    int same = back && hashpackBytes(back) == hashpackBytes(pk) && memcmp(back, pk, hashpackBytes(pk)) == 0;
    hashpackFree(back);
    return same;
}

/* Random inserts, updates and deletes, each checked against a model. */
HASHPACK_INLINE int testRandomOps(hashpackKind k, int ops, int maxitems) {
    const int nkeys = 3 * maxitems;
    sds *keys = testKeys(nkeys);
    testItem *items = zmalloc(sizeof(*items) * (maxitems + 1));
    int n = 0, ok = 1;
    unsigned char *pk = hashpackNew(k);
    for (int op = 0; op < ops && ok; op++) {
        sds key = keys[rand() % nkeys];
        int j = 0;
        while (j < n && sdscmp(items[j].key, key) != 0) j++;
        if (rand() % 3 == 0) {
            /* Delete, one item or, in a sorted set, a run of them. */
            size_t off = 0;
            long i = hashpackFind(k, pk, (unsigned char *)key, sdslen(key), &off);
            if ((i >= 0) != (j < n) || (i >= 0 && i != j)) { ok = 0; break; }
            if (i < 0) continue;
            if (k == HASHPACK_HASH) {
                if (off != hashpackItemOffset(k, pk, (unsigned int)i)) { ok = 0; break; }
                pk = hashpackDeleteAt(k, pk, (unsigned int)i, off);
                sdsfree(items[i].key);
                sdsfree(items[i].val);
                memmove(items + i, items + i + 1, sizeof(*items) * (n - i - 1));
                n--;
            } else {
                int cnt = 1 + rand() % 3;
                if (i + cnt > n) cnt = n - (int)i;
                pk = hashpackDeleteRange(k, pk, (unsigned int)i, (unsigned int)cnt);
                for (int d = 0; d < cnt; d++) sdsfree(items[i + d].key);
                memmove(items + i, items + i + cnt, sizeof(*items) * (n - i - cnt));
                n -= cnt;
            }
        } else {
            /* Insert or update. */
            unsigned char tag;
            size_t off = 0;
            long i = hashpackFindForInsert(k, pk, (unsigned char *)key, sdslen(key), &off, &tag);
            if ((i >= 0) != (j < n) || (i >= 0 && i != j)) { ok = 0; break; }
            if (k == HASHPACK_HASH) {
                sds val = rand() % 2 ? sdsfromlonglong(rand() % 100000 - 50000)
                                     : sdscatprintf(sdsempty(), "value-%d", rand());
                if (i >= 0) {
                    pk = hashpackReplaceValue(pk, (unsigned int)i, off, (unsigned char *)val, sdslen(val));
                    sdsfree(items[i].val);
                    items[i].val = val;
                } else if (n < maxitems) {
                    pk = hashpackAppend(pk, (unsigned char *)key, sdslen(key), (unsigned char *)val, sdslen(val), tag);
                    items[n].key = sdsdup(key);
                    items[n].val = val;
                    items[n].score = 0;
                    n++;
                } else {
                    sdsfree(val);
                }
            } else {
                double s = testScore();
                if (s == 0) s = 0;
                if (i >= 0) {
                    unsigned int newidx;
                    pk = hashpackUpdateScore(pk, (unsigned int)i, s, &newidx);
                    items[i].score = s;
                } else if (n < maxitems) {
                    pk = hashpackInsertSorted(pk, s, (unsigned char *)key, sdslen(key), tag);
                    items[n].key = sdsdup(key);
                    items[n].val = NULL;
                    items[n].score = s;
                    n++;
                }
                qsort(items, n, sizeof(*items), testItemCmp);
            }
        }
        const char *err = NULL;
        if (!hashpackValidate(k, pk, &err) || !testMatches(k, pk, items, n)) ok = 0;
        if (ok && op % 97 == 0 && !testRoundTrip(k, pk)) ok = 0;
    }
    hashpackFree(pk);
    for (int i = 0; i < n; i++) {
        sdsfree(items[i].key);
        sdsfree(items[i].val);
    }
    zfree(items);
    testFreeKeys(keys, nkeys);
    return ok;
}

int hashpackTest(int argc, char *argv[], int flags) {
    UNUSED(argc);
    UNUSED(argv);
    const int accurate = flags & REDIS_TEST_ACCURATE;
    srand(1234);

    printf("Testing the hash kind\n");
    {
        /* The 48-byte example of the HASHES notes. */
        const char *pairs[] = {"name", "alice", "age", "30", "city", "paris", "zip", "75001"};
        static const unsigned char want[48] = {
            0x30, 0, 0, 0, 4, 0, 0, 0, 0x5c, 0x3e, 0x8c, 0x19, 4, 5, 3, 0x81, 4, 5, 3, 0x83,
            'n', 'a', 'm', 'e', 'a', 'l', 'i', 'c', 'e', 'a', 'g', 'e', 0x1e,
            'c', 'i', 't', 'y', 'p', 'a', 'r', 'i', 's', 'z', 'i', 'p', 0xf9, 0x24, 0x01};
        unsigned char *pk = hashpackNew(HASHPACK_HASH);
        for (int i = 0; i < 8; i += 2) {
            unsigned char tag;
            size_t off;
            const unsigned char *f = (const unsigned char *)pairs[i], *v = (const unsigned char *)pairs[i + 1];
            long j = hashpackFindForInsert(HASHPACK_HASH, pk, f, strlen(pairs[i]), &off, &tag);
            assert(j < 0);
            pk = hashpackAppend(pk, f, strlen(pairs[i]), v, strlen(pairs[i + 1]), tag);
        }
        test_cond("The notes' example has its bytes",
                  hashpackBytes(pk) == sizeof(want) && memcmp(pk, want, sizeof(want)) == 0);
        size_t off = 0;
        test_cond("A lookup finds a field and its offset",
                  hashpackFind(HASHPACK_HASH, pk, (const unsigned char *)"city", 4, &off) == 2 && off == 13);
        test_cond("A lookup of a missing field fails",
                  hashpackFind(HASHPACK_HASH, pk, (const unsigned char *)"town", 4, NULL) == -1);
        test_cond("A canonical integer is found by its string",
                  hashpackFind(HASHPACK_HASH, pk, (const unsigned char *)"age", 3, &off) == 1);
        unsigned char *copy = hashpackDup(pk);
        test_cond("Its deep and shallow checks pass",
                  hashpackValidateIntegrity(HASHPACK_HASH, copy, hashpackBytes(copy), 1) &&
                  hashpackValidateIntegrity(HASHPACK_HASH, copy, hashpackBytes(copy), 0));
        hashpackTags(HASHPACK_HASH, copy)[2] ^= 1;
        test_cond("A deep check catches a wrong tag, which a shallow one leaves to hashpackComputeTags()",
                  !hashpackValidateIntegrity(HASHPACK_HASH, copy, hashpackBytes(copy), 1) &&
                  hashpackValidateIntegrity(HASHPACK_HASH, copy, hashpackBytes(copy), 0));
        hashpackComputeTags(HASHPACK_HASH, copy);
        test_cond("And computing the tags puts it right", memcmp(copy, pk, hashpackBytes(pk)) == 0);
        hashpackLens(HASHPACK_HASH, copy)[0] ^= 1;
        test_cond("A layout check catches sizes that don't add up",
                  !hashpackValidateIntegrity(HASHPACK_HASH, copy, hashpackBytes(copy), 0));
        memcpy(copy, pk, hashpackBytes(pk));
        memcpy(hashpackData(HASHPACK_HASH, copy) + 13, "name", 4); /* "city" becomes a second "name". */
        hashpackComputeTags(HASHPACK_HASH, copy);
        test_cond("A deep check catches a repeated field",
                  !hashpackValidateIntegrity(HASHPACK_HASH, copy, hashpackBytes(copy), 1));
        hashpackFree(copy);
        test_cond("The listpack round trip keeps the bytes", testRoundTrip(HASHPACK_HASH, pk));
        hashpackFree(pk);
    }
    {
        /* Canonical integers are stored as integers, anything else as a
         * string, and both read back as the same string. */
        const char *keys[] = {"007", "-0", "1.5", "9223372036854775807", "-9223372036854775808",
                              "9223372036854775808", "0", "-1", ""};
        const int isint[] = {0, 0, 0, 1, 1, 0, 1, 1, 0};
        unsigned char *pk = hashpackNew(HASHPACK_HASH);
        int ok = 1;
        for (int i = 0; i < 9; i++) {
            unsigned char tag;
            size_t off;
            hashpackFindForInsert(HASHPACK_HASH, pk, (const unsigned char *)keys[i], strlen(keys[i]), &off, &tag);
            pk = hashpackAppend(pk, (const unsigned char *)keys[i], strlen(keys[i]), (const unsigned char *)"v", 1, tag);
        }
        hashpackPos pos = {0, 0};
        for (int i = 0; i < 9; i++) {
            unsigned char buf[HASHPACK_ENTRY_BUF];
            size_t len;
            const unsigned char *s = hashpackKeyString(HASHPACK_HASH, pk, (unsigned int)i, pos.off, buf, &len);
            if (len != strlen(keys[i]) || memcmp(s, keys[i], len) != 0) ok = 0;
            if (!!(hashpackLens(HASHPACK_HASH, pk)[2 * i] & HASHPACK_LEN_INT) != isint[i]) ok = 0;
            if (hashpackFind(HASHPACK_HASH, pk, (const unsigned char *)keys[i], strlen(keys[i]), NULL) != i) ok = 0;
            hashpackPosNext(HASHPACK_HASH, pk, &pos);
        }
        test_cond("Integers are stored canonically and read back as written", ok);
        hashpackFree(pk);
    }
    {
        hashpackBuilder *b = hashpackBuildStart(HASHPACK_HASH, 3);
        hashpackBuildAdd(b, (const unsigned char *)"f1", 2, (const unsigned char *)"v1", 2);
        hashpackBuildAdd(b, (const unsigned char *)"f2", 2, (const unsigned char *)"v2", 2);
        hashpackBuildAdd(b, (const unsigned char *)"f1", 2, (const unsigned char *)"v3", 2);
        test_cond("The builder counts a repeated field once", hashpackBuildCount(b) == 2);
        unsigned char *pk = hashpackBuildFinish(b);
        unsigned char buf[HASHPACK_ENTRY_BUF];
        size_t len;
        const unsigned char *v = hashpackValueString(pk, 0, 0, buf, &len);
        test_cond("A repeated field keeps its place and takes the last value",
                  hashpackCount(pk) == 2 && len == 2 && memcmp(v, "v3", 2) == 0);
        hashpackVerify(HASHPACK_HASH, pk);
        hashpackFree(pk);
    }
    {
        /* A listpack holding an entry too long for a hashpack stays one. */
        char longval[HASHPACK_MAX_LEN + 1];
        memset(longval, 'x', sizeof(longval));
        unsigned char *lp = lpNew(0);
        lp = lpAppend(lp, (unsigned char *)"f", 1);
        lp = lpAppend(lp, (unsigned char *)longval, HASHPACK_MAX_LEN);
        unsigned char *pk = hashpackFromListpack(HASHPACK_HASH, lpDup(lp));
        test_cond("An entry of HASHPACK_MAX_LEN bytes converts", pk != NULL);
        hashpackFree(pk);
        lp = lpAppend(lp, (unsigned char *)"g", 1);
        lp = lpAppend(lp, (unsigned char *)longval, sizeof(longval));
        test_cond("A longer one stays a listpack", hashpackFromListpack(HASHPACK_HASH, lp) == NULL);
        lpFree(lp);
    }
    test_cond("Random hash operations match a model",
              testRandomOps(HASHPACK_HASH, accurate ? 200000 : 20000, 300));

    printf("Testing the sorted set kind\n");
    {
        /* The example of the SORTED SETS notes, tags aside. */
        const char *members[] = {"a", "bb", "42"};
        const double scores[] = {1, 2, 300};
        unsigned char *pk = hashpackNew(HASHPACK_ZSET);
        for (int i = 0; i < 3; i++) {
            unsigned char tag;
            assert(hashpackFindForInsert(HASHPACK_ZSET, pk, (const unsigned char *)members[i],
                                         strlen(members[i]), NULL, &tag) < 0);
            pk = hashpackInsertSorted(pk, scores[i], (const unsigned char *)members[i], strlen(members[i]), tag);
        }
        static const unsigned char head[] = {0x18, 0, 0, 0, 3, 0, 2, 0, 1, 0, 2, 0, 0x2c, 1};
        static const unsigned char tail[] = {1, 2, 0x81, 'a', 'b', 'b', 0x2a};
        test_cond("The notes' example has its bytes",
                  hashpackBytes(pk) == 24 && memcmp(pk, head, sizeof(head)) == 0 &&
                  memcmp(pk + 17, tail, sizeof(tail)) == 0);
        hashpackVerify(HASHPACK_ZSET, pk);
        unsigned char tag;
        hashpackFindForInsert(HASHPACK_ZSET, pk, (const unsigned char *)"c", 1, NULL, &tag);
        pk = hashpackInsertSorted(pk, 1.5, (const unsigned char *)"c", 1, tag);
        static const unsigned char text[] = {1, '1', 0, 0, 3, '1', '.', '5', 1, '2', 0, 0, 3, '3', '0', '0'};
        test_cond("A score no integer tier holds makes every score text",
                  hashpackScoreTier(pk) == (HASHPACK_TIER_TEXT | 4) && memcmp(pk + 8, text, sizeof(text)) == 0);
        long i = hashpackFind(HASHPACK_ZSET, pk, (const unsigned char *)"c", 1, NULL);
        pk = hashpackDeleteRange(HASHPACK_ZSET, pk, (unsigned int)i, 1);
        test_cond("Deleting it narrows the set back to tier 2",
                  hashpackScoreTier(pk) == 2 && hashpackBytes(pk) == 24 && memcmp(pk, head, sizeof(head)) == 0);
        test_cond("A score range binary-searches the scores",
                  hashpackFirstInRange(pk, 1.5, 0, 1000, 0) == 1 && hashpackLastInRange(pk, 0, 0, 299, 0) == 1 &&
                  hashpackScoreLowerBound(pk, 2, 1) == 2 && hashpackScoreUpperBound(pk, 300, 0) == 3);
        unsigned int newidx;
        pk = hashpackUpdateScore(pk, 0, 1000, &newidx);
        test_cond("A score update moves the member", newidx == 2 && hashpackScoreAt(pk, 2) == 1000);
        hashpackVerify(HASHPACK_ZSET, pk);
        unsigned char *copy = hashpackDup(pk);
        test_cond("Its deep and shallow checks pass",
                  hashpackValidateIntegrity(HASHPACK_ZSET, copy, hashpackBytes(copy), 1) &&
                  hashpackValidateIntegrity(HASHPACK_ZSET, copy, hashpackBytes(copy), 0));
        unsigned char s0[2];
        memcpy(s0, copy + 8, 2);
        memcpy(copy + 8, copy + 10, 2);
        memcpy(copy + 10, s0, 2);
        test_cond("A check catches members out of order",
                  !hashpackValidateIntegrity(HASHPACK_ZSET, copy, hashpackBytes(copy), 0));
        hashpackFree(copy);
        copy = hashpackWiden(hashpackDup(pk), HASHPACK_TIER_TEXT | (HASHPACK_TEXT_MAX + 1));
        const char *err = NULL;
        test_cond("The self-check catches a tier wider than the scores need",
                  !hashpackValidate(HASHPACK_ZSET, copy, &err) && !strcmp(err, "tier wider than the scores need"));
        copy = hashpackNarrow(copy);
        test_cond("And narrowing puts it right", hashpackBytes(copy) == hashpackBytes(pk) &&
                                                     memcmp(copy, pk, hashpackBytes(pk)) == 0);
        hashpackFree(copy);
        test_cond("The listpack round trip keeps the bytes", testRoundTrip(HASHPACK_ZSET, pk));
        hashpackFree(pk);
    }
    {
        hashpackBuilder *b = hashpackBuildStart(HASHPACK_ZSET, 3);
        hashpackBuildAddScore(b, -0.0, (const unsigned char *)"x", 1);
        hashpackBuildAddScore(b, 0.5, (const unsigned char *)"y", 1);
        hashpackBuildAddScore(b, 7, (const unsigned char *)"12", 2);
        unsigned char *pk = hashpackBuildFinish(b);
        size_t len;
        const unsigned char *t = hashpackScoreText(pk, 0, &len);
        test_cond("The builder stores -0.0 as 0 and picks the tier",
                  hashpackCount(pk) == 3 && t && len == 1 && t[0] == '0');
        hashpackVerify(HASHPACK_ZSET, pk);
        hashpackFree(pk);
    }
    {
        /* Listpacks a sorted set can't be stay listpacks. */
        unsigned char *lp = lpNew(0);
        lp = lpAppend(lp, (unsigned char *)"b", 1);
        lp = lpAppendInteger(lp, 1);
        lp = lpAppend(lp, (unsigned char *)"a", 1);
        lp = lpAppendInteger(lp, 1);
        test_cond("A listpack out of order stays a listpack", hashpackFromListpack(HASHPACK_ZSET, lp) == NULL);
        lpFree(lp);
        lp = lpNew(0);
        lp = lpAppend(lp, (unsigned char *)"a", 1);
        lp = lpAppendInteger(lp, 1);
        lp = lpAppend(lp, (unsigned char *)"a", 1);
        lp = lpAppendInteger(lp, 2);
        test_cond("A listpack repeating a member stays a listpack", hashpackFromListpack(HASHPACK_ZSET, lp) == NULL);
        lpFree(lp);
    }
    test_cond("Random sorted set operations match a model",
              testRandomOps(HASHPACK_ZSET, accurate ? 200000 : 20000, 150));

    test_report();
    return 0;
}
#endif
