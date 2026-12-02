/* zpack.c -- compact encoding for small sorted sets. See zpack.h for the
 * layout: integer scores in integer tiers, every other score as d2string()
 * text in fixed-width slots.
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

#include "zpack.h"
#include "zmalloc.h"
#include "listpack.h"
#include "util.h"
#include "fast_float_strtod.h"
#include "redisassert.h"

#if defined(__SSE2__)
#include <emmintrin.h>
#endif

uint64_t dictGenHashFunction(const void *key, size_t len);

/* -------------------------------------------------------------------------
 * Small helpers
 * ---------------------------------------------------------------------- */

static inline void zpSetBytes(unsigned char *zp, uint32_t v) {
    v = intrev32ifbe(v);
    memcpy(zp, &v, 4);
}

static inline void zpSetCount(unsigned char *zp, unsigned int v) {
    uint16_t x = intrev16ifbe((uint16_t)v);
    memcpy(zp + 4, &x, 2);
}

static inline unsigned char zpTagFor(const unsigned char *s, size_t len) {
    return (unsigned char)(dictGenHashFunction(s, len) >> 56);
}

/* Smallest number of bytes that holds 'v' as a signed integer. */
static inline unsigned int zpIntWidth(int64_t v) {
    for (unsigned int w = 1; w < 8; w++) {
        int64_t lim = (int64_t)1 << (8 * w - 1);
        if (v >= -lim && v < lim) return w;
    }
    return 8;
}

static inline void zpStoreInt(unsigned char *p, int64_t v, unsigned int w) {
    uint64_t u = (uint64_t)v;
    for (unsigned int k = 0; k < w; k++) p[k] = (unsigned char)(u >> (8 * k));
}

/* Store score 's' in the slot at 'p'. In the text tier, 'txt' and 'tlen'
 * are its d2string() text when the caller has it already; with tlen 0 the
 * text is formatted here. */
static inline void zpEncodeScoreText(unsigned char *p, unsigned int tier, double s,
                                     const char *txt, size_t tlen)
{
    if (tier & ZP_TIER_TEXT) {
        char buf[MAX_D2STRING_CHARS];
        unsigned int w = zpTierWidth(tier);
        if (tlen == 0) {
            tlen = (size_t)d2string(buf, sizeof(buf), s);
            txt = buf;
        }
        assert(tlen + 1 <= w);
        p[0] = (unsigned char)tlen;
        memcpy(p + 1, txt, tlen);
        memset(p + 1 + tlen, 0, w - 1 - tlen);
    } else {
        zpStoreInt(p, (int64_t)s, tier);
    }
}

static inline void zpEncodeScore(unsigned char *p, unsigned int tier, double s) {
    zpEncodeScoreText(p, tier, s, NULL, 0);
}

/* Rewrite the slot at 'op' of tier 'ot' as a slot of tier 'nt' at 'np', for
 * zpWiden() and zpNarrowLost(). A text slot that stays text moves as text,
 * without a parse and a format. The two slots may overlap: the old one is
 * read before the new one is written. */
static inline void zpMoveSlot(unsigned char *np, unsigned int nt,
                              const unsigned char *op, unsigned int ot)
{
    if ((ot & ZP_TIER_TEXT) && (nt & ZP_TIER_TEXT)) {
        unsigned char tmp[ZP_TEXT_MAX + 1];
        memcpy(tmp, op, (size_t)op[0] + 1);
        zpEncodeScoreText(np, nt, 0, (const char *)tmp + 1, tmp[0]);
    } else {
        zpEncodeScore(np, nt, zpDecodeScore(op, ot));
    }
}

/* The integer tiers hold the integral scores from -2^62 to 2^62: the ones
 * d2string() prints as integers (see double2ll()), so the ones a listpack
 * stores as integer entries. */
#define ZP_INT_LIMIT 4611686018427387904.0

/* The integer tier that holds 'v': its width, as there are no 5 and 7 byte
 * tiers. */
static inline unsigned int zpIntTier(int64_t v) {
    const unsigned int w = zpIntWidth(v);
    return w == 5 || w == 7 ? w + 1 : w;
}

/* The text tier whose slots hold texts of up to 'len' bytes. */
static inline unsigned int zpTextTier(size_t len) {
    return ZP_TIER_TEXT | (unsigned int)(len + 1);
}

/* Whether an integer tier holds 's', and its value as an integer if so. */
static inline int zpIsIntScore(double s, int64_t *v) {
    if (!(s >= -ZP_INT_LIMIT && s <= ZP_INT_LIMIT)) return 0; /* NaN too. */
    *v = (int64_t)s;
    return (double)*v == s;
}

/* Whether the score whose d2string() text this is is one an integer tier
 * holds: an integer from -2^62 to 2^62, without a parse. Digits alone are
 * not enough, as d2string() prints -1.2345678901234567e23 as
 * -123456789012345670000000. */
static inline int zpTextIsInt(const unsigned char *s, size_t len) {
    const size_t k = len && s[0] == '-', digits = len - k;
    if (digits == 0 || digits > 19) return 0;
    for (size_t j = k; j < len; j++)
        if (s[j] < '0' || s[j] > '9') return 0;
    return digits < 19 || memcmp(s + k, "4611686018427387904", 19) <= 0;
}

/* The tier 's' needs. For the text tier its text goes to 'buf', which holds
 * MAX_D2STRING_CHARS, and its length to *len; otherwise *len is 0. */
static unsigned int zpTierForText(double s, char *buf, size_t *len) {
    int64_t v = 0;
    *len = 0;
    if (zpIsIntScore(s, &v)) return zpIntTier(v);
    *len = (size_t)d2string(buf, MAX_D2STRING_CHARS, s);
    assert(*len >= 1 && *len <= ZP_TEXT_MAX);
    return zpTextTier(*len);
}

/* Smallest tier that holds 's'. */
static unsigned int zpTierFor(double s) {
    char buf[MAX_D2STRING_CHARS];
    size_t len;
    return zpTierForText(s, buf, &len);
}

const char *zpScoreString(const unsigned char *zp, unsigned int i, char *buf, size_t *len) {
    const unsigned char *t = zpScoreText(zp, i, len);
    if (t) return (const char *)t;
    /* What d2string() prints for an integer tier's score: the integer. */
    *len = ll2string(buf, ZP_SCORE_BUF, (long long)zpScoreAt(zp, i));
    return buf;
}

/* The tier a set now in tier 'cur' needs to hold 's'. In a text tier every
 * score is text, integral ones too, so their text must fit the slot. */
static unsigned int zpTierNeeded(unsigned int cur, double s, char *buf, size_t *len) {
    unsigned int t = zpTierForText(s, buf, len);
    if ((cur & ZP_TIER_TEXT) && !(t & ZP_TIER_TEXT)) {
        *len = (size_t)d2string(buf, MAX_D2STRING_CHARS, s);
        t = zpTextTier(*len);
    }
    return t;
}

