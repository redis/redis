/* zpack.h -- compact encoding for small sorted sets.
 *
 * Copyright (c) 2026-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#ifndef __ZPACK_H
#define __ZPACK_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "endianconv.h"
#include "fast_float_strtod.h"

/* Representation of a zpack as implemented in zpack.c. A zpack holds a small
 * sorted set in one allocation, ordered by (score, member) exactly like the
 * listpack encoding, but stored as columns, so that most commands read only
 * the bytes they need: a lookup reads tags and members, a score range reads
 * scores, and a rank is an index.
 *
 * LAYOUT
 * ------
 * A header, then four columns with one item per member, in set order:
 *
 *   0       4       6      7       8
 *   +-------+-------+------+-------+-----------+-------+-------+----------+
 *   | bytes | count | tier | flags | scores    | tags  | lens  | members  |
 *   +-------+-------+------+-------+-----------+-------+-------+----------+
 *     u32     u16     u8     u8      count * W   count   count   the rest
 *
 *   bytes    total bytes used, header included, little-endian
 *   count    number of members, at most ZP_MAX_COUNT (65535), little-endian
 *   tier     how the scores are stored, see SCORES. W is its slot width.
 *   flags    reserved, 0
 *   scores   score i in the W-byte slot at offset 8 + i * W
 *   tags     one byte per member, to find it, see LOOKUP
 *   lens     one byte per member: its length, or its width as an integer,
 *            see MEMBERS
 *   members  the member bytes back to back
 *
 * For example, after ZADD k 1 a 2 bb 300 42 (the tags depend on the hash
 * seed, see LOOKUP):
 *
 *   header   18 00 00 00  03 00  02  00   24 bytes, 3 members, tier 2
 *   scores   01 00 | 02 00 | 2c 01        1, 2 and 300 as 2-byte integers
 *   tags     ff    | 81    | 7b
 *   lens     01    | 02    | 81           strings of 1 and 2 bytes, then
 *                                         an integer of 1 byte
 *   members  61    | 62 62 | 2a           "a", "bb", 42
 *
 * SCORES
 * ------
 * One tier for the whole set, always the narrowest one that holds every
 * score:
 *
 *   tier 1, 2, 3, 4, 6, 8   integral scores from -2^62 to 2^62, as signed
 *                           little-endian integers of that many bytes
 *   ZP_TIER_TEXT | W        any other score, and then every score of the
 *                           set, as d2string() text in a W-byte slot
 *
 *   integer slot, W = 2         text slot, W = 4
 *   +----+----+                 +----+----+----+----+
 *   | 2c | 01 |  300            | 03 | 31 | 2e | 35 |  "1.5"
 *   +----+----+                 +----+----+----+----+
 *                                len  text, then zero padding
 *
 * The integer tiers hold the scores d2string() prints as integers (see
 * double2ll()), the ones a listpack stores as integer entries. A text slot is
 * one byte longer than the longest text in the set, so at most ZP_TEXT_MAX + 1
 * bytes. Reading a text score parses it with fast_float_strtod(), writing one
 * formats it with d2string(), and a reply copies the text, which sends the
 * same bytes as addReplyDouble(). A -0.0 score is stored as 0, like the
 * listpack does.
 *
 * A score that doesn't fit the tier widens the whole set (zpWiden()), and the
 * set narrows again once the scores that needed the tier are gone
 * (zpNarrow()). In the example above:
 *
 *   ZADD k 1.5 c   tier 2 -> text, W = 4 (tier 0x44)
 *                  01 31 00 00 | 03 31 2e 35 | 01 32 00 00 | 03 33 30 30
 *                  "1"           "1.5"         "2"           "300"
 *   ZREM k c       text -> tier 2 again
 *
 * MEMBERS
 * -------
 * A member is a string of up to ZP_MAX_MEMBER_LEN (127) bytes, or an integer
 * when it is the canonical decimal form of an int64 (the string2ll() rule),
 * as in the listpack. Its lens byte tells which:
 *
 *    bit 7  bits 6..0
 *   +-----+-----------+
 *   |  0  |  length   |  a string of that many bytes, 0 to 127
 *   +-----+-----------+
 *   |  1  |  width w  |  an integer of w = 1..8 bytes, signed, little-endian
 *   +-----+-----------+
 *
 * Either way the member takes lens[i] & ZP_LEN_MASK bytes in the member area,
 * so member i starts at the sum of the sizes before it (zpMemberOffset(), 16
 * lens per SSE2 step). A walk keeps that offset as it goes (zpPos).
 *
 * LOOKUP
 * ------
 * A tag is the top byte of dictGenHashFunction() of the member's string form.
 * zpFind() compares the tag with 16 tags at a time (one SSE2 compare, a byte
 * loop elsewhere) and reads members only where the tag matches. The index of
 * the match is the member's rank:
 *
 *   ZSCORE k bb    tag("bb") = 81
 *
 *   tags     ff  81  7b      only index 1 matches: members 0 and 2 aren't read
 *   lens     01  02  81      member 1 is a 2-byte string at offset 1
 *   members  61 [62 62] 2a   it is "bb": rank 1, and score slot 1 holds 2
 *
 * Score ranges binary-search the score column (zpScoreBound()), and so do
 * lex ranges on a set whose scores are all equal (t_zset.c).
 *
 * RDB
 * ---
 * RDB_TYPE_ZSET_ZPACK is the blob as it is, tags included. The tags depend on
 * the hash seed, which changes between runs, so loading computes them again
 * (zpValidateIntegrityAndSetTags()).
 */

