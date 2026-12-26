/* hashpack.h -- a compact encoding for small hashes and small sorted sets.
 *
 * One layout for both types, the way a listpack serves both: a hash is a
 * hashpack of field/value pairs in insertion order, a sorted set a hashpack
 * of members with their scores in a fixed-width column, ordered by (score,
 * member). Every function takes the kind (HASHPACK_HASH, HASHPACK_ZSET) as
 * its first argument, as a constant: each kind gets code made for it, as if
 * it had a file of its own. The few that only one kind has are named for
 * what they do (hashpackAppend(), hashpackInsertSorted(), ...).
 *
 * Copyright (c) 2026-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#ifndef __HASHPACK_H
#define __HASHPACK_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "endianconv.h"
#include "fast_float_strtod.h"

/* LAYOUT
 * ------
 * A hashpack is one allocation: an 8-byte header, then a column of
 * fixed-width slots, one tag byte per item, one length byte per entry, and
 * the entries back to back. An item is a key entry and the kind's value
 * entries, plus its slot:
 *
 *   0       4       6     7     8
 *   +-------+-------+-----+-----+-----------+--------+-------------+---------+
 *   | bytes | count | b6  | b7  | slots     | tags   | lens        | entries |
 *   +-------+-------+-----+-----+-----------+--------+-------------+---------+
 *     u32     u16                 count * W   count    count * S     the rest
 *
 *   kind            item                  W (slot width)    S (entries)   order
 *   HASHPACK_HASH   field, value          0                 2             insertion
 *   HASHPACK_ZSET   member, score slot    the score tier's  1             (score, member)
 *
 * bytes is the total including the header, count the number of items, both
 * little-endian. b6 is a sorted set's score tier (see SCORES) and 0 in a
 * hash, b7 is 0.
 *
 * ENTRIES
 * -------
 * A lens byte with bit 7 clear is a string of that many bytes (0 to 127).
 * HASHPACK_LEN_INT | w is a w-byte signed little-endian integer (w = 1 to
 * 8), used only for the canonical decimal form of an int64 (the string2ll()
 * rule, which is also the listpack's), in its fewest bytes. So every entry
 * has one stored form, and two entries are equal exactly when their lens
 * bytes and bytes are. Either way an entry takes lens & HASHPACK_LEN_MASK
 * bytes, and the offset of entry k is the sum of the sizes in lens[0..k):
 *
 *    bit 7  bits 6..0
 *   +-----+-----------+
 *   |  0  |  length   |  a string of that many bytes, 0 to 127
 *   +-----+-----------+
 *   |  1  |  width w  |  an integer of w = 1..8 bytes, signed, little-endian
 *   +-----+-----------+
 *
 * An item's data offset is the sum of the sizes of the items before it
 * (hashpackItemOffset(), 16 lens per SSE2 step); a walk keeps it as it goes
 * (hashpackPos).
 *
 * TAGS
 * ----
 * A tag is the top byte of the XXH3 hash of the item's key (the field or the
 * member) in string form. A lookup compares 16 tags at a time and reads only
 * the keys whose tag matches. A hash uses a fixed seed and saves its tags in
 * the RDB file; a sorted set uses the random seed of the dict hash, so its
 * tags are computed again on load.
 *
 * The rest of the layout of each kind, and the notes on how it is written,
 * are in hashpack.c. The scores of a sorted set are under SCORES below. */

#define HASHPACK_HDR_SIZE 8
#define HASHPACK_MAX_LEN 127     /* Longest string entry. */
#define HASHPACK_MAX_COUNT 65535 /* Most items: count is a u16. */
#define HASHPACK_LEN_INT 0x80    /* lens flag: integer entry. */
#define HASHPACK_LEN_MASK 0x7f   /* lens bits: entry size in the data area. */
#define HASHPACK_ENTRY_BUF 128   /* Holds the string form of any entry. */

/* The helpers below are always inlined, so the kind they are given folds
 * away in the caller. */
#define HASHPACK_INLINE static inline __attribute__((always_inline))