/* Sum of the member sizes lens[a..b). */
static inline size_t zpSumLens(const unsigned char *lens, unsigned int a, unsigned int b) {
    size_t sum = 0;
    unsigned int k = a;
#if defined(__SSE2__)
    if (b - a >= 16) {
        const __m128i mask = _mm_set1_epi8(ZP_LEN_MASK);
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
    for (; k < b; k++) sum += lens[k] & ZP_LEN_MASK;
    return sum;
}

size_t zpMemberOffset(const unsigned char *zp, unsigned int i) {
    return zpSumLens(zpLens(zp), 0, i);
}

const unsigned char *zpMemberString(const unsigned char *zp, unsigned int i, size_t off,
                                    unsigned char *buf, size_t *len)
{
    unsigned char l = zpLens(zp)[i];
    const unsigned char *p = zpMembers(zp) + off;
    if (l & ZP_LEN_INT) {
        *len = ll2string((char *)buf, ZP_MEMBER_BUF, zpLoadInt(p, l & ZP_LEN_MASK));
        return buf;
    }
    *len = l;
    return p;
}

/* Compare member i with a string, like zzlCompareElements(). */
static int zpCompareMember(const unsigned char *zp, unsigned int i, size_t off,
                           const unsigned char *s, size_t len)
{
    unsigned char buf[ZP_MEMBER_BUF];
    size_t mlen;
    const unsigned char *m = zpMemberString(zp, i, off, buf, &mlen);
    return memcmplen(m, mlen, s, len);
}

/* Whether a member is the canonical form of an int64 (the string2ll() rule),
 * which a zpack stores as an integer. */
static inline int zpMemberIsInt(const unsigned char *s, size_t len, long long *v) {
    return len < LONG_STR_SIZE && string2ll((const char *)s, len, v);
}

/* Member (ele, len) the way a zpack stores it: an integer sets e->sval to
 * NULL and e->lval, a string sets e->sval and e->slen. Returns the bytes it
 * takes in the member area. */
static inline unsigned int zpMemberEntry(const unsigned char *ele, size_t len, listpackEntry *e) {
    long long v;
    if (zpMemberIsInt(ele, len, &v)) {
        e->sval = NULL;
        e->slen = 0;
        e->lval = v;
        return zpIntWidth(v);
    }
    assert(len <= ZP_MAX_MEMBER_LEN);
    /* A NULL sval means an integer, so an empty member needs a pointer. */
    e->sval = (unsigned char *)(ele ? ele : (const unsigned char *)"");
    e->slen = (unsigned int)len;
    e->lval = 0;
    return (unsigned int)len;
}

/* Write member 'e', from zpMemberEntry(), at 'p'. Returns its lens[] byte. */
static inline unsigned char zpWriteMember(unsigned char *p, const listpackEntry *e) {
    if (e->sval) {
        memcpy(p, e->sval, e->slen);
        return (unsigned char)e->slen;
    }
    const unsigned int w = zpIntWidth(e->lval);
    zpStoreInt(p, e->lval, w);
    return ZP_LEN_INT | w;
}

/* -------------------------------------------------------------------------
 * Creation
 * ---------------------------------------------------------------------- */

unsigned char *zpNew(void) {
    unsigned char *zp = zmalloc(ZP_HDR_SIZE);
    zpSetBytes(zp, ZP_HDR_SIZE);
    zpSetCount(zp, 0);
    zp[6] = 1;
    zp[7] = 0;
    return zp;
}

void zpFree(unsigned char *zp) {
    zfree(zp);
}

unsigned char *zpDup(const unsigned char *zp) {
    size_t n = zpBytes(zp);
    unsigned char *copy = zmalloc(n);
    memcpy(copy, zp, n);
    return copy;
}

/* -------------------------------------------------------------------------
 * Lookup
 * ---------------------------------------------------------------------- */

unsigned char zpMemberTag(const unsigned char *ele, size_t len) {
    return zpTagFor(ele, len);
}

static inline long zpFindTagged(const unsigned char *zp, const unsigned char *ele, size_t len,
                                unsigned char tag, double *score);

long zpFind(const unsigned char *zp, const unsigned char *ele, size_t len, double *score) {
    /* No hash for what can't be there. */
    if (zpCount(zp) == 0 || len > ZP_MAX_MEMBER_LEN) return -1;
    return zpFindTagged(zp, ele, len, zpTagFor(ele, len), score);
}

long zpFindTag(const unsigned char *zp, const unsigned char *ele, size_t len,
               unsigned char tag, double *score)
{
    if (zpCount(zp) == 0 || len > ZP_MAX_MEMBER_LEN) return -1;
    return zpFindTagged(zp, ele, len, tag, score);
}

/* The lookup, for a member that may be there. */
static inline long zpFindTagged(const unsigned char *zp, const unsigned char *ele, size_t len,
                                unsigned char tag, double *score)
{
    const unsigned int n = zpCount(zp);

    const unsigned char *tags = zpTags(zp);
    const unsigned char *lens = zpLens(zp);
    const unsigned char *blob = zpMembers(zp);
    const unsigned char *end = zp + zpBytes(zp);
    int isint = -1;
    long long ival = 0;
    unsigned int scanned = 0;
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
            off += zpSumLens(lens, scanned, j);
            scanned = j;
            unsigned char l = lens[j];
            if (l & ZP_LEN_INT) {
                if (isint < 0) isint = zpMemberIsInt(ele, len, &ival);
                if (!isint || zpLoadInt(blob + off, l & ZP_LEN_MASK) != ival) continue;
            } else if (l != len || memcmp(blob + off, ele, len) != 0) {
                continue;
            }
            if (score) *score = zpScoreAt(zp, j);
            return j;
        }
    }
    return -1;
}

/* First index in [lo, hi) whose score is above 'min', or at least 'min'
 * when 'minex' is 0. */
static inline unsigned int zpScoreBound(const unsigned char *zp, unsigned int lo, unsigned int hi,
                                        double min, int minex)
{
    const unsigned int tier = zpTier(zp), w = zpTierWidth(tier);
    const unsigned char *sc = zpScores(zp);
    while (lo < hi) {
        unsigned int mid = lo + (hi - lo) / 2;
        double s = zpDecodeScore(sc + (size_t)mid * w, tier);
        if (minex ? s > min : s >= min) hi = mid; else lo = mid + 1;
    }
    return lo;
}

/* First index q in [lo, hi) whose (score, member) sorts after the given pair. */
static unsigned int zpSearch(const unsigned char *zp, unsigned int lo, unsigned int hi,
                             double score, const unsigned char *ele, size_t len)
{
    const unsigned int tier = zpTier(zp), w = zpTierWidth(tier);
    const unsigned char *sc = zpScores(zp);
    unsigned int q = zpScoreBound(zp, lo, hi, score, 0);
    if (q < hi && zpDecodeScore(sc + (size_t)q * w, tier) == score) {
        size_t off = zpMemberOffset(zp, q);
        while (q < hi && zpDecodeScore(sc + (size_t)q * w, tier) == score &&
               zpCompareMember(zp, q, off, ele, len) < 0)
        {
            off += zpMemberSize(zp, q);
            q++;
        }
    }
    return q;
}