#define ZP_HDR_SIZE 8
#define ZP_MAX_MEMBER_LEN 127
#define ZP_MAX_COUNT 65535
#define ZP_TIER_TEXT 0x40    /* Text tier flag; the low 6 bits are the slot width. */
#define ZP_TEXT_MAX 25       /* Longest d2string() text: fpconv_dtoa() prints up to 25
                              * characters (-100000000000000030000000), not 24. */
#define ZP_LEN_INT 0x80      /* lens[i] flag: integer member. */
#define ZP_LEN_MASK 0x7f
/* Big enough for the string form of any member. */
#define ZP_MEMBER_BUF 128

/* -------------------------------------------------------------------------
 * Header and section access
 * ---------------------------------------------------------------------- */

static inline uint32_t zpBytes(const unsigned char *zp) {
    uint32_t v;
    memcpy(&v, zp, 4);
    return intrev32ifbe(v);
}

static inline unsigned int zpCount(const unsigned char *zp) {
    uint16_t v;
    memcpy(&v, zp + 4, 2);
    return intrev16ifbe(v);
}

static inline unsigned int zpTier(const unsigned char *zp) { return zp[6]; }
/* Integer tiers are their width (1..8) and a text tier is ZP_TIER_TEXT | W
 * with W < 64, so one mask gives both widths without a branch in every
 * section access (worth 1-3% on SORT and ZRANK). */
static inline unsigned int zpTierWidth(unsigned int tier) { return tier & 0x3f; }

static inline unsigned char *zpScores(const unsigned char *zp) {
    return (unsigned char *)zp + ZP_HDR_SIZE;
}
static inline unsigned char *zpTags(const unsigned char *zp) {
    return (unsigned char *)zp + ZP_HDR_SIZE + (size_t)zpCount(zp) * zpTierWidth(zpTier(zp));
}
static inline unsigned char *zpLens(const unsigned char *zp) {
    return zpTags(zp) + zpCount(zp);
}
static inline unsigned char *zpMembers(const unsigned char *zp) {
    return zpTags(zp) + 2 * (size_t)zpCount(zp);
}

/* -------------------------------------------------------------------------
 * Scores
 * ---------------------------------------------------------------------- */

static inline double zpDecodeScore(const unsigned char *p, unsigned int tier) {
    if (tier & ZP_TIER_TEXT) return fast_float_strtod((const char *)p + 1, p[0], NULL);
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
        return 0; /* No other tier: zpValidateIntegrityAndSetTags() rejects it. */
    }
}

