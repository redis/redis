/* zpack.h -- compact encoding for small sorted sets.
 *
 * A zpack holds a small sorted set in one allocation, ordered by (score,
 * member) exactly like the listpack encoding:
 *
 *   offset  size        field
 *   0       4           u32 bytes      total bytes used
 *   4       2           u16 count      number of members
 *   6       1           u8  tier       score tier, see below
 *   7       1           u8  flags      reserved, 0
 *   8       count * w   scores         w bytes each, little-endian
 *   .       count       tags           top byte of the member hash
 *   .       count       lens           member length or integer width
 *   .       ...         members        member bytes back to back
 *
 * Scores: one tier for the whole set. Integer tiers 1, 2, 3, 4, 6 and 8 store
 * integral scores as signed little-endian integers of that many bytes. They
 * hold the integral scores from -2^62 to 2^62, which d2string() prints as
 * integers (see double2ll()), so a listpack stores them as integer entries.
 * A set with any other score uses a text tier, ZP_TIER_TEXT | W: every score
 * sits in a W-byte slot, [len][d2string() text], where W is one more than the
 * longest text in the set. Reading a score parses the text with
 * fast_float_strtod(), writing one formats it with d2string(), and a reply can
 * copy the text. A score that does not fit the current tier widens the whole
 * set, and the set narrows again once the scores that needed the tier are gone
 * (zpNarrow()), so the tier is always the narrowest one that holds the scores.
 * A -0.0 score is stored as 0, like the listpack does.
 *
 * Members: lens[i] bit 7 clear means a string member of lens[i] bytes (0 to
 * 127). lens[i] = 0x80 | w means an integer member stored as a w-byte signed
 * little-endian integer (w = 1..8). Only the canonical decimal form of an
 * int64 (the string2ll() rule) is stored as an integer. In both cases the
 * member takes lens[i] & 0x7f bytes in the member area.
 *
 * Tags are dictGenHashFunction() of the member's string form, shifted right
 * by 56. The RDB format (RDB_TYPE_ZSET_ZPACK) is this blob as it is, tags
 * included, but they depend on the hash seed, which changes between runs, so
 * loading computes them again (zpValidateIntegrityAndSetTags()).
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

/* Write the listpack zpToListpack() returns into 'buf', which must hold
 * zpListpackBound() bytes, without building a listpack. Returns its bytes. */
size_t zpListpackBound(const unsigned char *zp);
size_t zpWriteListpack(const unsigned char *zp, unsigned char *buf);

/* Validate a zpack of 'size' bytes read from an RDB file or a RESTORE
 * payload, and set its tags, which the saved bytes can't be trusted for.
 * Always checked, because every zpack function relies on it: the header and
 * tier, every section, member and score text inside the blob, the members
 * ordered by (score, member), no NaN score and no repeated member. With
 * 'deep', also the canonical forms the zpack writes: integer members in
 * their smallest width and never as strings, score text as d2string()
 * prints it, no -0.0, integer-tier scores a double holds exactly.
 * A RESP3 reply copies score text as it is, without a length, so the text
 * must be a number and nothing else even without 'deep'.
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