/* Index of the first member whose score passes the lower bound. */
unsigned int zpScoreLowerBound(const unsigned char *zp, double min, int minex) {
    return zpScoreBound(zp, 0, zpCount(zp), min, minex);
}

/* Index of the first member whose score fails the upper bound: the first
 * that passes the opposite lower bound. Every score fails a NaN 'max', which
 * a module can pass. */
unsigned int zpScoreUpperBound(const unsigned char *zp, double max, int maxex) {
    if (isnan(max)) return 0;
    return zpScoreBound(zp, 0, zpCount(zp), max, !maxex);
}

long zpFirstInRange(const unsigned char *zp, double min, int minex, double max, int maxex) {
    unsigned int n = zpCount(zp);
    if (min > max || (min == max && (minex || maxex))) return -1;
    unsigned int q = zpScoreLowerBound(zp, min, minex);
    if (q >= n) return -1;
    double s = zpScoreAt(zp, q);
    if (maxex ? s < max : s <= max) return q;
    return -1;
}

long zpLastInRange(const unsigned char *zp, double min, int minex, double max, int maxex) {
    if (min > max || (min == max && (minex || maxex))) return -1;
    unsigned int q = zpScoreUpperBound(zp, max, maxex);
    if (q == 0) return -1;
    double s = zpScoreAt(zp, q - 1);
    if (minex ? s > min : s >= min) return q - 1;
    return -1;
}

/* -------------------------------------------------------------------------
 * Modification
 * ---------------------------------------------------------------------- */

unsigned char *zpWiden(unsigned char *zp, unsigned int tier) {
    unsigned int ot = zpTier(zp);
    if (tier <= ot) return zp;
    unsigned int n = zpCount(zp);
    if ((tier & ZP_TIER_TEXT) && !(ot & ZP_TIER_TEXT)) {
        size_t maxlen = 0;
        for (unsigned int i = 0; i < n; i++) {
            size_t l = sdigits10((int64_t)zpScoreAt(zp, i));
            if (l > maxlen) maxlen = l;
        }
        if (maxlen + 1 > zpTierWidth(tier)) tier = zpTextTier(maxlen);
        /* The sections below only grow. The text of the widest score of an
         * integer tier never fits its integer slot, so this only guards. */
        if (zpTierWidth(tier) < zpTierWidth(ot)) tier = ZP_TIER_TEXT | zpTierWidth(ot);
    }
    unsigned int ow = zpTierWidth(ot), nw = zpTierWidth(tier);
    size_t bytes = zpBytes(zp);
    size_t t = ZP_HDR_SIZE + (size_t)n * ow;
    size_t nbytes = bytes + (size_t)n * (nw - ow);
    assert(nbytes <= UINT32_MAX);

    zp = zrealloc(zp, nbytes);
    /* Tags, lengths and members move up by the growth of the scores. */
    memmove(zp + ZP_HDR_SIZE + (size_t)n * nw, zp + t, bytes - t);
    /* The scores grow, so rewrite them from the last one down. A wider tier
     * than a text tier is a text tier too. */
    for (unsigned int i = n; i-- > 0;)
        zpMoveSlot(zp + ZP_HDR_SIZE + (size_t)i * nw, tier, zp + ZP_HDR_SIZE + (size_t)i * ow, ot);
    zp[6] = (unsigned char)tier;
    zpSetBytes(zp, (uint32_t)nbytes);
    return zp;
}

/* Insert member 'e' from zpMemberEntry(), which takes 'msize' bytes, at
 * index 'pos', with its bytes at offset 'off'. The tier must already hold
 * 'score'. Sections are shifted from the last to the first, so nothing is
 * overwritten before it is moved. */
static unsigned char *zpInsertAt(unsigned char *zp, unsigned int pos, size_t off, double score,
                                 const char *txt, size_t tlen,
                                 const listpackEntry *e, unsigned int msize, unsigned char tag)
{
    const unsigned int n = zpCount(zp), tier = zpTier(zp), w = zpTierWidth(tier);
    assert(n < ZP_MAX_COUNT);
    const size_t bytes = zpBytes(zp);
    const size_t t = ZP_HDR_SIZE + (size_t)n * w, l = t + n, m = l + n;
    const size_t bloblen = bytes - m;
    const size_t nbytes = bytes + w + 2 + msize;
    const size_t t2 = t + w, l2 = l + w + 1, m2 = m + w + 2;
    assert(nbytes <= UINT32_MAX);

    /* A string member's bytes are the caller's, never inside 'zp', so the
     * realloc can't move them. */
    zp = zrealloc(zp, nbytes);
    /* Members. */
    memmove(zp + m2 + off + msize, zp + m + off, bloblen - off);
    memmove(zp + m2, zp + m, off);
    const unsigned char lenbyte = zpWriteMember(zp + m2 + off, e);
    /* Lengths. */
    memmove(zp + l2 + pos + 1, zp + l + pos, n - pos);
    memmove(zp + l2, zp + l, pos);
    zp[l2 + pos] = lenbyte;
    /* Tags. */
    memmove(zp + t2 + pos + 1, zp + t + pos, n - pos);
    memmove(zp + t2, zp + t, pos);
    zp[t2 + pos] = tag;
    /* Scores. */
    memmove(zp + ZP_HDR_SIZE + (size_t)(pos + 1) * w, zp + ZP_HDR_SIZE + (size_t)pos * w,
            (size_t)(n - pos) * w);
    zpEncodeScoreText(zp + ZP_HDR_SIZE + (size_t)pos * w, tier, score, txt, tlen);

    zpSetBytes(zp, (uint32_t)nbytes);
    zpSetCount(zp, n + 1);
    return zp;
}

unsigned char *zpInsertTag(unsigned char *zp, double score, const unsigned char *ele,
                           size_t len, unsigned char tag)
{
    if (score == 0) score = 0; /* -0.0 is stored as 0, like the listpack does. */
    char txt[MAX_D2STRING_CHARS];
    size_t tlen;
    unsigned int need = zpTierNeeded(zpTier(zp), score, txt, &tlen);
    if (need > zpTier(zp)) zp = zpWiden(zp, need);

    listpackEntry e;
    const unsigned int msize = zpMemberEntry(ele, len, &e);
    unsigned int pos = zpSearch(zp, 0, zpCount(zp), score, ele, len);
    size_t off = zpMemberOffset(zp, pos);
    return zpInsertAt(zp, pos, off, score, txt, tlen, &e, msize, tag);
}

/* -------------------------------------------------------------------------
 * Narrowing
 *
 * The tier is the narrowest one that holds the scores: in an integer tier
 * some score needs its full width; in a text tier some text fills the slots
 * and some score is one that no integer tier holds. A delete or an update
 * that takes away the last score with one of these properties narrows the
 * set, so a wide score that came and went costs nothing afterwards.
 * ---------------------------------------------------------------------- */

#define ZP_LOST_WIDTH 1 /* The score filling the slot width may be gone. */
#define ZP_LOST_TEXT 2  /* The last score no integer tier holds may be gone. */

/* What a text-tier slot of width 'w' has of what the tier is as wide for. */
static inline int zpTextSlotHas(const unsigned char *p, unsigned int w) {
    return (p[0] + 1u == w ? ZP_LOST_WIDTH : 0) | (zpTextIsInt(p + 1, p[0]) ? 0 : ZP_LOST_TEXT);
}

