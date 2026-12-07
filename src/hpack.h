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

#ifndef __HPACK_H
#define __HPACK_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#include "endianconv.h"

/* Representation of an hpack as implemented in this file. The field/value
 * pairs are in the order a listpack would keep them (insertion order: a new
 * pair goes at the end, a delete closes the gap, an overwrite stays in
 * place):
 *
 *   offset  size        field
 *   0       4           u32 bytes      total bytes used
 *   4       2           u16 count      number of field/value pairs
 *   6       1           u8  flags      reserved, 0
 *   7       1           u8  reserved   0
 *   8       count       tags           top byte of each field's hash
 *   .       2 * count   lens           [f0 v0 f1 v1 ...], one byte each
 *   .       ...         data           f0 v0 f1 v1 ... back to back
 *
 * lens[k] bit 7 clear means a string of lens[k] bytes (0 to 127). lens[k] =
 * 0x80 | w means an integer stored as a w-byte signed little-endian integer
 * (w = 1..8). Only the canonical decimal form of an int64 (the string2ll()
 * rule, which is also the listpack's) is stored as an integer, so a field or
 * value has one form only. Either way an entry takes lens[k] & 0x7f bytes in
 * the data area, and the offset of pair i is the sum of lens[0..2i).
 *
 * Tags are the top byte of a hash of the field's string form (XXH3 with a
 * fixed seed, see hpack.c). The RDB format (RDB_TYPE_HASH_HPACK) is this blob
 * as it is, tags included, so the tag hash is part of the format. Loading
 * never trusts the saved tags: it checks them when it sanitizes deeply
 * (hpValidateIntegrity()) and computes them again otherwise (hpComputeTags()).
 */

/* Hpack parameters */
#define HP_HDR_SIZE 8        /* Header: bytes, count, flags, reserved. */
#define HP_MAX_LEN 127       /* Longest field or value. */
#define HP_MAX_COUNT 65535   /* Most pairs: count is a u16. */
#define HP_LEN_INT 0x80      /* lens[k] flag: integer entry. */
#define HP_LEN_MASK 0x7f     /* lens[k] bits: entry size in the data area. */
#define HP_ENTRY_BUF 128     /* Big enough for the string form of any entry. */

/* Header and section access */
static inline uint32_t hpBytes(const unsigned char *hp) {
    uint32_t v;
    memcpy(&v, hp, 4);
    return intrev32ifbe(v);
}

static inline unsigned int hpCount(const unsigned char *hp) {
    uint16_t v;
    memcpy(&v, hp + 4, 2);
    return intrev16ifbe(v);
}

static inline unsigned char *hpTags(const unsigned char *hp) {
    return (unsigned char *)hp + HP_HDR_SIZE;
}

static inline unsigned char *hpLens(const unsigned char *hp) {
    return (unsigned char *)hp + HP_HDR_SIZE + hpCount(hp);
}

static inline unsigned char *hpData(const unsigned char *hp) {
    return (unsigned char *)hp + HP_HDR_SIZE + 3 * (size_t)hpCount(hp);
}

/* Entries */

/* The w-byte signed little-endian integer at 'p'. */
static inline int64_t hpLoadInt(const unsigned char *p, unsigned int w) {
    uint64_t v = 0;
    for (unsigned int k = 0; k < w; k++) v |= (uint64_t)p[k] << (8 * k);
    unsigned int sh = 64 - 8 * w;
    return (int64_t)(v << sh) >> sh;
}

/* Bytes field i, and pair i (its field and value), take in the data area. */
static inline unsigned int hpFieldSize(const unsigned char *hp, unsigned int i) {
    return hpLens(hp)[2 * i] & HP_LEN_MASK;
}

static inline unsigned int hpPairSize(const unsigned char *hp, unsigned int i) {
    const unsigned char *lens = hpLens(hp) + 2 * (size_t)i;
    return (lens[0] & HP_LEN_MASK) + (lens[1] & HP_LEN_MASK);
}

/* Entry k (2i for field i, 2i+1 for value i), at data offset 'off', the way
 * lpGetValue() returns it: a string sets 'sval' and 'slen', an integer sets
 * 'sval' to NULL and 'lval'. */
static inline void hpGetEntry(const unsigned char *hp, unsigned int k, size_t off,
                              unsigned char **sval, unsigned int *slen, long long *lval)
{
    unsigned char l = hpLens(hp)[k];
    unsigned char *p = hpData(hp) + off;
    if (l & HP_LEN_INT) {
        *sval = NULL;
        *lval = hpLoadInt(p, l & HP_LEN_MASK);
    } else {
        *sval = p;
        *slen = l;
    }
}

/* Field i and value i of the pair at data offset 'off', as hpGetEntry()
 * returns them. */
static inline void hpGetField(const unsigned char *hp, unsigned int i, size_t off,
                              unsigned char **sval, unsigned int *slen, long long *lval)
{
    hpGetEntry(hp, 2 * i, off, sval, slen, lval);
}

static inline void hpGetValue(const unsigned char *hp, unsigned int i, size_t off,
                              unsigned char **sval, unsigned int *slen, long long *lval)
{
    hpGetEntry(hp, 2 * i + 1, off + hpFieldSize(hp, i), sval, slen, lval);
}

/* Offset of pair i in the data area: the sum of the earlier sizes. */
size_t hpPairOffset(const unsigned char *hp, unsigned int i);

/* String form of entry k at data offset 'off'. Integers are formatted into
 * 'buf', which must hold HP_ENTRY_BUF bytes. Strings point into the hpack. */