typedef enum {
    HASHPACK_HASH, /* Field/value pairs in insertion order. */
    HASHPACK_ZSET, /* Members ordered by (score, member), scores in slots. */
} hashpackKind;

/* Where the kind must be a constant, so that no code does the work of both
 * kinds. Optimizing GCC builds fail to link the call if it isn't. */
#if defined(__GNUC__) && !defined(__clang__) && defined(__OPTIMIZE__)
void hashpackKindNotConstant(void) __attribute__((error("the hashpack kind must be a constant")));
#define HASHPACK_CONST_KIND(k) do { if (!__builtin_constant_p(k)) hashpackKindNotConstant(); } while (0)
#else
#define HASHPACK_CONST_KIND(k) ((void)0)
#endif

/* -------------------------------------------------------------------------
 * Header and sections
 * ---------------------------------------------------------------------- */

static inline uint32_t hashpackBytes(const unsigned char *pk) {
    uint32_t v;
    memcpy(&v, pk, 4);
    return intrev32ifbe(v);
}

static inline unsigned int hashpackCount(const unsigned char *pk) {
    uint16_t v;
    memcpy(&v, pk + 4, 2);
    return intrev16ifbe(v);
}

/* Entries per item: the key, and a hash's value. */
HASHPACK_INLINE unsigned int hashpackStride(hashpackKind k) {
    return k == HASHPACK_HASH ? 2 : 1;
}

/* A sorted set's score tier (see SCORES). Integer tiers are their width
 * (1..8) and a text tier is HASHPACK_TIER_TEXT | W with W < 64, so one mask
 * gives both widths without a branch in every section access (worth 1-3% on
 * SORT and ZRANK). */
HASHPACK_INLINE unsigned int hashpackScoreTier(const unsigned char *pk) { return pk[6]; }
HASHPACK_INLINE unsigned int hashpackTierWidth(unsigned int tier) { return tier & 0x3f; }

/* Bytes of each slot: a sorted set's score width, none in a hash. */
HASHPACK_INLINE unsigned int hashpackSlotWidth(hashpackKind k, const unsigned char *pk) {
    return k == HASHPACK_ZSET ? hashpackTierWidth(hashpackScoreTier(pk)) : 0;
}

HASHPACK_INLINE unsigned char *hashpackSlots(const unsigned char *pk) {
    return (unsigned char *)pk + HASHPACK_HDR_SIZE;
}
HASHPACK_INLINE unsigned char *hashpackTags(hashpackKind k, const unsigned char *pk) {
    return hashpackSlots(pk) + (size_t)hashpackCount(pk) * hashpackSlotWidth(k, pk);
}
HASHPACK_INLINE unsigned char *hashpackLens(hashpackKind k, const unsigned char *pk) {
    return hashpackTags(k, pk) + hashpackCount(pk);
}
HASHPACK_INLINE unsigned char *hashpackData(hashpackKind k, const unsigned char *pk) {
    return hashpackLens(k, pk) + (size_t)hashpackCount(pk) * hashpackStride(k);
}

/* -------------------------------------------------------------------------
 * Entries
 * ---------------------------------------------------------------------- */

/* The w-byte signed little-endian integer at 'p'. */
static inline int64_t hashpackLoadInt(const unsigned char *p, unsigned int w) {
    uint64_t v = 0;
    for (unsigned int k = 0; k < w; k++) v |= (uint64_t)p[k] << (8 * k);
    unsigned int sh = 64 - 8 * w;
    return (int64_t)(v << sh) >> sh;
}

/* The entry with lens byte 'l' at 'p', the way lpGetValue() returns it: a
 * string sets 'sval' and 'slen', an integer sets 'sval' to NULL and 'lval'. */
static inline void hashpackDecodeEntry(unsigned char l, unsigned char *p,
                                       unsigned char **sval, unsigned int *slen, long long *lval)
{
    if (l & HASHPACK_LEN_INT) {
        *sval = NULL;
        *lval = hashpackLoadInt(p, l & HASHPACK_LEN_MASK);
    } else {
        *sval = p;
        *slen = l;
    }
}