/* What removing score i may take from the tier. Cheap enough for every
 * delete: no parse, no format. */
static inline int zpScoreLoses(const unsigned char *zp, unsigned int i) {
    const unsigned int n = zpCount(zp), tier = zpTier(zp), w = zpTierWidth(tier);
    const unsigned char *p = zpScores(zp) + (size_t)i * w;
    if (!(tier & ZP_TIER_TEXT)) {
        /* Sorted, so only the first or the last score can need the widest
         * integer, and nothing is narrower than tier 1. */
        if (tier == 1 || (i != 0 && i + 1 != n)) return 0;
        return zpIntTier(zpLoadInt(p, w)) == tier ? ZP_LOST_WIDTH : 0;
    }
    return zpTextSlotHas(p, w);
}

/* Clear from 'lost' what the text-tier slots next to [a, b) still have: a
 * neighbour is usually a score of about the same size, which spares the
 * scan in zpNarrowLost(). */
static inline int zpNeighboursKeep(const unsigned char *zp, unsigned int a, unsigned int b, int lost) {
    const unsigned int n = zpCount(zp), w = zpTierWidth(zpTier(zp));
    const unsigned char *sc = zpScores(zp);
    if (lost && b < n) lost &= ~zpTextSlotHas(sc + (size_t)b * w, w);
    if (lost && a > 0) lost &= ~zpTextSlotHas(sc + (size_t)(a - 1) * w, w);
    return lost;
}

/* What replacing score i with 's', whose text in a text tier is 'tlen'
 * bytes long, may take from the tier, which already holds 's'. */
static int zpScoreReplaceLoses(const unsigned char *zp, unsigned int i, double s, size_t tlen) {
    const unsigned int tier = zpTier(zp), w = zpTierWidth(tier);
    if (!(tier & ZP_TIER_TEXT)) {
        /* An integer tier that holds 's' holds it as an integer. */
        if (zpIntTier((int64_t)s) == tier) return 0;
        return zpScoreLoses(zp, i);
    }
    const unsigned char *p = zpScores(zp) + (size_t)i * w;
    int lost = 0;
    int64_t v = 0;
    if (p[0] + 1u == w && tlen + 1 != w) lost |= ZP_LOST_WIDTH;
    if (!zpTextIsInt(p + 1, p[0]) && zpIsIntScore(s, &v)) lost |= ZP_LOST_TEXT;
    return zpNeighboursKeep(zp, i, i + 1, lost);
}

/* Narrow the tier if what 'lost' says may be gone is gone. What wasn't lost
 * is known to be there still. */
static unsigned char *zpNarrowLost(unsigned char *zp, int lost) {
    const unsigned int n = zpCount(zp), ot = zpTier(zp), ow = zpTierWidth(ot);
    const unsigned char *sc = zpScores(zp);
    unsigned int nt;
    if (n == 0) {
        zp[6] = 1; /* No score slots: nothing moves. */
        return zp;
    }
    if (ot & ZP_TIER_TEXT) {
        int wide = !(lost & ZP_LOST_WIDTH), text = !(lost & ZP_LOST_TEXT);
        if (wide && text) return zp;
        /* Look for a score that still has it, from both ends inward: the
         * scores of the largest magnitude, often the longest texts, first.
         * Only a set that narrows is scanned to the end. */
        size_t maxlen = 0;
        for (unsigned int j = 0; j < n && !(wide && text); j++) {
            const unsigned int i = (j & 1) ? n - 1 - j / 2 : j / 2;
            const unsigned char *p = sc + (size_t)i * ow;
            if (p[0] > maxlen) maxlen = p[0];
            if (!wide) wide = p[0] + 1u == ow;
            if (!text) text = !zpTextIsInt(p + 1, p[0]);
        }
        if (wide && text) return zp;
        nt = wide ? ot : zpTextTier(maxlen);
        if (!text) {
            /* Every text reads as an integer. An integer tier holds them,
             * unless one is out of its range: a zpack loaded without deep
             * sanitization may hold any digits. */
            unsigned int it = 1;
            int ok = 1;
            for (unsigned int i = 0; i < n && ok; i++) {
                const unsigned char *p = sc + (size_t)i * ow;
                int64_t v = 0;
                ok = zpIsIntScore(fast_float_strtod((const char *)p + 1, p[0], NULL), &v);
                if (ok && zpIntTier(v) > it) it = zpIntTier(v);
            }
            if (ok) nt = it;
        }
    } else {
        if (!(lost & ZP_LOST_WIDTH)) return zp;
        /* Sorted, so the integers that need the most bytes are at the ends. */
        const unsigned int t0 = zpIntTier(zpLoadInt(sc, ow));
        const unsigned int t1 = zpIntTier(zpLoadInt(sc + (size_t)(n - 1) * ow, ow));
        nt = t0 > t1 ? t0 : t1;
    }
    const unsigned int nw = zpTierWidth(nt);
    if (nt >= ot || nw >= ow) return zp;

    const size_t bytes = zpBytes(zp), t = ZP_HDR_SIZE + (size_t)n * ow;
    const size_t nbytes = bytes - (size_t)n * (ow - nw);
    /* The slots shrink, so rewrite them from the first one up: each one is
     * read before anything is written over it. */
    for (unsigned int i = 0; i < n; i++)
        zpMoveSlot(zp + ZP_HDR_SIZE + (size_t)i * nw, nt, zp + ZP_HDR_SIZE + (size_t)i * ow, ot);
    /* Tags, lengths and members move down by what the scores gave up. */
    memmove(zp + ZP_HDR_SIZE + (size_t)n * nw, zp + t, bytes - t);
    zp[6] = (unsigned char)nt;
    zpSetBytes(zp, (uint32_t)nbytes);
    return zrealloc(zp, nbytes);
}

unsigned char *zpNarrow(unsigned char *zp) {
    return zpNarrowLost(zp, ZP_LOST_WIDTH | ZP_LOST_TEXT);
}