const unsigned char *hpEntryString(const unsigned char *hp, unsigned int k, size_t off,
                                   unsigned char *buf, size_t *len);

/* String forms of field i and value i of the pair at data offset 'off'. */
static inline const unsigned char *hpFieldString(const unsigned char *hp, unsigned int i,
                                                 size_t off, unsigned char *buf, size_t *len)
{
    return hpEntryString(hp, 2 * i, off, buf, len);
}

static inline const unsigned char *hpValueString(const unsigned char *hp, unsigned int i,
                                                 size_t off, unsigned char *buf, size_t *len)
{
    return hpEntryString(hp, 2 * i + 1, off + hpFieldSize(hp, i), buf, len);
}

/* A pair while walking the hpack. 'off' is the data offset of field 'idx';
 * value 'idx' follows it. */
typedef struct {
    unsigned int idx;
    size_t off;
} hpPos;

static inline void hpPosNext(const unsigned char *hp, hpPos *pos) {
    pos->off += hpPairSize(hp, pos->idx);
    pos->idx++;
}

/* API */
unsigned char *hpNew(void);
void hpFree(unsigned char *hp);
unsigned char *hpDup(const unsigned char *hp);

/* Index of field 'f' or -1. Sets *off, if not NULL, to the pair's offset. */
long hpFind(const unsigned char *hp, const unsigned char *f, size_t len, size_t *off);

/* The lookup of a caller that appends the field when it is missing: also
 * sets *tag, so the field is hashed once for both. */
long hpFindForSet(const unsigned char *hp, const unsigned char *f, size_t len,
                  size_t *off, unsigned char *tag);

/* Append the pair (f, v) for a field that is not in the hash. Both must be
 * at most HP_MAX_LEN bytes, and there must be fewer than HP_MAX_COUNT pairs.
 * 'tag' is the one hpFindForSet() set for f. Neither may point into the
 * hpack. */
unsigned char *hpAppend(unsigned char *hp, const unsigned char *f, size_t flen,
                        const unsigned char *v, size_t vlen, unsigned char tag);

/* Replace value i (the pair at offset 'off') with 'v', or with integer 'lv'.
 * In place when the new value takes the same bytes. 'v' must not point into
 * the hpack. */
unsigned char *hpReplaceValue(unsigned char *hp, unsigned int i, size_t off,
                              const unsigned char *v, size_t vlen);
unsigned char *hpReplaceValueInt(unsigned char *hp, unsigned int i, size_t off, long long lv);

/* Delete pair i, at offset 'off'. */
unsigned char *hpDeleteAt(unsigned char *hp, unsigned int i, size_t off);

/* Build an hpack in one pass from up to 'n' pairs. A field given again keeps
 * its first position and takes the last value, as HSET does. The bytes passed
 * to hpBuildAdd() must stay valid until hpBuildFinish(), which frees the
 * builder and returns the hpack. */
typedef struct hpBuilder hpBuilder;
hpBuilder *hpBuildStart(unsigned int n);
void hpBuildAdd(hpBuilder *b, const unsigned char *f, size_t flen,
                const unsigned char *v, size_t vlen);
unsigned int hpBuildCount(const hpBuilder *b);
unsigned char *hpBuildFinish(hpBuilder *b);

/* Conversion from a listpack holding (field, value) pairs. On success the
 * listpack is consumed: the hpack is written into its allocation, resized,
 * and returned in its place. Returns NULL, leaving the listpack alone, when
 * the pairs repeat a field, hold a field or value over HP_MAX_LEN bytes, or
 * are too many, and when an entry or the header count is corrupt. */
unsigned char *hpFromListpackTake(unsigned char *lp);

/* hpFromListpackTake() of a hash listpack of 'size' bytes read from an RDB
 * file or a RESTORE payload without deep sanitization: it first checks the
 * header as lpValidateIntegrity() does then. Returns NULL, leaving the
 * listpack alone, if that check fails, if the listpack is empty or holds
 * more than 'max_pairs' pairs, and when hpFromListpackTake() does. */
unsigned char *hpFromListpackLoad(unsigned char *lp, size_t size, size_t max_pairs);

/* Conversion to a listpack: the pairs keep their order and bytes. */
unsigned char *hpToListpack(const unsigned char *hp);

/* Validate an hpack of 'size' bytes read from an RDB file or a RESTORE
 * payload. Always checked, because every access relies on it: the header,
 * every section and entry inside the blob, and the entry sizes adding up to
 * the data area. With 'deep', also the canonical forms the hpack writes
 * (integers in their smallest width and never as strings), every tag, and no
 * repeated field, in time linear in the pairs whatever tags the payload
 * gives its fields. Without 'deep' the entries are trusted, as a listpack's
 * shallow check trusts its entries, and the caller computes the tags again
 * with hpComputeTags(): a wrong tag would hide its field from lookups, and
 * an HSET of that field would add it a second time. A repeated field in the
 * payload itself is counted twice, and converting such a hash to a hashtable
 * panics, as it does for a listpack with a repeated field. Returns 1 if
 * valid, else 0. */
int hpValidateIntegrity(const unsigned char *hp, size_t size, int deep);

/* Compute every field's tag again, in place, for an hpack whose layout
 * hpValidateIntegrity() accepted. */
void hpComputeTags(unsigned char *hp);

/* Debug self-check: asserts that the hpack is valid. */
void hpVerify(const unsigned char *hp);

#endif