/* Bytes the key of item i takes in the data area, and the whole item. */
HASHPACK_INLINE unsigned int hashpackKeySize(hashpackKind k, const unsigned char *pk, unsigned int i) {
    return hashpackLens(k, pk)[hashpackStride(k) * (size_t)i] & HASHPACK_LEN_MASK;
}
HASHPACK_INLINE unsigned int hashpackItemSize(hashpackKind k, const unsigned char *pk, unsigned int i) {
    const unsigned char *lens = hashpackLens(k, pk) + hashpackStride(k) * (size_t)i;
    unsigned int size = lens[0] & HASHPACK_LEN_MASK;
    if (hashpackStride(k) == 2) size += lens[1] & HASHPACK_LEN_MASK;
    return size;
}

/* The key of item i, whose data offset is 'off', the way lpGetValue()
 * returns it. */
HASHPACK_INLINE void hashpackGetKey(hashpackKind k, const unsigned char *pk, unsigned int i,
                                    size_t off, unsigned char **sval, unsigned int *slen,
                                    long long *lval)
{
    hashpackDecodeEntry(hashpackLens(k, pk)[hashpackStride(k) * (size_t)i],
                        hashpackData(k, pk) + off, sval, slen, lval);
}

/* The value of hash pair i, whose data offset is 'off'. */
HASHPACK_INLINE void hashpackGetValue(const unsigned char *pk, unsigned int i, size_t off,
                                      unsigned char **sval, unsigned int *slen, long long *lval)
{
    hashpackDecodeEntry(hashpackLens(HASHPACK_HASH, pk)[2 * (size_t)i + 1],
                        hashpackData(HASHPACK_HASH, pk) + off + hashpackKeySize(HASHPACK_HASH, pk, i),
                        sval, slen, lval);
}

/* Data offset of item i: the sum of the earlier sizes. */
size_t hashpackItemOffset_hash(const unsigned char *pk, unsigned int i);
size_t hashpackItemOffset_zset(const unsigned char *pk, unsigned int i);
HASHPACK_INLINE size_t hashpackItemOffset(hashpackKind k, const unsigned char *pk, unsigned int i) {
    HASHPACK_CONST_KIND(k);
    return k == HASHPACK_HASH ? hashpackItemOffset_hash(pk, i) : hashpackItemOffset_zset(pk, i);
}

/* String form of the key of item i, at data offset 'off'. Integers are
 * formatted into 'buf', which must hold HASHPACK_ENTRY_BUF bytes. Strings
 * point into the hashpack. */
const unsigned char *hashpackKeyString_hash(const unsigned char *pk, unsigned int i, size_t off,
                                            unsigned char *buf, size_t *len);
const unsigned char *hashpackKeyString_zset(const unsigned char *pk, unsigned int i, size_t off,
                                            unsigned char *buf, size_t *len);
HASHPACK_INLINE const unsigned char *hashpackKeyString(hashpackKind k, const unsigned char *pk,
                                                       unsigned int i, size_t off,
                                                       unsigned char *buf, size_t *len)
{
    HASHPACK_CONST_KIND(k);
    return k == HASHPACK_HASH ? hashpackKeyString_hash(pk, i, off, buf, len)
                              : hashpackKeyString_zset(pk, i, off, buf, len);
}

/* String form of the value of hash pair i, at data offset 'off'. */
const unsigned char *hashpackValueString(const unsigned char *pk, unsigned int i, size_t off,
                                         unsigned char *buf, size_t *len);

/* An item while walking the hashpack in either direction. 'off' is the data
 * offset of item 'idx'. */
typedef struct {
    unsigned int idx;
    size_t off;
} hashpackPos;

HASHPACK_INLINE void hashpackPosSeek(hashpackKind k, const unsigned char *pk, unsigned int i,
                                     hashpackPos *pos)
{
    pos->idx = i;
    pos->off = hashpackItemOffset(k, pk, i);
}
HASHPACK_INLINE void hashpackPosNext(hashpackKind k, const unsigned char *pk, hashpackPos *pos) {
    pos->off += hashpackItemSize(k, pk, pos->idx);
    pos->idx++;
}
/* Must not be called at index 0. */
HASHPACK_INLINE void hashpackPosPrev(hashpackKind k, const unsigned char *pk, hashpackPos *pos) {
    pos->idx--;
    pos->off -= hashpackItemSize(k, pk, pos->idx);
}