unsigned char *zpDeleteRange(unsigned char *zp, unsigned int first, unsigned int k) {
    const unsigned int n = zpCount(zp);
    if (k == 0) return zp;
    assert(first + k <= n);
    const unsigned int tier = zpTier(zp), w = zpTierWidth(tier);
    /* What the deleted scores take from the tier, see zpScoreLoses(). */
    int lost = 0;
    if (tier & ZP_TIER_TEXT) {
        const unsigned char *sc = zp + ZP_HDR_SIZE;
        for (unsigned int i = first; i < first + k && lost != (ZP_LOST_WIDTH | ZP_LOST_TEXT); i++)
            lost |= zpTextSlotHas(sc + (size_t)i * w, w);
        lost = zpNeighboursKeep(zp, first, first + k, lost);
    } else if (tier > 1 && (first == 0 || first + k == n)) {
        lost = ZP_LOST_WIDTH; /* An end goes: zpNarrowLost() checks the new ends. */
    }
    const size_t bytes = zpBytes(zp);
    const size_t t = ZP_HDR_SIZE + (size_t)n * w, l = t + n, m = l + n;
    const unsigned char *lens = zp + l;
    const size_t offa = zpSumLens(lens, 0, first);
    const size_t offb = offa + zpSumLens(lens, first, first + k);
    const unsigned int n2 = n - k, tail = n - first - k;
    const size_t t2 = ZP_HDR_SIZE + (size_t)n2 * w, l2 = t2 + n2, m2 = l2 + n2;
    const size_t nbytes = bytes - (size_t)k * (w + 2) - (offb - offa);

    /* Every section moves down, so shift them from the first to the last. */
    memmove(zp + ZP_HDR_SIZE + (size_t)first * w, zp + ZP_HDR_SIZE + (size_t)(first + k) * w,
            (size_t)tail * w);
    memmove(zp + t2, zp + t, first);
    memmove(zp + t2 + first, zp + t + first + k, tail);
    memmove(zp + l2, zp + l, first);
    memmove(zp + l2 + first, zp + l + first + k, tail);
    memmove(zp + m2, zp + m, offa);
    memmove(zp + m2 + offa, zp + m + offb, (bytes - m) - offb);

    zpSetBytes(zp, (uint32_t)nbytes);
    zpSetCount(zp, n2);
    zp = zrealloc(zp, nbytes);
    return lost ? zpNarrowLost(zp, lost) : zp;
}

unsigned char *zpUpdateScore(unsigned char *zp, unsigned int i, double score, unsigned int *newidx) {
    if (score == 0) score = 0;
    char txt[MAX_D2STRING_CHARS];
    size_t tlen;
    unsigned int need = zpTierNeeded(zpTier(zp), score, txt, &tlen);
    if (need > zpTier(zp)) zp = zpWiden(zp, need);
    /* The old score may have been the one the tier is as wide for, even
     * after widening: replacing 100000 with 0.5 sizes the text slots for
     * "100000" first. */
    const int lost = zpScoreReplaceLoses(zp, i, score, tlen);

    const unsigned int n = zpCount(zp), tier = zpTier(zp), w = zpTierWidth(tier);
    unsigned char *sc = zpScores(zp), *tags = zpTags(zp), *lens = zpLens(zp), *blob = zpMembers(zp);
    const size_t offi = zpMemberOffset(zp, i);
    const unsigned int sz = lens[i] & ZP_LEN_MASK;

    /* The member's string form, for comparisons with its new neighbours. */
    unsigned char sbuf[ZP_MEMBER_BUF], mstr[ZP_MEMBER_BUF];
    size_t mlen;
    const unsigned char *m = zpMemberString(zp, i, offi, sbuf, &mlen);
    memcpy(mstr, m, mlen);

    int left = 0, right = 0;
    if (i > 0) {
        double ps = zpDecodeScore(sc + (size_t)(i - 1) * w, tier);
        left = ps > score ||
               (ps == score && zpCompareMember(zp, i - 1, offi - zpMemberSize(zp, i - 1),
                                               mstr, mlen) > 0);
    }
    if (!left && i + 1 < n) {
        double ns = zpDecodeScore(sc + (size_t)(i + 1) * w, tier);
        right = ns < score ||
                (ns == score && zpCompareMember(zp, i + 1, offi + sz, mstr, mlen) < 0);
    }

    if (!left && !right) {
        zpEncodeScoreText(sc + (size_t)i * w, tier, score, txt, tlen);
        if (newidx) *newidx = i;
        return lost ? zpNarrowLost(zp, lost) : zp;
    }

    const unsigned char tag = tags[i], lenbyte = lens[i];
    unsigned char raw[ZP_MEMBER_BUF];
    memcpy(raw, blob + offi, sz);
    unsigned int k;
    if (right) {
        /* Members i+1 .. q-1 move down one place, the member goes to q-1. */
        unsigned int q = zpSearch(zp, i + 1, n, score, mstr, mlen);
        size_t offq = offi + zpSumLens(lens, i, q);
        k = q - 1;
        memmove(sc + (size_t)i * w, sc + (size_t)(i + 1) * w, (size_t)(k - i) * w);
        memmove(tags + i, tags + i + 1, k - i);
        memmove(lens + i, lens + i + 1, k - i);
        memmove(blob + offi, blob + offi + sz, offq - offi - sz);
        memcpy(blob + offq - sz, raw, sz);
    } else {
        /* Members q .. i-1 move up one place, the member goes to q. */
        unsigned int q = zpSearch(zp, 0, i, score, mstr, mlen);
        size_t offq = zpSumLens(lens, 0, q);
        k = q;
        memmove(sc + (size_t)(q + 1) * w, sc + (size_t)q * w, (size_t)(i - q) * w);
        memmove(tags + q + 1, tags + q, i - q);
        memmove(lens + q + 1, lens + q, i - q);
        memmove(blob + offq + sz, blob + offq, offi - offq);
        memcpy(blob + offq, raw, sz);
    }
    zpEncodeScoreText(sc + (size_t)k * w, tier, score, txt, tlen);
    tags[k] = tag;
    lens[k] = lenbyte;
    if (newidx) *newidx = k;
    return lost ? zpNarrowLost(zp, lost) : zp;
}

/* -------------------------------------------------------------------------
 * Listpack conversion
 * ---------------------------------------------------------------------- */

#define ZP_STACK_PAIRS 256

/* Members and scores gathered in order before a zpack is written in one
 * pass, by zpFromListpack() and by a zpBuilder. */
typedef struct {
    listpackEntry *members;   /* String (sval, slen) or integer (lval) form. */
    double *scores;
    char (*txt)[ZP_TEXT_MAX]; /* Text of a score no integer tier holds, */
    unsigned char *tl;        /* and its length, 0 for an integer score. */
    unsigned char *tags;
    unsigned int tier;        /* Widest tier a score needs so far. */
    size_t blob, maxintlen;   /* Member bytes, longest integer score text. */
} zpCollect;

/* Record score i, without -0.0 or NaN. */
static void zpCollectScore(zpCollect *c, unsigned int i, double s) {
    char buf[MAX_D2STRING_CHARS];
    size_t blen;
    unsigned int t = zpTierForText(s, buf, &blen);
    c->scores[i] = s;
    c->tl[i] = (unsigned char)blen;
    if (blen) {
        memcpy(c->txt[i], buf, blen);
    } else {
        size_t il = sdigits10((int64_t)s);
        if (il > c->maxintlen) c->maxintlen = il;
    }
    if (t > c->tier) c->tier = t;
}

/* Write the zpack of the 'n' members collected, or return NULL if it would
 * be too big. */