static inline double zpScoreAt(const unsigned char *zp, unsigned int i) {
    unsigned int tier = zpTier(zp);
    return zpDecodeScore(zpScores(zp) + (size_t)i * zpTierWidth(tier), tier);
}

/* The stored text of score i (what d2string() prints), or NULL when the set
 * keeps integer scores. */
static inline const unsigned char *zpScoreText(const unsigned char *zp, unsigned int i, size_t *len) {
    unsigned int tier = zpTier(zp);
    if (!(tier & ZP_TIER_TEXT)) return NULL;
    const unsigned char *p = zpScores(zp) + (size_t)i * zpTierWidth(tier);
    *len = p[0];
    return p + 1;
}

/* -------------------------------------------------------------------------
 * Members
 * ---------------------------------------------------------------------- */

/* Bytes member i takes in the member area. */
static inline unsigned int zpMemberSize(const unsigned char *zp, unsigned int i) {
    return zpLens(zp)[i] & ZP_LEN_MASK;
}

static inline int64_t zpLoadInt(const unsigned char *p, unsigned int w) {
    uint64_t v = 0;
    for (unsigned int k = 0; k < w; k++) v |= (uint64_t)p[k] << (8 * k);
    unsigned int sh = 64 - 8 * w;
    return (int64_t)(v << sh) >> sh;
}

/* Offset of member i in the member area: the sum of the earlier sizes. */
size_t zpMemberOffset(const unsigned char *zp, unsigned int i);

/* Member i, at offset 'off' (from zpMemberOffset() or a running sum), the
 * way lpGetValue() returns it: a string sets 'sval' and 'slen', an integer
 * sets 'sval' to NULL and 'lval'. */
static inline void zpGetMember(const unsigned char *zp, unsigned int i, size_t off,
                               unsigned char **sval, unsigned int *slen, long long *lval)
{
    unsigned char l = zpLens(zp)[i];
    unsigned char *p = zpMembers(zp) + off;
    if (l & ZP_LEN_INT) {
        *sval = NULL;
        *lval = zpLoadInt(p, l & ZP_LEN_MASK);
    } else {
        *sval = p;
        *slen = l;
    }
}

/* String form of member i. Integers are formatted into 'buf', which must hold
 * ZP_MEMBER_BUF bytes. Strings point into the zpack. */
const unsigned char *zpMemberString(const unsigned char *zp, unsigned int i, size_t off,
                                    unsigned char *buf, size_t *len);

/* A position inside the zpack while walking it in either direction. */
typedef struct {
    unsigned int idx;
    size_t off;  /* Offset of member 'idx' in the member area. */
} zpPos;

static inline void zpPosSeek(const unsigned char *zp, unsigned int i, zpPos *pos) {
    pos->idx = i;
    pos->off = zpMemberOffset(zp, i);
}
static inline void zpPosNext(const unsigned char *zp, zpPos *pos) {
    pos->off += zpMemberSize(zp, pos->idx);
    pos->idx++;
}
/* Must not be called at index 0. */
static inline void zpPosPrev(const unsigned char *zp, zpPos *pos) {
    pos->idx--;
    pos->off -= zpMemberSize(zp, pos->idx);
}

/* -------------------------------------------------------------------------
 * API
 * ---------------------------------------------------------------------- */

unsigned char *zpNew(void);
void zpFree(unsigned char *zp);
unsigned char *zpDup(const unsigned char *zp);

/* Index of 'ele' or -1. Sets *score if not NULL. */
long zpFind(const unsigned char *zp, const unsigned char *ele, size_t len, double *score);

/* zpFind() with the member's tag from zpMemberTag(), and the insert of a
 * member that is not in the set, which returns the new pointer. A caller
 * that looks a member up and then inserts it hashes the member once. */
unsigned char zpMemberTag(const unsigned char *ele, size_t len);
long zpFindTag(const unsigned char *zp, const unsigned char *ele, size_t len,
               unsigned char tag, double *score);
unsigned char *zpInsertTag(unsigned char *zp, double score, const unsigned char *ele,
                           size_t len, unsigned char tag);