/* =========================================================================
 * SCORES
 *
 * A sorted set has one tier for all its scores, always the narrowest one
 * that holds every score:
 *
 *   tier 1, 2, 3, 4, 6, 8      integral scores from -2^62 to 2^62, as signed
 *                              little-endian integers of that many bytes
 *   HASHPACK_TIER_TEXT | W     any other score, and then every score of the
 *                              set, as d2string() text in a W-byte slot
 *
 *   integer slot, W = 2         text slot, W = 4
 *   +----+----+                 +----+----+----+----+
 *   | 2c | 01 |  300            | 03 | 31 | 2e | 35 |  "1.5"
 *   +----+----+                 +----+----+----+----+
 *                                len  text, then zero padding
 *
 * The integer tiers hold the scores d2string() prints as integers (see
 * double2ll()), the ones a listpack stores as integer entries. A text slot
 * is one byte longer than the longest text in the set, so at most
 * HASHPACK_TEXT_MAX + 1 bytes. Reading a text score parses it with
 * fast_float_strtod(), writing one formats it with d2string(), and a reply
 * copies the text, which sends the same bytes as addReplyDouble(). A -0.0
 * score is stored as 0, like the listpack does. A score that doesn't fit
 * the tier widens the whole set (hashpackWiden()), and the set narrows again
 * once the scores that needed the tier are gone (hashpackNarrow()).
 * ========================================================================= */

#define HASHPACK_TIER_TEXT 0x40 /* Text tier flag; the low 6 bits are the slot width. */
#define HASHPACK_TEXT_MAX 25    /* Longest d2string() text: fpconv_dtoa() prints up to 25
                                 * characters (-100000000000000030000000), not 24. */
#define HASHPACK_SCORE_BUF 32   /* Holds hashpackScoreString() of any score. */

static inline double hashpackDecodeScore(const unsigned char *p, unsigned int tier) {
    if (tier & HASHPACK_TIER_TEXT) return fast_float_strtod((const char *)p + 1, p[0], NULL);
    switch (tier) {
    case 1: return (int8_t)p[0];
    case 2: {
        uint16_t v;
        memcpy(&v, p, 2);
        return (int16_t)intrev16ifbe(v);
    }
    case 3: {
        uint32_t v = (uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16);
        return (int32_t)(v << 8) >> 8;
    }
    case 4: {
        uint32_t v;
        memcpy(&v, p, 4);
        return (int32_t)intrev32ifbe(v);
    }
    case 6: {
        uint64_t v = (uint64_t)p[0] | ((uint64_t)p[1] << 8) | ((uint64_t)p[2] << 16) |
                     ((uint64_t)p[3] << 24) | ((uint64_t)p[4] << 32) | ((uint64_t)p[5] << 40);
        return (double)((int64_t)(v << 16) >> 16);
    }
    case 8: {
        uint64_t v;
        memcpy(&v, p, 8);
        return (double)(int64_t)intrev64ifbe(v);
    }
    default:
        return 0; /* No other tier: hashpackValidateIntegrity() rejects it. */
    }
}

/* Score i of a sorted set. */
static inline double hashpackScoreAt(const unsigned char *pk, unsigned int i) {
    unsigned int tier = hashpackScoreTier(pk);
    return hashpackDecodeScore(hashpackSlots(pk) + (size_t)i * hashpackTierWidth(tier), tier);
}

/* The stored text of score i (what d2string() prints), or NULL when the set
 * keeps integer scores. */
static inline const unsigned char *hashpackScoreText(const unsigned char *pk, unsigned int i,
                                                     size_t *len)
{
    unsigned int tier = hashpackScoreTier(pk);
    if (!(tier & HASHPACK_TIER_TEXT)) return NULL;
    const unsigned char *p = hashpackSlots(pk) + (size_t)i * hashpackTierWidth(tier);
    *len = p[0];
    return p + 1;
}