static unsigned char *zpCollectWrite(const zpCollect *c, unsigned int n) {
    unsigned int tier = c->tier;
    /* In a text tier the integer scores are text too. */
    if ((tier & ZP_TIER_TEXT) && c->maxintlen + 1 > zpTierWidth(tier))
        tier = zpTextTier(c->maxintlen);
    const unsigned int w = zpTierWidth(tier);
    const size_t nbytes = ZP_HDR_SIZE + (size_t)n * (w + 2) + c->blob;
    if (nbytes > UINT32_MAX) return NULL;
    unsigned char *zp = zmalloc(nbytes);
    zpSetBytes(zp, (uint32_t)nbytes);
    zpSetCount(zp, n);
    zp[6] = (unsigned char)tier;
    zp[7] = 0;

    unsigned char *sc = zpScores(zp), *lens = zpLens(zp), *mp = zpMembers(zp);
    if (n) memcpy(zpTags(zp), c->tags, n);
    for (unsigned int i = 0; i < n; i++) {
        lens[i] = zpWriteMember(mp, &c->members[i]);
        mp += lens[i] & ZP_LEN_MASK;
        zpEncodeScoreText(sc + (size_t)i * w, tier, c->scores[i], c->txt[i], c->tl[i]);
    }
    return zp;
}

struct zpBuilder {
    zpCollect c;
    unsigned int n, added;
};

zpBuilder *zpBuildStart(unsigned int n) {
    assert(n <= ZP_MAX_COUNT);
    /* One allocation for the builder and its arrays, widest alignment first. */
    const size_t per = sizeof(listpackEntry) + sizeof(double) + ZP_TEXT_MAX + 2;
    zpBuilder *b = zmalloc(sizeof(*b) + (size_t)n * per);
    unsigned char *p = (unsigned char *)(b + 1);
    b->c.members = (listpackEntry *)p;
    p += sizeof(listpackEntry) * (size_t)n;
    b->c.scores = (double *)p;
    p += sizeof(double) * (size_t)n;
    b->c.txt = (char (*)[ZP_TEXT_MAX])p;
    p += (size_t)ZP_TEXT_MAX * n;
    b->c.tl = p;
    b->c.tags = p + n;
    b->c.tier = 1;
    b->c.blob = b->c.maxintlen = 0;
    b->n = n;
    b->added = 0;
    return b;
}

void zpBuildAdd(zpBuilder *b, double score, const unsigned char *ele, size_t len) {
    assert(b->added < b->n);
    const unsigned int i = b->added++;
    b->c.blob += zpMemberEntry(ele, len, &b->c.members[i]);
    b->c.tags[i] = zpTagFor(ele, len);
    if (score == 0) score = 0; /* -0.0 is stored as 0, like zpInsertTag() does. */
    zpCollectScore(&b->c, i, score);
}

unsigned char *zpBuildFinish(zpBuilder *b) {
    assert(b->added == b->n);
    unsigned char *zp = zpCollectWrite(&b->c, b->n);
    assert(zp != NULL); /* 65535 members of 127 bytes are far below 4 GB. */
    zfree(b);
    return zp;
}

/* The members seen so far in a walk, chained by tag, so a repeat is looked
 * for among the members with its tag only. */
typedef struct {
    uint16_t head[256]; /* Last member seen with each tag, 0xffff if none. */
    uint16_t *next;     /* The member seen before it with the same tag. */
    uint16_t stack[ZP_STACK_PAIRS];
} zpTagChains;

static void zpTagChainsInit(zpTagChains *tc, unsigned int n) {
    memset(tc->head, 0xff, sizeof(tc->head)); /* 0xffff is no member, as n <= 65535. */
    tc->next = n > ZP_STACK_PAIRS ? zmalloc(sizeof(*tc->next) * n) : tc->stack;
}

static inline void zpTagChainsAdd(zpTagChains *tc, unsigned char tag, unsigned int i) {
    tc->next[i] = tc->head[tag];
    tc->head[tag] = (uint16_t)i;
}

static void zpTagChainsFree(zpTagChains *tc) {
    if (tc->next != tc->stack) zfree(tc->next);
}

/* Whether two members, as the listpack gave them, are the same. A canonical
 * integer is always an integer entry, so equal members have equal forms. */
static inline int zpSameEntry(const listpackEntry *a, const listpackEntry *b) {
    if (a->sval == NULL || b->sval == NULL)
        return a->sval == NULL && b->sval == NULL && a->lval == b->lval;
    return a->slen == b->slen && memcmp(a->sval, b->sval, a->slen) == 0;
}

/* Compare two members by their string form, like zzlCompareElements(). */
static int zpCompareEntries(const listpackEntry *a, const listpackEntry *b) {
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
    return memcmplen(as, al, bs, bl);
}

unsigned char *zpFromListpack(unsigned char *lp) {
    const size_t lpbytes = lpBytes(lp);
    unsigned char *p;
    unsigned long entries = 0;

    /* Every entry is validated: a listpack loaded without deep sanitization
     * may be corrupt, and must stay a listpack then, not assert here. The
     * header count sizes the walk; a listpack too long for it is counted
     * first. */
    const unsigned int hdrcount = (unsigned int)lp[4] | ((unsigned int)lp[5] << 8);
    if (hdrcount != UINT16_MAX) {
        entries = hdrcount;
    } else {
        p = lpValidateFirst(lp);
        while (p && *p != 0xFF) {
            unsigned char *q = p;
            if (!lpValidateNext(lp, &q, lpbytes)) return NULL;
            entries++;
            p = q;
        }
    }
    if (entries % 2 || entries / 2 > ZP_MAX_COUNT) return NULL;
    const unsigned int n = entries / 2;

    /* One walk over the listpack checks and collects everything: each entry
     * is validated and read in one step, and each member gets its tag and is
     * checked for a repeat (in its tag's chain) and for order as it comes.
     * The zpack is then written from these arrays. */
    listpackEntry stack_members[ZP_STACK_PAIRS];
    double stack_scores[ZP_STACK_PAIRS];
    /* The canonical text of each non-integer score: the listpack may hold
     * text an older version formatted differently, and replies copy it. */
    char stack_txt[ZP_STACK_PAIRS][ZP_TEXT_MAX];
    unsigned char stack_tl[ZP_STACK_PAIRS], stack_tags[ZP_STACK_PAIRS];
    const int heap = n > ZP_STACK_PAIRS;
    listpackEntry *members = heap ? zmalloc(sizeof(*members) * n) : stack_members;
    double *scores = heap ? zmalloc(sizeof(*scores) * n) : stack_scores;
    char (*txt)[ZP_TEXT_MAX] = heap ? zmalloc(sizeof(*txt) * n) : stack_txt;
    unsigned char *tl = heap ? zmalloc(n) : stack_tl;
    unsigned char *tagv = heap ? zmalloc(n) : stack_tags;
    zpTagChains chains;
    zpTagChainsInit(&chains, n);
    unsigned char *zp = NULL;
    zpCollect c = {members, scores, txt, tl, tagv, 1, 0, 0};

    p = lpValidateFirst(lp);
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
            if (vlen > ZP_MAX_MEMBER_LEN) goto done;
            /* A canonical integer is stored as one, like a listpack would. */
            c.blob += zpMemberEntry(vstr, vlen, &members[i]);
        } else {
            members[i].sval = NULL;
            members[i].slen = 0;
            members[i].lval = vll;
            c.blob += zpIntWidth(vll);
            ml = ll2string((char *)ibuf, sizeof(ibuf), vll);
            ms = ibuf;
        }

        /* A member may repeat with another score and still be in order. */
        const unsigned char tag = zpTagFor(ms, ml);
        tagv[i] = tag;
        for (uint16_t j = chains.head[tag]; j != 0xffff; j = chains.next[j])
            if (zpSameEntry(&members[j], &members[i])) goto done;
        zpTagChainsAdd(&chains, tag, i);

        /* The score. */
        if (p == NULL || *p == 0xFF) goto done;
        if (!lpValidateNextValue(lp, &p, lpbytes, &vstr, &vlen, &vll)) goto done;
        double s = vstr ? fast_float_strtod((char *)vstr, vlen, NULL) : (double)vll;
        if (isnan(s)) goto done;
        if (s == 0) s = 0;
        /* Strictly ordered by (score, member): a corrupt listpack stays. */
        if (i > 0 && (s < scores[i - 1] ||
                      (s == scores[i - 1] && zpCompareEntries(&members[i - 1], &members[i]) >= 0)))
            goto done;
        zpCollectScore(&c, i, s);
    }
    /* So is a count lower than the entries. zpCollectWrite() returns NULL
     * too, for a zpack that would be too big. */
    if (p == NULL || *p == 0xFF) zp = zpCollectWrite(&c, n);