/* Build a zpack in one pass from 'n' members given in (score, member) order
 * and without repeats, the way a skiplist or a B+ tree iterates them. The
 * member bytes passed to zpBuildAdd() must stay valid until zpBuildFinish(),
 * which frees the builder and returns the zpack. */
typedef struct zpBuilder zpBuilder;
zpBuilder *zpBuildStart(unsigned int n);
void zpBuildAdd(zpBuilder *b, double score, const unsigned char *ele, size_t len);
unsigned char *zpBuildFinish(zpBuilder *b);

/* Delete 'n' members starting at index 'first'. */
unsigned char *zpDeleteRange(unsigned char *zp, unsigned int first, unsigned int n);
static inline unsigned char *zpDeleteAt(unsigned char *zp, unsigned int i) {
    return zpDeleteRange(zp, i, 1);
}

/* Change the score of member i, moving it to keep the order. When
 * 'newidx' is not NULL it receives the member's new index. */
unsigned char *zpUpdateScore(unsigned char *zp, unsigned int i, double score, unsigned int *newidx);

/* First index with a score in the range, or -1. Last index likewise. */
long zpFirstInRange(const unsigned char *zp, double min, int minex, double max, int maxex);
long zpLastInRange(const unsigned char *zp, double min, int minex, double max, int maxex);

/* Number of members with a score below 'min' (or at most 'min' if
 * exclusive): the index of the first member at or above the bound. */
unsigned int zpScoreLowerBound(const unsigned char *zp, double min, int minex);
/* Index after the last member with a score at most 'max' (below if exclusive). */
unsigned int zpScoreUpperBound(const unsigned char *zp, double max, int maxex);

/* Lexicographic ranges work on zlexrangespec bounds, so they live in t_zset.c:
 * zzpFirstInLexRange() and zzpLastInLexRange(). */

/* Conversion from and to a listpack holding (member, score) pairs.
 * zpFromListpack() returns NULL, leaving the listpack alone, when the pairs
 * are not strictly ordered by (score, member), hold a NaN score, repeat a
 * member, have a member over ZP_MAX_MEMBER_LEN bytes, or are too many, and
 * when an entry or the header count is corrupt. */
unsigned char *zpFromListpack(unsigned char *lp);
unsigned char *zpToListpack(const unsigned char *zp);

/* Validate a zpack of 'size' bytes read from an RDB file or a RESTORE
 * payload, and set its tags, which the saved bytes can't be trusted for.
 * Always checked, because every zpack function relies on it: the header and
 * tier, every section, member and score text inside the blob, the members
 * ordered by (score, member), no NaN score and no repeated member. With
 * 'deep', also the canonical forms the zpack writes: integer members in
 * their smallest width and never as strings, score text as d2string()
 * prints it, no -0.0, integer-tier scores a double holds exactly.
 * Replies, ZSCAN and the AOF rewrite copy score text as it is, so even
 * without 'deep' it must be a number and nothing else (a RESP3 reply has no
 * length), and one that ZADD and RESP3 clients read back as the same score.
 * Returns 1 if valid, else 0. The caller then calls zpNarrow(), since the
 * saved tier may be wider than the scores need. */
int zpValidateIntegrityAndSetTags(unsigned char *zp, size_t size, int deep);

/* Rewrite the scores in a wider tier. */
unsigned char *zpWiden(unsigned char *zp, unsigned int tier);

/* Rewrite the scores in the narrowest tier that holds them, if that is
 * narrower than the current one. Deletes and score updates narrow by
 * themselves; this is for a zpack loaded from elsewhere. */
unsigned char *zpNarrow(unsigned char *zp);

/* Score i as the text d2string() prints for it: the stored text in a text
 * tier, else the integer formatted into 'buf' (ZP_SCORE_BUF bytes). */
#define ZP_SCORE_BUF 32
const char *zpScoreString(const unsigned char *zp, unsigned int i, char *buf, size_t *len);

/* Debug self-check. Returns 1 if valid, else 0 and logs nothing. */
int zpValidate(const unsigned char *zp, const char **err);
void zpVerify(const unsigned char *zp);

#endif