/* Score i as the text d2string() prints for it: the stored text in a text
 * tier, else the integer formatted into 'buf' (HASHPACK_SCORE_BUF bytes). */
const char *hashpackScoreString(const unsigned char *pk, unsigned int i, char *buf, size_t *len);

/* =========================================================================
 * API
 * ========================================================================= */

/* An empty hashpack of kind 'k'. */
unsigned char *hashpackNew(hashpackKind k);
void hashpackFree(unsigned char *pk);
unsigned char *hashpackDup(const unsigned char *pk);

/* Lookup
 * ------
 * hashpackFind() returns the index of the item whose key is (s, len), or -1,
 * and sets *off, if not NULL, to its data offset. In a sorted set the index
 * is the member's rank. hashpackFindForInsert() is the lookup of a caller
 * that inserts the key when it is missing: it also sets *tag, which the
 * insert takes, so the key is hashed once for both. */
long hashpackFind_hash(const unsigned char *pk, const unsigned char *s, size_t len, size_t *off);
long hashpackFind_zset(const unsigned char *pk, const unsigned char *s, size_t len, size_t *off);
HASHPACK_INLINE long hashpackFind(hashpackKind k, const unsigned char *pk, const unsigned char *s,
                                  size_t len, size_t *off)
{
    HASHPACK_CONST_KIND(k);
    return k == HASHPACK_HASH ? hashpackFind_hash(pk, s, len, off)
                              : hashpackFind_zset(pk, s, len, off);
}

long hashpackFindForInsert_hash(const unsigned char *pk, const unsigned char *s, size_t len,
                                size_t *off, unsigned char *tag);
long hashpackFindForInsert_zset(const unsigned char *pk, const unsigned char *s, size_t len,
                                size_t *off, unsigned char *tag);
HASHPACK_INLINE long hashpackFindForInsert(hashpackKind k, const unsigned char *pk,
                                           const unsigned char *s, size_t len, size_t *off,
                                           unsigned char *tag)
{
    HASHPACK_CONST_KIND(k);
    return k == HASHPACK_HASH ? hashpackFindForInsert_hash(pk, s, len, off, tag)
                              : hashpackFindForInsert_zset(pk, s, len, off, tag);
}

/* The tag hashpackFindForInsert() sets, on its own. */
unsigned char hashpackKeyTag_hash(const unsigned char *s, size_t len);
unsigned char hashpackKeyTag_zset(const unsigned char *s, size_t len);
HASHPACK_INLINE unsigned char hashpackKeyTag(hashpackKind k, const unsigned char *s, size_t len) {
    HASHPACK_CONST_KIND(k);
    return k == HASHPACK_HASH ? hashpackKeyTag_hash(s, len) : hashpackKeyTag_zset(s, len);
}

/* Hashes
 * ------
 * hashpackAppend() appends the pair (f, v) for a field that is not in the
 * hash. Both must be at most HASHPACK_MAX_LEN bytes, and there must be fewer
 * than HASHPACK_MAX_COUNT pairs. 'tag' is the one hashpackFindForInsert()
 * set for f. Neither may point into the hashpack.
 *
 * hashpackReplaceValue() replaces value i (the pair at offset 'off') with
 * 'v', or with integer 'lv': in place when the new value takes the same
 * bytes. 'v' must not point into the hashpack. */
unsigned char *hashpackAppend(unsigned char *pk, const unsigned char *f, size_t flen,
                              const unsigned char *v, size_t vlen, unsigned char tag);
unsigned char *hashpackReplaceValue(unsigned char *pk, unsigned int i, size_t off,
                                    const unsigned char *v, size_t vlen);
unsigned char *hashpackReplaceValueInt(unsigned char *pk, unsigned int i, size_t off,
                                       long long lv);