done:
    if (heap) {
        zfree(members); zfree(scores); zfree(txt); zfree(tl); zfree(tagv);
    }
    zpTagChainsFree(&chains);
    return zp;
}

/* The bytes zpWriteListpack() may write for 'zp'. */
static size_t zpListpackBound(const unsigned char *zp) {
    /* A string member takes its bytes plus at most 4 (header and backlen),
     * an integer member at most LP_WRITE_INTEGER_MAX, a score at most a
     * string of ZP_TEXT_MAX bytes. */
    const size_t bloblen = zpBytes(zp) - (size_t)(zpMembers(zp) - zp);
    return LP_WRITE_START + 1 + bloblen +
           (size_t)zpCount(zp) * (LP_WRITE_INTEGER_MAX + LP_WRITE_STRING_MAX(ZP_TEXT_MAX));
}

/* Write the listpack of 'zp' into 'buf', which holds zpListpackBound()
 * bytes, without building it entry by entry. Returns its bytes. */
static size_t zpWriteListpack(const unsigned char *zp, unsigned char *buf) {
    const unsigned int n = zpCount(zp), tier = zpTier(zp), w = zpTierWidth(tier);
    const unsigned char *sc = zpScores(zp), *lens = zpLens(zp), *mp = zpMembers(zp);
    unsigned char *p = buf + LP_WRITE_START;
    for (unsigned int i = 0; i < n; i++) {
        const unsigned char l = lens[i];
        const unsigned int sz = l & ZP_LEN_MASK;
        if (l & ZP_LEN_INT) p = lpWriteIntegerEntry(p, zpLoadInt(mp, sz));
        else p = lpWriteStringEntry(p, mp, sz);
        mp += sz;
        /* A score goes out as zzlInsertAt() stores it. A text score is its
         * d2string() text, which the listpack keeps as an integer entry when
         * it reads as one; an integer tier holds what d2string() prints as an
         * integer. */
        const unsigned char *slot = sc + (size_t)i * w;
        if (tier & ZP_TIER_TEXT) p = lpWriteStringEntry(p, slot + 1, slot[0]);
        else p = lpWriteIntegerEntry(p, zpLoadInt(slot, w));
    }
    return lpWriteFinish(buf, p, 2 * (unsigned long)n);
}

unsigned char *zpToListpack(const unsigned char *zp) {
    unsigned char *lp = zmalloc(zpListpackBound(zp));
    size_t bytes = zpWriteListpack(zp, lp);
    return zrealloc(lp, bytes);
}

/* -------------------------------------------------------------------------
 * Checks shared by the RDB loader and the debug self-check
 * ---------------------------------------------------------------------- */

/* Whether 'tier' is one a zpack can have. */
static inline int zpTierValid(unsigned int tier) {
    if (tier & ZP_TIER_TEXT)
        return (tier & ~(ZP_TIER_TEXT | 0x3fu)) == 0 &&
               zpTierWidth(tier) >= 2 && zpTierWidth(tier) <= ZP_TEXT_MAX + 1;
    return tier == 1 || tier == 2 || tier == 3 || tier == 4 || tier == 6 || tier == 8;
}

/* The layout of a zpack of 'size' bytes, at least ZP_HDR_SIZE: the header
 * and the tier, every section inside the blob, integer members 1 to 8 bytes
 * wide and member sizes that fill the member area exactly. Returns NULL if
 * it is valid, else what is wrong. */
static const char *zpCheckLayout(const unsigned char *zp, size_t size) {
    if (zpBytes(zp) != size) return "bytes do not match the size";
    const unsigned int n = zpCount(zp), tier = zpTier(zp);
    if (!zpTierValid(tier)) return "bad tier";
    if (zp[7] != 0) return "flags not zero";
    const size_t fixed = ZP_HDR_SIZE + (size_t)n * (zpTierWidth(tier) + 2);
    if (fixed > size) return "sections past the end";
    const unsigned char *lens = zpLens(zp);
    for (unsigned int i = 0; i < n; i++) {
        const unsigned int iw = lens[i] & ZP_LEN_MASK;
        if ((lens[i] & ZP_LEN_INT) && (iw < 1 || iw > 8)) return "bad integer width";
    }
    if (zpSumLens(lens, 0, n) != size - fixed) return "member sizes do not add up";
    return NULL;
}

/* Whether the member with lens[] byte 'l', whose bytes are at 'p', is stored
 * the way zpMemberEntry() stores it: an integer in its smallest width, a
 * string only when it is not the canonical form of an int64. */
static inline int zpMemberCanonical(const unsigned char *p, unsigned char l) {
    const unsigned int sz = l & ZP_LEN_MASK;
    long long v;
    if (l & ZP_LEN_INT) return zpIntWidth(zpLoadInt(p, sz)) == sz;
    return !zpMemberIsInt(p, sz, &v);
}

/* Whether the 'len' bytes at 't' are the text d2string() prints for 'score',
 * which is never -0.0 in a zpack. */