/* Sorted sets
 * -----------
 * hashpackFindScore() is hashpackFind() that also sets *score, if not NULL,
 * to the score of the member found. hashpackFindScoreTag() is that with the
 * member's tag from hashpackKeyTag(), for a caller that looks a member up
 * and then inserts it, so the member is hashed once.
 *
 * hashpackInsertSorted() inserts a member that is not in the set, at its
 * place, with the tag hashpackFindForInsert() or hashpackKeyTag() gave.
 * hashpackUpdateScore() changes the score of member i, moving it to keep the
 * order; when 'newidx' is not NULL it receives the member's new index. */
long hashpackFindScore(const unsigned char *pk, const unsigned char *s, size_t len, double *score);
long hashpackFindScoreTag(const unsigned char *pk, const unsigned char *s, size_t len,
                          unsigned char tag, double *score);
unsigned char *hashpackInsertSorted(unsigned char *pk, double score, const unsigned char *ele,
                                    size_t len, unsigned char tag);
unsigned char *hashpackUpdateScore(unsigned char *pk, unsigned int i, double score,
                                   unsigned int *newidx);

/* First index with a score in the range, or -1. Last index likewise. */
long hashpackFirstInRange(const unsigned char *pk, double min, int minex, double max, int maxex);
long hashpackLastInRange(const unsigned char *pk, double min, int minex, double max, int maxex);

/* Number of members with a score below 'min' (or at most 'min' if
 * exclusive): the index of the first member at or above the bound. */
unsigned int hashpackScoreLowerBound(const unsigned char *pk, double min, int minex);
/* Index after the last member with a score at most 'max' (below if exclusive). */
unsigned int hashpackScoreUpperBound(const unsigned char *pk, double max, int maxex);

/* Lexicographic ranges work on zlexrangespec bounds, so they live in
 * t_zset.c: zzpFirstInLexRange() and zzpLastInLexRange(). */

/* Rewrite the scores in a wider tier. */
unsigned char *hashpackWiden(unsigned char *pk, unsigned int tier);

/* Rewrite the scores in the narrowest tier that holds them, if that is
 * narrower than the current one. Deletes and score updates narrow by
 * themselves; this is for a sorted set loaded from elsewhere. */
unsigned char *hashpackNarrow(unsigned char *pk);

/* Delete
 * ------
 * hashpackDeleteAt() deletes item i, whose data offset is 'off', and
 * hashpackDeleteRange() the 'n' items from index 'first'. A sorted set's
 * tier narrows when the scores that needed it go. */
unsigned char *hashpackDeleteAt_hash(unsigned char *pk, unsigned int i, size_t off);
unsigned char *hashpackDeleteAt_zset(unsigned char *pk, unsigned int i, size_t off);
HASHPACK_INLINE unsigned char *hashpackDeleteAt(hashpackKind k, unsigned char *pk, unsigned int i,
                                                size_t off)
{
    HASHPACK_CONST_KIND(k);
    return k == HASHPACK_HASH ? hashpackDeleteAt_hash(pk, i, off) : hashpackDeleteAt_zset(pk, i, off);
}

unsigned char *hashpackDeleteRange_hash(unsigned char *pk, unsigned int first, unsigned int n);
unsigned char *hashpackDeleteRange_zset(unsigned char *pk, unsigned int first, unsigned int n);
HASHPACK_INLINE unsigned char *hashpackDeleteRange(hashpackKind k, unsigned char *pk,
                                                   unsigned int first, unsigned int n)
{
    HASHPACK_CONST_KIND(k);
    return k == HASHPACK_HASH ? hashpackDeleteRange_hash(pk, first, n)
                              : hashpackDeleteRange_zset(pk, first, n);
}

/* Builder
 * -------
 * Builds a hashpack in one pass from up to 'n' items, allocated once at its
 * final size. A hash adds pairs with hashpackBuildAdd(): a field given again
 * keeps its first position and takes the last value, as HSET does. A sorted
 * set adds members with hashpackBuildAddScore(), in (score, member) order and
 * without repeats, the way a skiplist or a B+ tree iterates them. The bytes
 * passed must stay valid until hashpackBuildFinish(), which frees the
 * builder and returns the hashpack. */
typedef struct hashpackBuilder hashpackBuilder;
hashpackBuilder *hashpackBuildStart(hashpackKind k, unsigned int n);
void hashpackBuildAdd(hashpackBuilder *b, const unsigned char *f, size_t flen,
                      const unsigned char *v, size_t vlen);
void hashpackBuildAddScore(hashpackBuilder *b, double score, const unsigned char *ele, size_t len);
unsigned int hashpackBuildCount(const hashpackBuilder *b);
unsigned char *hashpackBuildFinish(hashpackBuilder *b);

/* Listpack conversion
 * -------------------
 * hashpackFromListpack() converts a listpack of (field, value) or (member,
 * score) pairs. On success the listpack is consumed (its allocation is
 * reused or freed) and the hashpack returned. It returns NULL, leaving the
 * listpack alone, when the listpack can't be a hashpack of that kind: a
 * repeated key, an entry over HASHPACK_MAX_LEN bytes, too many pairs, a
 * corrupt entry or header count, and for a sorted set pairs not strictly
 * ordered by (score, member) or a NaN score. Every entry is validated as it
 * is read, so the listpack may come from an RDB file or a RESTORE payload
 * without deep sanitization.
 *
 * hashpackFromListpackLoad() is that for a listpack of 'size' bytes read
 * without deep sanitization: it first checks the header as
 * lpValidateIntegrity() does then, and returns NULL, leaving the listpack
 * alone, if that check fails or the listpack is empty or holds more than
 * 'max_items' pairs.
 *
 * hashpackToListpack() returns the listpack of a hashpack: the items keep
 * their order and the entries their bytes, and a score is written as
 * zzlInsertAt() stores it. */
unsigned char *hashpackFromListpack(hashpackKind k, unsigned char *lp);
unsigned char *hashpackFromListpackLoad(hashpackKind k, unsigned char *lp, size_t size,
                                        size_t max_items);
unsigned char *hashpackToListpack(hashpackKind k, const unsigned char *pk);

/* RDB and RESTORE
 * ---------------
 * hashpackValidateIntegrity() validates a hashpack of 'size' bytes read from
 * an RDB file or a RESTORE payload. Always checked, because every access
 * relies on it: the header, every section and entry inside the blob, and
 * the entry sizes adding up to the data area. With 'deep', also the
 * canonical forms the hashpack writes (integers in their smallest width and
 * never as strings). Returns 1 if valid, else 0.
 *
 * A hash saves its tags: 'deep' also checks them and that no field repeats,
 * in time linear in the pairs whatever tags the payload gives its fields.
 * Without 'deep' the entries are trusted, as a listpack's shallow check
 * trusts its entries, and the caller computes the tags again with
 * hashpackComputeTags(): a wrong tag would hide its field from lookups, and
 * an HSET of that field would add it a second time. A repeated field in the
 * payload itself is counted twice, and converting such a hash to a
 * hashtable panics, as it does for a listpack with a repeated field.
 *
 * A sorted set's tags depend on the seed of this process, so they are
 * always computed again here, and always checked: the members ordered by
 * (score, member), no NaN score, no repeated member, and score text that is
 * a number and nothing else (replies, ZSCAN and the AOF rewrite copy it, and
 * a RESP3 reply has no length). 'deep' also checks that score text is what
 * d2string() prints, no -0.0, and integer-tier scores a double holds
 * exactly. The caller then calls hashpackNarrow(), since the saved tier may
 * be wider than the scores need. */
int hashpackValidateIntegrity(hashpackKind k, unsigned char *pk, size_t size, int deep);
void hashpackComputeTags(hashpackKind k, unsigned char *pk);

/* Debug self-check. hashpackValidate() returns 1 if valid, else 0 and sets
 * *err; hashpackVerify() asserts it is valid. */
int hashpackValidate(hashpackKind k, const unsigned char *pk, const char **err);
void hashpackVerify(hashpackKind k, const unsigned char *pk);

#ifdef REDIS_TEST
int hashpackTest(int argc, char *argv[], int flags);
#endif

#endif