static inline int zpScoreTextCanonical(const unsigned char *t, size_t len, double score) {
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
 * does in zpScoreTextCanonical(), costs a d2string() per score. */
static inline int zpScoreTextPlain(const unsigned char *t, size_t len, double score) {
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
 * zpack sorts after the one before it. Neither score is NaN. */
static inline int zpPairAfter(double pscore, const unsigned char *pm, size_t plen,
                              double score, const unsigned char *m, size_t len)
{
    return score > pscore || (score == pscore && memcmplen(pm, plen, m, len) < 0);
}

/* -------------------------------------------------------------------------
 * RDB loading
 * ---------------------------------------------------------------------- */

int zpValidateIntegrityAndSetTags(unsigned char *zp, size_t size, int deep) {
    /* The header, the tier, and the sections inside the blob. */
    if (size < ZP_HDR_SIZE || zpCheckLayout(zp, size) != NULL) return 0;
    const unsigned int n = zpCount(zp), tier = zpTier(zp), w = zpTierWidth(tier);
    const int text = (tier & ZP_TIER_TEXT) != 0;
    unsigned char *tags = zpTags(zp);
    const unsigned char *lens = zpLens(zp), *members = zpMembers(zp);

    /* The content every zpack function relies on: strictly ordered by
     * (score, member), no NaN, no repeated member. A repeat is looked for in
     * its tag's chain, as zpFromListpack() does. */
    zpTagChains chains;
    zpTagChainsInit(&chains, n);
    uint32_t stack_offs[ZP_STACK_PAIRS];
    uint32_t *offs = n > ZP_STACK_PAIRS ? zmalloc(sizeof(*offs) * n) : stack_offs;
    /* Member i's string form goes to buf[i & 1], so the previous one stays. */
    unsigned char buf[2][ZP_MEMBER_BUF];
    const unsigned char *prev = NULL;
    size_t prevlen = 0, off = 0;
    double prevscore = 0;
    int valid = 0;

    for (unsigned int i = 0; i < n; i++) {
        const unsigned char l = lens[i];
        size_t slen;
        const unsigned char *s = zpMemberString(zp, i, off, buf[i & 1], &slen);
        /* The canonical member forms zpWriteMember() writes. */
        if (deep && !zpMemberCanonical(members + off, l)) goto done;

        /* Tags depend on the hash seed, so the saved ones are not read. */
        const unsigned char tag = zpTagFor(s, slen);
        tags[i] = tag;
        for (uint16_t j = chains.head[tag]; j != 0xffff; j = chains.next[j]) {
            unsigned char jbuf[ZP_MEMBER_BUF];
            size_t jlen;
            const unsigned char *js = zpMemberString(zp, j, offs[j], jbuf, &jlen);
            if (jlen == slen && memcmp(js, s, slen) == 0) goto done;
        }
        zpTagChainsAdd(&chains, tag, i);
        offs[i] = (uint32_t)off;

        double score;
        const unsigned char *slot = zpScores(zp) + (size_t)i * w;
        if (text) {
            if (slot[0] < 1 || slot[0] > w - 1) goto done;
            /* A number and nothing else: a RESP3 reply copies the text after
             * ',' with no length, so a CR or LF in it would inject a reply.
             * The strtod() fallback skips leading whitespace, which is all at
             * or below ' ', like every control byte, hence the first byte
             * check. The text must also read back as the same score, see
             * zpScoreTextPlain(). */
            char *end;
            score = fast_float_strtod((const char *)slot + 1, slot[0], &end);
            if (isnan(score) || slot[1] <= ' ' || end != (char *)slot + 1 + slot[0])
                goto done;
            if (deep ? !zpScoreTextCanonical(slot + 1, slot[0], score)
                     : !zpScoreTextPlain(slot + 1, slot[0], score)) goto done;
        } else {
            if (tier == 8) {
                /* The integer tiers hold -2^62 to 2^62 (zpIntTier()), and
                 * widening a set to text relies on it. With 'deep', also
                 * only integers a double holds exactly, as zpack writes. */
                int64_t v = zpLoadInt(slot, 8);
                if (v < -((int64_t)1 << 62) || v > ((int64_t)1 << 62)) goto done;
                if (deep && (int64_t)(double)v != v) goto done;
            }
            score = zpDecodeScore(slot, tier);
        }
        if (i > 0 && !zpPairAfter(prevscore, prev, prevlen, score, s, slen)) goto done;
        prevscore = score;
        prev = s;
        prevlen = slen;
        off += l & ZP_LEN_MASK;
    }
    valid = 1;

done:
    zpTagChainsFree(&chains);
    if (offs != stack_offs) zfree(offs);
    return valid;
}

/* -------------------------------------------------------------------------
 * Self-check
 * ---------------------------------------------------------------------- */

int zpValidate(const unsigned char *zp, const char **err) {
#define ZP_FAIL(msg) do { if (err) *err = (msg); return 0; } while (0)
    const size_t bytes = zpBytes(zp);
    if (bytes < ZP_HDR_SIZE) ZP_FAIL("bytes below header size");
    const char *layout = zpCheckLayout(zp, bytes);
    if (layout) ZP_FAIL(layout);
    const unsigned int n = zpCount(zp), tier = zpTier(zp), w = zpTierWidth(tier);
    const int texttier = (tier & ZP_TIER_TEXT) != 0;
    const unsigned char *tags = zpTags(zp), *lens = zpLens(zp);

    size_t off = 0, prevlen = 0, maxtext = 0;
    unsigned char prevbuf[ZP_MEMBER_BUF];
    double prev = 0;
    unsigned int needint = 1;
    int anytext = 0;
    for (unsigned int i = 0; i < n; i++) {
        unsigned char l = lens[i];
        if (!zpMemberCanonical(zpMembers(zp) + off, l))
            ZP_FAIL((l & ZP_LEN_INT) ? "integer not in its smallest width"
                                     : "canonical integer stored as a string");
        unsigned char sbuf[ZP_MEMBER_BUF];
        size_t slen;
        const unsigned char *s = zpMemberString(zp, i, off, sbuf, &slen);
        if (tags[i] != zpTagFor(s, slen)) ZP_FAIL("tag mismatch");

        double sc = zpScoreAt(zp, i);
        if (texttier) {
            size_t stl = 0;
            const unsigned char *st = zpScoreText(zp, i, &stl);
            if (stl < 1 || stl + 1 > w) ZP_FAIL("bad score text length");
            if (!zpScoreTextCanonical(st, stl, sc)) ZP_FAIL("score text not canonical");
            if (stl > maxtext) maxtext = stl;
            if (!zpTextIsInt(st, stl)) anytext = 1;
            else if (zpIntTier((int64_t)sc) > needint) needint = zpIntTier((int64_t)sc);
        } else {
            int64_t v = zpLoadInt(zpScores(zp) + (size_t)i * w, w);
            if ((int64_t)sc != v) ZP_FAIL("integer score a double does not hold");
            if (zpIntTier(v) > needint) needint = zpIntTier(v);
        }
        if (isnan(sc)) ZP_FAIL("NaN score");
        if (sc == 0 && signbit(sc)) ZP_FAIL("-0.0 score");
        if (zpTierFor(sc) > tier) ZP_FAIL("score does not fit the tier");
        if (i > 0 && !zpPairAfter(prev, prevbuf, prevlen, sc, s, slen))
            ZP_FAIL("not ordered by (score, member)");
        prev = sc;
        memcpy(prevbuf, s, slen);
        prevlen = slen;
        if (zpFind(zp, s, slen, NULL) != (long)i) ZP_FAIL("member lookup mismatch");
        off += l & ZP_LEN_MASK;
    }
    /* The tier is the narrowest that holds the scores, see zpNarrowLost(). */
    unsigned int need = anytext ? zpTextTier(maxtext) : needint;
    if (need != tier) ZP_FAIL("tier wider than the scores need");
    return 1;
#undef ZP_FAIL
}

void zpVerify(const unsigned char *zp) {
    const char *err = NULL;
    if (!zpValidate(zp, &err)) {
        _serverAssert(err, __FILE__, __LINE__);
    }
}
