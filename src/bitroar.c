/*
 * Copyright (c) 2009-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#include "fmacros.h"
/* CRoaring's x64 (AVX2/AVX512) and NEON acceleration is disabled, for two
 * reasons. First, build correctness: CRoaring exposes target-specific inline
 * helpers from its public headers, so this translation unit's SIMD
 * configuration must match the one deps/Makefile uses to build libcroaring
 * (CROARING_CFLAGS defines the same two flags); mixing settings would compile
 * incompatible inline definitions on the two sides of the library boundary.
 * Second, portability: with the SIMD paths compiled out, the binary needs no
 * -march flags or CPU runtime dispatch, matching how Redis builds its own
 * bit-manipulation code. Revisit if benchmarks justify wiring CRoaring's
 * runtime dispatch into the Redis build. */
#ifndef ROARING_DISABLE_X64
#define ROARING_DISABLE_X64 1
#endif
#ifndef DISABLENEON
#define DISABLENEON 1
#endif
#include <roaring/containers/array.h>
#include <roaring/containers/bitset.h>
#include <roaring/containers/containers.h>
#include <roaring/containers/run.h>
#include <roaring/memory.h>
#include <roaring/roaring.h>
#include <roaring/roaring64.h>
#include <roaring/roaring_array.h>
/* Local Redis patch to CRoaring: exposes struct roaring64_bitmap_s and the
 * leaf encoding so memory accounting, fork-child dismissal and active defrag
 * can walk every allocation, like they do for the other core types. Must come
 * after containers.h (it needs container_t). */
#include <roaring/roaring64_internal.h>

#ifdef STRINGIFY
#undef STRINGIFY
#endif

#include "server.h"
#include "bitroar.h"
#include "lzf.h"
#include "rdb.h"

/* Reuse the established string BITOP vector kernels after bounded roaring
 * operands have been materialized. Their scalar tail remains local below. */
#ifdef HAVE_AVX2
unsigned long bitopCommandAVX(unsigned char **keys, unsigned char *res,
                              bitroarOp op, unsigned long numkeys,
                              unsigned long minlen);
#endif
#ifdef HAVE_AVX512
unsigned long bitopCommandAVX512(unsigned char **keys, unsigned char *res,
                                 bitroarOp op, unsigned long numkeys,
                                 unsigned long minlen);
#endif

/* Derived from the byte bound in bitroar.h; only this file needs the
 * bit-offset form. */
#define BITROAR_MAX_BITOFFSET (BITROAR_MAX_BYTES * 8 - 1)

/* Full allocation accounting is only needed for per-key/slot memory tracking
 * or MEMORY USAGE. New objects start unknown so default hot paths can defer
 * the O(containers) allocation walk until a caller actually needs it. */
#define BITROAR_ALLOC_SIZE_UNKNOWN SIZE_MAX

/* The last bit of a 512 MiB bitmap is UINT32_MAX. Keep the compact sorted
 * directory through that byte, including trailing zeros. Wider writes move
 * the containers into an ART once. A non-NULL r32 selects the compact form. */
#define BITROAR32_MAX_BYTES (UINT64_C(1) << 29)
typedef struct bitroar {
    uint64_t byte_len;
    size_t alloc_size;          /* Total memory, or BITROAR_ALLOC_SIZE_UNKNOWN. */
    roaring_bitmap_t *r32;
    union {
        roaring64_bitmap_t *r64; /* r32 == NULL */
        size_t pending; /* r32 != NULL */
    } u;
} bitroar;

static void bitroarArtKeyFromHigh48(uint64_t high48, art_key_chunk_t key[ART_KEY_BYTES]);

static bitroar *bitroarGetUnordered(const robj *o) {
    serverAssert(o->type == OBJ_BITMAP);
    serverAssert(o->encoding == OBJ_ENCODING_BITMAP_ROARING);
    return o->ptr;
}

/* For scattered writes, inserting at the front of a large sorted directory
 * shifts three arrays on every SETBIT. After a shift would span 2048 entries
 * (22 KiB on 64-bit), insert into a sorted suffix of the same allocation.
 * Its keys are disjoint from the sorted prefix. Keep the suffix small enough
 * to merge using less than 3 KiB of scratch space. There are no extra slots
 * or allocations and ra->size counts both ranges. */
#define BITROAR_PENDING_MAX 256
#define BITROAR_PENDING_THRESHOLD 2048

static void bitroarFlush32(bitroar *bitmap) {
    roaring_array_t *ra = &bitmap->r32->high_low_container;
    int32_t n = bitmap->u.pending, i = ra->size - n;
    serverAssert(n > 0 && n <= BITROAR_PENDING_MAX && i >= 0);
    container_t *containers[BITROAR_PENDING_MAX];
    uint16_t keys[BITROAR_PENDING_MAX];
    uint8_t types[BITROAR_PENDING_MAX];
    memcpy(containers, ra->containers + i, n * sizeof(*containers));
    memcpy(keys, ra->keys + i, n * sizeof(*keys));
    memcpy(types, ra->typecodes + i, n);

    /* Move each slice of the old directory once. The two ranges contain
     * disjoint keys, so there is no container cloning or union to do. */
    while (n > 0) {
        uint16_t key = keys[n - 1];
        int32_t pos = -binarySearch(ra->keys, i, key) - 1;
        serverAssert(pos >= 0);
        size_t count = i - pos;
        memmove(ra->containers + pos + n, ra->containers + pos, count * sizeof(*containers));
        memmove(ra->keys + pos + n, ra->keys + pos, count * sizeof(*keys));
        memmove(ra->typecodes + pos + n, ra->typecodes + pos, count);
        i = pos;
        --n;
        ra_replace_key_and_container_at_index(ra, i + n, key, containers[n], types[n]);
    }
    bitmap->u.pending = 0;
}

/* Restore CRoaring's global ordering before passing the bitmap to library
 * operations or ordered walks. Only point access and operations independent
 * of container order may use bitroarGetUnordered() directly. */
static bitroar *bitroarGet(const robj *o) {
    bitroar *bitmap = bitroarGetUnordered(o);
    if (bitmap->r32 && bitmap->u.pending) bitroarFlush32(bitmap);
    return bitmap;
}

/* As in ra_get_index, a miss encodes the insertion position as -pos-1.
 * While batching, that position is always in the sorted suffix. */
static int32_t bitroarLookup32(const bitroar *bitmap, uint16_t key) {
    const roaring_array_t *ra = &bitmap->r32->high_low_container;
    if (!bitmap->u.pending) return ra_get_index(ra, key);
    int32_t base = ra->size - bitmap->u.pending;
    int32_t i = binarySearch(ra->keys, base, key);
    if (i >= 0) return i;
    int32_t j = binarySearch(ra->keys + base, bitmap->u.pending, key);
    return j >= 0 ? base + j : j - base;
}

static bitroar *bitroarNew(uint64_t len, roaring_bitmap_t *r32, roaring64_bitmap_t *r64) {
    serverAssert((r32 != NULL) != (r64 != NULL));
    serverAssert(!r32 || len <= BITROAR32_MAX_BYTES);
    bitroar *bitmap = zmalloc(sizeof(*bitmap));
    bitmap->byte_len = len;
    bitmap->alloc_size = BITROAR_ALLOC_SIZE_UNKNOWN;
    bitmap->r32 = r32;
    if (r32) bitmap->u.pending = 0;
    else bitmap->u.r64 = r64;
    return bitmap;
}

static bitroar *bitroarEmpty(uint64_t len) {
    if (len <= BITROAR32_MAX_BYTES)
        return bitroarNew(len, roaring_bitmap_create(), NULL);
    return bitroarNew(len, NULL, roaring64_bitmap_create());
}

static bitroar *bitroarCopy(const bitroar *src) {
    if (src->r32)
        return bitroarNew(src->byte_len, roaring_bitmap_copy(src->r32), NULL);
    return bitroarNew(src->byte_len, NULL, roaring64_bitmap_copy(src->u.r64));
}

static void bitroarRelease(bitroar *bitmap) {
    if (bitmap->r32)
        roaring_bitmap_free(bitmap->r32);
    else
        roaring64_bitmap_free(bitmap->u.r64);
    zfree(bitmap);
}

static robj *bitroarObject(bitroar *bitmap) {
    robj *o = createObject(OBJ_BITMAP, bitmap);
    o->encoding = OBJ_ENCODING_BITMAP_ROARING;
    return o;
}

static void bitroarPromote(bitroar *bitmap) {
    if (bitmap->u.pending) bitroarFlush32(bitmap);
    bitmap->u.r64 = roaring64_bitmap_move_from_roaring32(bitmap->r32);
    roaring_bitmap_free(bitmap->r32); /* The move left an empty directory. */
    bitmap->r32 = NULL;
    bitmap->alloc_size = BITROAR_ALLOC_SIZE_UNKNOWN;
}

static void bitroarGrow(bitroar *bitmap, uint64_t len) {
    if (len <= bitmap->byte_len) return;
    if (bitmap->r32 && len > BITROAR32_MAX_BYTES) bitroarPromote(bitmap);
    bitmap->byte_len = len;
}

static void bitroarOptimize(bitroar *bitmap) {
    if (bitmap->r32) {
        roaring_bitmap_run_optimize(bitmap->r32);
        roaring_bitmap_shrink_to_fit(bitmap->r32);
    } else {
        roaring64_bitmap_run_optimize(bitmap->u.r64);
        roaring64_bitmap_shrink_to_fit(bitmap->u.r64);
    }
}

static void bitroarAdjustAllocSize(size_t *alloc_size, size_t old_size, size_t new_size) {
    if (*alloc_size == BITROAR_ALLOC_SIZE_UNKNOWN) return;

    if (new_size >= old_size) {
        serverAssert(SIZE_MAX - *alloc_size >= new_size - old_size);
        *alloc_size += new_size - old_size;
    } else {
        serverAssert(*alloc_size >= old_size - new_size);
        *alloc_size -= old_size - new_size;
    }
}

static void bitroarIndexContainer(roaring64_bitmap_t *roaring, uint64_t high48,
                                  uint64_t index, uint8_t typecode)
{
    art_key_chunk_t key[ART_KEY_BYTES];
    bitroarArtKeyFromHigh48(high48, key);
    art_insert(&roaring->art, key, (art_val_t)((index << 8) | typecode));
}

static void bitroarAppendContainer(bitroar *bitmap, uint64_t high48,
                                   container_t *container, uint8_t typecode)
{
    if (bitmap->r32) {
        serverAssert(high48 <= UINT16_MAX);
        ra_append(&bitmap->r32->high_low_container, (uint16_t)high48, container, typecode);
        return;
    }

    roaring64_bitmap_t *roaring = bitmap->u.r64;
    if (roaring->first_free == roaring->capacity) {
        uint64_t new_capacity;

        if (roaring->capacity == 0)
            new_capacity = 2;
        else if (roaring->capacity < 1024)
            new_capacity = roaring->capacity * 2;
        else
            new_capacity = roaring->capacity + roaring->capacity / 4;

        container_t **containers = roaring_realloc(
            roaring->containers, new_capacity * sizeof(*containers));
        serverAssert(containers != NULL);
        memset(containers + roaring->capacity, 0,
               (new_capacity - roaring->capacity) * sizeof(*containers));
        roaring->containers = containers;
        roaring->capacity = new_capacity;
    }

    uint64_t index = roaring->first_free++;
    roaring->containers[index] = container;
    bitroarIndexContainer(roaring, high48, index, typecode);
}

static unsigned char bitroarReverseByte(unsigned char value) {
    value = (unsigned char)(((value & 0xf0) >> 4) | ((value & 0x0f) << 4));
    value = (unsigned char)(((value & 0xcc) >> 2) | ((value & 0x33) << 2));
    value = (unsigned char)(((value & 0xaa) >> 1) | ((value & 0x55) << 1));
    return value;
}

static int bitroarRawChunkFitsArray(const unsigned char *buf, size_t len, int *cardinality) {
    int count = 0;

    for (size_t i = 0; i < len; i++) {
        count += __builtin_popcount(buf[i]);
        if (count > DEFAULT_MAX_SIZE) return 0;
    }
    *cardinality = count;
    return 1;
}

static container_t *bitroarRawArrayContainer(const unsigned char *buf, size_t len,
                                              int cardinality)
{
    array_container_t *array = array_container_create_given_capacity(cardinality);
    serverAssert(array != NULL);
    array->cardinality = cardinality;

    int32_t out = 0;
    for (size_t byte = 0; byte < len; byte++) {
        unsigned char value = buf[byte];
        for (int bit = 0; bit < 8; bit++) {
            if (value & (0x80 >> bit))
                array->array[out++] = (uint16_t)(byte * 8 + bit);
        }
    }
    serverAssert(out == cardinality);

    return (container_t *)array;
}

static container_t *bitroarRawBitsetContainer(const unsigned char *buf, size_t len)
{
    bitset_container_t *bitset = bitset_container_create();
    serverAssert(bitset != NULL);

    int cardinality = 0;
    size_t byte = 0;
    for (int word = 0; word < BITSET_CONTAINER_SIZE_IN_WORDS; word++) {
        uint64_t bits = 0;

        for (int lane = 0; lane < 8 && byte < len; lane++, byte++) {
            unsigned char value = buf[byte];
            cardinality += __builtin_popcount(value);
            bits |= (uint64_t)bitroarReverseByte(value) << (lane * 8);
        }
        bitset->words[word] = bits;
    }
    bitset->cardinality = cardinality;

    return (container_t *)bitset;
}

static void bitroarAppendNotChunk(bitroar *result, const container_t *source_container,
                                  uint8_t source_type, uint64_t high48, uint32_t chunk_end);

/* Build one container per 2^16-bit chunk. For BITOP NOT, complement each
 * chunk before appending it. Flipping a sorted directory in place can shift
 * all remaining entries for every full or missing chunk. */
static bitroar *bitroarFromRaw(const unsigned char *buf, size_t len, int invert) {
    bitroar *roaring = bitroarEmpty(len);
    const size_t container_bytes = BITSET_CONTAINER_SIZE_IN_WORDS * sizeof(uint64_t);
    for (size_t offset = 0; offset < len; offset += container_bytes) {
        size_t chunk_len = min(len - offset, container_bytes);
        uint64_t high48 = offset / container_bytes;
        container_t *container = NULL;
        uint8_t type = ARRAY_CONTAINER_TYPE;
        int cardinality;
        if (!bitroarRawChunkFitsArray(buf + offset, chunk_len, &cardinality)) {
            container = bitroarRawBitsetContainer(buf + offset, chunk_len);
            type = BITSET_CONTAINER_TYPE;
        } else if (cardinality) {
            container = bitroarRawArrayContainer(buf + offset, chunk_len, cardinality);
        }

        if (invert) {
            bitroarAppendNotChunk(roaring, container, type, high48, chunk_len * 8);
            if (container) container_free(container, type);
        } else if (container) {
            bitroarAppendContainer(roaring, high48, container, type);
        }
    }
    return roaring;
}

static int bitroarNormalizeAlignment(size_t *alignment) {
    size_t normalized;

    if (*alignment < sizeof(void *)) {
        *alignment = sizeof(void *);
        return C_OK;
    }
    if ((*alignment & (*alignment - 1)) == 0) return C_OK;

    normalized = sizeof(void *);
    while (normalized < *alignment) {
        if (normalized > SIZE_MAX / 2) return C_ERR;
        normalized <<= 1;
    }
    *alignment = normalized;
    return C_OK;
}

/* CRoaring only uses its aligned allocator for bitset container words (see
 * BITROAR_BITSET_WORDS_ALIGNMENT). bitroarAlignedAllocBase() maps the pointer
 * it returns back to the zmalloc allocation that holds it. */
#if defined(USE_JEMALLOC)
/* jemalloc honors the alignment itself, so the words get an exact-size
 * allocation: 8 KiB of words stay in the 8 KiB size class instead of spilling
 * into the next one, and the pointer is its own zmalloc allocation. */
static void *bitroarAlignedMalloc(size_t alignment, size_t size) {
    if (bitroarNormalizeAlignment(&alignment) != C_OK) return NULL;
    /* Unlike malloc(), mallocx() leaves a zero size undefined. */
    return zmalloc_with_flags(size ? size : 1, MALLOCX_ALIGN(alignment));
}

static void *bitroarAlignedAllocBase(void *ptr) {
    return ptr;
}
#else
/* Other allocators have no aligned zmalloc variant, so over-allocate and keep
 * a pointer to the zmalloc base just below the aligned address. */
static void *bitroarAlignedMalloc(size_t alignment, size_t size) {
    void *base;
    uintptr_t raw, aligned;
    size_t extra;

    if (bitroarNormalizeAlignment(&alignment) != C_OK) return NULL;
    if (alignment - 1 > SIZE_MAX - sizeof(void *)) return NULL;
    extra = alignment - 1 + sizeof(void *);
    if (size > SIZE_MAX - extra) return NULL;

    base = zmalloc(size + extra);
    raw = (uintptr_t)base + sizeof(void *);
    aligned = (raw + alignment - 1) & ~((uintptr_t)alignment - 1);
    ((void **)aligned)[-1] = base;
    return (void *)aligned;
}

static void *bitroarAlignedAllocBase(void *ptr) {
    if (ptr == NULL) return NULL;
    return ((void **)ptr)[-1];
}
#endif

static void bitroarAlignedFree(void *ptr) {
    if (ptr == NULL) return;
    void *base = bitroarAlignedAllocBase(ptr);
    zfree(base);
}

static size_t bitroarMallocSize(const void *ptr) {
    return ptr == NULL ? 0 : zmalloc_usable_size((void *)ptr);
}

static size_t bitroarAlignedMallocSize(void *ptr) {
    void *base = bitroarAlignedAllocBase(ptr);
    return base == NULL ? 0 : zmalloc_usable_size(base);
}

void bitroarInit(void) {
    roaring_memory_t memory_hook = {
        .malloc = zmalloc,
        .realloc = zrealloc,
        .calloc = zcalloc_num,
        .free = zfree,
        .aligned_malloc = bitroarAlignedMalloc,
        .aligned_free = bitroarAlignedFree,
    };

    roaring_init_memory_hook(memory_hook);
}

robj *bitroarCreate(void) {
    return bitroarObject(bitroarEmpty(0));
}

robj *bitroarCreateFromString(const unsigned char *buf, size_t len) {
#if SIZE_MAX > BITROAR_MAX_BYTES_RAW
    if ((uint64_t)len > BITROAR_MAX_BYTES) return NULL;
#endif
    bitroar *bitmap = bitroarFromRaw(buf, len, 0);
    bitroarOptimize(bitmap);
    return bitroarObject(bitmap);
}

/* A nonempty 32-bit bitmap in the portable 64-bit format is one bucket
 * (little-endian uint64 count = 1, uint32 high word = 0). */
static const unsigned char bitroarSingleBucket[12] = {1};

/* Rebuild a bitmap from the RoaringFormatSpec 64-bit portable format. The
 * serialized containers do not encode Redis' logical byte length because
 * trailing zero bytes contain no set bits, so the RDB payload stores it
 * separately. The portable format is little-endian on every architecture. */
robj *bitroarCreateFromPortable(const unsigned char *buf, size_t len, uint64_t byte_len) {
    if (byte_len > BITROAR_MAX_BYTES) return NULL;
#if SIZE_MAX < UINT64_MAX
    if (byte_len > (uint64_t)SIZE_MAX) return NULL;
#endif
    if (len < sizeof(uint64_t) ||
        roaring64_bitmap_portable_deserialize_size((const char *)buf, len) != len)
        return NULL;

    const char *reason = NULL;
    bitroar *bitmap;
    if (len == sizeof(uint64_t)) {
        /* The size check above guarantees a zero bucket count. */
        return bitroarObject(bitroarEmpty(byte_len));
    } else if (byte_len <= BITROAR32_MAX_BYTES && len > sizeof(bitroarSingleBucket) &&
               !memcmp(buf, bitroarSingleBucket, sizeof(bitroarSingleBucket))) {
        /* Decode the bucket directly, avoiding a temporary ART. */
        size_t header = sizeof(bitroarSingleBucket);
        roaring_bitmap_t *r = roaring_bitmap_portable_deserialize_safe(
            (const char *)buf + header, len - header);
        if (!r) return NULL;
        if (!roaring_bitmap_internal_validate(r, &reason) ||
            (!roaring_bitmap_is_empty(r) && (roaring_bitmap_maximum(r) >> 3) >= byte_len)) {
            roaring_bitmap_free(r);
            return NULL;
        }
        bitmap = bitroarNew(byte_len, r, NULL);
    } else {
        roaring64_bitmap_t *r = roaring64_bitmap_portable_deserialize_safe((const char *)buf, len);
        if (!r) return NULL;
        if (!roaring64_bitmap_internal_validate(r, &reason) ||
            (!roaring64_bitmap_is_empty(r) && (roaring64_bitmap_maximum(r) >> 3) >= byte_len)) {
            roaring64_bitmap_free(r);
            return NULL;
        }
        bitmap = bitroarNew(byte_len, NULL, r);
    }

    /* Serialized containers keep the types they had when saved, and SETBIT or
     * BITFIELD writes never compact them. Optimize here so RDB load, full sync
     * and RESTORE turn dense runs kept as BITSET containers into RUN
     * containers, then trim the spare slots that inserting the containers one
     * at a time left in the container index. Both walks visit each container
     * once, the same order of work as the deserialization above. */
    bitroarOptimize(bitmap);
    return bitroarObject(bitmap);
}

robj *bitroarDup(const robj *o) {
    return bitroarObject(bitroarCopy(bitroarGet(o)));
}

void bitroarFree(robj *o) {
    bitroarRelease(bitroarGetUnordered(o));
}

uint64_t bitroarLen(const robj *o) {
    return bitroarGetUnordered(o)->byte_len;
}

/* --- ART walk helpers ---
 *
 * CRoaring's 64-bit bitmap keeps one container per 2^16-bit chunk, indexed by
 * the chunk's high 48 bits in an ART. ART nodes are index-based (no parent or
 * child pointers), the leaf value encodes a typecode plus an index into one
 * flat container pointer array, and copy-on-write does not exist for 64-bit
 * bitmaps, so shared containers can never appear.
 *
 * art_t.nodes[] is indexed by node typecode 1..5 (leaf, node4, node16,
 * node48, node256); slot 0 belongs to the null typecode and is deliberately
 * left uninitialized by art_init_cleared(), so walks must never touch it. */
#define BITROAR_ART_MIN_NODE_TYPE 1
#define BITROAR_ART_MAX_NODE_TYPE 5
/* Keep Roaring BITOP latency competitive for small steady-state results without
 * letting skipped run compression create unbounded memory growth. */
#define BITROAR_BITOP_FAST_RESULT_MAX_BYTES (1024 * 1024)

static void bitroarArtKeyFromHigh48(uint64_t high48, art_key_chunk_t key[ART_KEY_BYTES]) {
    for (int i = 0; i < ART_KEY_BYTES; i++)
        key[i] = (art_key_chunk_t)(high48 >> (8 * (ART_KEY_BYTES - 1 - i)));
}

static uint64_t bitroarArtKeyToHigh48(const art_key_chunk_t key[ART_KEY_BYTES]) {
    uint64_t v = 0;
    for (int i = 0; i < ART_KEY_BYTES; i++) v = (v << 8) | key[i];
    return v;
}

/* Walk either directory in chunk order. Keep the address of the container
 * slot so defrag can update it without a second lookup. */
typedef struct bitroarIterator {
    const bitroar *bitmap;
    union {
        int32_t index;
        art_iterator_t art;
    } pos;
    uint64_t high;
    container_t **slot;
    uint8_t type;
} bitroarIterator;

static void bitroarIterLoad(bitroarIterator *it) {
    if (it->bitmap->r32) {
        const roaring_array_t *ra = &it->bitmap->r32->high_low_container;
        int32_t i = it->pos.index;
        if (i >= ra->size) {
            it->slot = NULL;
            return;
        }
        it->high = ra->keys[i];
        it->slot = &ra->containers[i];
        it->type = ra->typecodes[i];
    } else {
        if (!it->pos.art.value) {
            it->slot = NULL;
            return;
        }
        roaring64_leaf_t leaf = *it->pos.art.value;
        it->high = bitroarArtKeyToHigh48(it->pos.art.key);
        it->slot = &it->bitmap->u.r64->containers[roaring64_leaf_index(leaf)];
        it->type = roaring64_leaf_typecode(leaf);
    }
}

static void bitroarIterSeek(bitroarIterator *it, const bitroar *bitmap, uint64_t high) {
    it->bitmap = bitmap;
    if (bitmap->r32) {
        const roaring_array_t *ra = &bitmap->r32->high_low_container;
        int32_t i = 0;
        if (high > UINT16_MAX) i = ra->size;
        else if (high) i = ra_get_index(ra, (uint16_t)high);
        it->pos.index = i < 0 ? -i - 1 : i;
    } else if (high == 0) {
        it->pos.art = art_init_iterator(&bitmap->u.r64->art, true);
    } else {
        art_key_chunk_t key[ART_KEY_BYTES];
        bitroarArtKeyFromHigh48(high, key);
        it->pos.art = art_lower_bound(&bitmap->u.r64->art, key);
    }
    bitroarIterLoad(it);
}

static void bitroarIterNext(bitroarIterator *it) {
    if (it->bitmap->r32)
        it->pos.index++;
    else
        art_iterator_next(&it->pos.art);
    bitroarIterLoad(it);
}

static int bitroarIsFrozen(const roaring64_bitmap_t *r) {
    return r && (r->flags & ROARING_FLAG_FROZEN);
}

static size_t bitroarContainerAllocSize(const roaring64_bitmap_t *r,
                                        const container_t *container,
                                        uint8_t typecode)
{
    if (container == NULL) return 0;
    serverAssert(typecode != SHARED_CONTAINER_TYPE);

    size_t size = bitroarMallocSize(container);
    if (bitroarIsFrozen(r)) return size;

    switch (typecode) {
    case ARRAY_CONTAINER_TYPE: {
        const array_container_t *array = const_CAST_array(container);
        return size + bitroarMallocSize(array->array);
    }
    case BITSET_CONTAINER_TYPE: {
        const bitset_container_t *bitset = const_CAST_bitset(container);
        return size + bitroarAlignedMallocSize(bitset->words);
    }
    case RUN_CONTAINER_TYPE: {
        const run_container_t *run = const_CAST_run(container);
        return size + bitroarMallocSize(run->runs);
    }
    default:
        serverPanic("Unknown Roaring bitmap container type");
    }
}

static size_t bitroarTopLevelAllocSize(const bitroar *bitmap) {
    if (bitmap->r32) {
        /* The container pointers, keys and type codes share one allocation. */
        return bitroarMallocSize(bitmap->r32) +
            bitroarMallocSize(bitmap->r32->high_low_container.containers);
    }
    const roaring64_bitmap_t *r = bitmap->u.r64;
    size_t size = bitroarMallocSize(r);

    if (!bitroarIsFrozen(r)) {
        for (int i = BITROAR_ART_MIN_NODE_TYPE; i <= BITROAR_ART_MAX_NODE_TYPE; i++)
            size += bitroarMallocSize(r->art.nodes[i]);
    }
    size += bitroarMallocSize(r->containers);
    return size;
}

/* Mutating one bit or range can only change the top-level CRoaring arrays and
 * the containers whose high 48 bits fall inside that range. Keep hot
 * accounting updates proportional to the mutation instead of walking every
 * bitmap container. */
static size_t bitroarRangeAllocSize(const bitroar *bitmap, uint64_t start, uint64_t end) {
    size_t size = bitroarTopLevelAllocSize(bitmap);
    if (start >= end) return size;

    uint64_t last = (end - 1) >> 16;
    bitroarIterator it;
    bitroarIterSeek(&it, bitmap, start >> 16);
    while (it.slot && it.high <= last) {
        size += bitroarContainerAllocSize(bitmap->r32 ? NULL : bitmap->u.r64, *it.slot, it.type);
        bitroarIterNext(&it);
    }
    return size;
}

/* Whole-object refreshes walk all containers and are therefore performed only
 * when allocation data is requested. Servers with memory tracking enabled ask
 * for it while inserting an object; otherwise the first MEMORY USAGE does. */
static void bitroarRefreshAllocSize(bitroar *bitmap) {
    bitmap->alloc_size = bitroarMallocSize(bitmap) +
        bitroarRangeAllocSize(bitmap, 0, bitmap->byte_len * 8);
}

static void bitroarRefreshRangeAllocSize(bitroar *bitmap, uint64_t start,
                                         uint64_t end, size_t old_size)
{
    size_t new_size = bitroarRangeAllocSize(bitmap, start, end);
    bitroarAdjustAllocSize(&bitmap->alloc_size, old_size, new_size);
}

size_t bitroarAllocSize(const robj *o) {
    bitroar *bitmap = bitroarGetUnordered(o);

    if (bitmap->alloc_size == BITROAR_ALLOC_SIZE_UNKNOWN)
        bitroarRefreshAllocSize(bitroarGet(o));
    return bitmap->alloc_size;
}

size_t bitroarContainerCountUpTo(const robj *o, size_t limit) {
    bitroar *bitmap = bitroarGetUnordered(o);
    if (bitmap->r32) return min(limit, (size_t)bitmap->r32->high_low_container.size);
    size_t count = 0;

    art_iterator_t it = art_init_iterator((art_t *)&bitmap->u.r64->art, true);
    while (it.value != NULL && count < limit) {
        count++;
        art_iterator_next(&it);
    }
    return count;
}

size_t bitroarContainerCount(const robj *o) {
    return bitroarContainerCountUpTo(o, SIZE_MAX);
}

static void bitroarDismissContainer(container_t *container, uint8_t type) {
    if (container == NULL) return;

    switch (type) {
    case ARRAY_CONTAINER_TYPE: {
        array_container_t *array = CAST_array(container);
        dismissMemory(array->array, (size_t)array->capacity * sizeof(*array->array));
        dismissMemory(array, sizeof(*array));
        break;
    }
    case BITSET_CONTAINER_TYPE: {
        bitset_container_t *bitset = CAST_bitset(container);
        dismissMemory(bitroarAlignedAllocBase(bitset->words), 0);
        dismissMemory(bitset, sizeof(*bitset));
        break;
    }
    case RUN_CONTAINER_TYPE: {
        run_container_t *run = CAST_run(container);
        dismissMemory(run->runs, (size_t)run->capacity * sizeof(*run->runs));
        dismissMemory(run, sizeof(*run));
        break;
    }
    default:
        serverPanic("Unknown Roaring bitmap container type");
    }
}

void bitroarDismiss(robj *o, size_t size_hint) {
    bitroar *bitmap = bitroarGet(o);
    size_t count = bitroarContainerCount(o);

    /* Iterate the containers only when the average container payload is
     * likely to span whole pages, like the other complex types (see
     * dismissObject()). */
    if (count > 0 && size_hint / count >= server.page_size) {
        bitroarIterator it;
        bitroarIterSeek(&it, bitmap, 0);
        while (it.slot) {
            bitroarDismissContainer(*it.slot, it.type);
            bitroarIterNext(&it);
        }
    }

    if (bitmap->r32) {
        dismissMemory(bitmap->r32->high_low_container.containers, 0);
        dismissMemory(bitmap->r32, sizeof(*bitmap->r32));
        dismissMemory(bitmap, sizeof(*bitmap));
        return;
    }
    roaring64_bitmap_t *r = bitmap->u.r64;
    for (int i = BITROAR_ART_MIN_NODE_TYPE; i <= BITROAR_ART_MAX_NODE_TYPE; i++) {
        if (r->art.nodes[i] != NULL) dismissMemory(r->art.nodes[i], 0);
    }
    dismissMemory(r->containers, 0);
    dismissMemory(r, sizeof(*r));
    dismissMemory(bitmap, sizeof(*bitmap));
}

/* --- Active defrag support ---
 *
 * Every allocation CRoaring makes for a bitmap goes through the zmalloc-backed
 * memory hook installed in bitroarInit(), so active defrag can relocate
 * each one with activeDefragAlloc(). The walk mirrors bitroarDismiss():
 * the wrapper, the Roaring bitmap, the directory, and every container with
 * its payload buffer. The 32-bit directory has two interior pointers. The
 * 64-bit ART uses indices, so relocating its nodes needs no fixups. */

/* CRoaring requests this alignment for bitset container word buffers in the
 * portable build Redis uses (see align_size in CRoaring's
 * bitset_container_create(); the SIMD-gated 64-byte case is compiled out by
 * ROARING_DISABLE_X64). With jemalloc the words are an exact-size block in the
 * 8 KiB size class, whose regions are at least 4 KiB aligned, so relocating
 * it within that class keeps the alignment. Otherwise bitroarAlignedMalloc()
 * over-allocates by alignment - 1 + sizeof(void *), so re-deriving an aligned
 * offset inside a relocated block always fits. */
#define BITROAR_BITSET_WORDS_ALIGNMENT 32

static void *bitroarActiveDefragAlloc(bitroar *bitmap, void *ptr) {
    size_t old_size = zmalloc_usable_size(ptr);
    void *newptr = activeDefragAlloc(ptr);
    if (newptr != NULL)
        bitroarAdjustAllocSize(&bitmap->alloc_size, old_size,
                               zmalloc_usable_size(newptr));
    return newptr;
}

static bitroar *bitroarActiveDefragSelf(bitroar *bitmap) {
    size_t old_size = zmalloc_usable_size(bitmap);
    bitroar *newbitmap = activeDefragAlloc(bitmap);
    if (newbitmap != NULL)
        bitroarAdjustAllocSize(&newbitmap->alloc_size, old_size,
                               zmalloc_usable_size(newbitmap));
    return newbitmap;
}

#if defined(USE_JEMALLOC)
/* With 4 or 8 KiB pages each 8 KiB slab holds a single region, so the defrag
 * hint never moves these words; larger pages or forced defrag can. */
static void bitroarDefragBitsetWords(bitroar *bitmap, bitset_container_t *bitset) {
    uint64_t *words;

    if (bitset->words == NULL) return;
    words = bitroarActiveDefragAlloc(bitmap, bitset->words);
    if (words == NULL) return;

    /* activeDefragAlloc() drops the alignment flag but keeps the usable size,
     * and with it the size class, so the words must still be aligned. */
    serverAssert(((uintptr_t)words & (BITROAR_BITSET_WORDS_ALIGNMENT - 1)) == 0);
    bitset->words = words;
}
#else
static void bitroarDefragBitsetWords(bitroar *bitmap, bitset_container_t *bitset) {
    void *base, *newbase;
    uintptr_t aligned;
    size_t old_off, new_off;

    if (bitset->words == NULL) return;
    base = bitroarAlignedAllocBase(bitset->words);
    /* activeDefragAlloc() may free base. Capture every relationship to the old
     * allocation before calling it. */
    old_off = (size_t)((char *)bitset->words - (char *)base);
    newbase = bitroarActiveDefragAlloc(bitmap, base);
    if (newbase == NULL) return;

    /* The relocation copied the block verbatim, so the words still sit at
     * their old offset; re-derive the aligned offset for the new base address
     * and slide the words when the two differ. */
    aligned = ((uintptr_t)newbase + sizeof(void *) +
               (BITROAR_BITSET_WORDS_ALIGNMENT - 1)) &
              ~((uintptr_t)BITROAR_BITSET_WORDS_ALIGNMENT - 1);
    new_off = (size_t)(aligned - (uintptr_t)newbase);
    if (new_off != old_off)
        memmove((char *)newbase + new_off, (char *)newbase + old_off,
                sizeof(uint64_t) * BITSET_CONTAINER_SIZE_IN_WORDS);
    ((void **)aligned)[-1] = newbase;
    bitset->words = (uint64_t *)aligned;
}
#endif

/* Defrag one container; returns the moved container pointer, or NULL if the
 * container struct itself did not move (its payload may still have moved). */
static container_t *bitroarDefragContainer(container_t *container,
                                           bitroar *bitmap, uint8_t type) {
    void *new_container;

    if (container == NULL) return NULL;

    switch (type) {
    case ARRAY_CONTAINER_TYPE: {
        array_container_t *array = CAST_array(container);
        uint16_t *values;
        if ((new_container = bitroarActiveDefragAlloc(bitmap, array)) != NULL)
            array = (array_container_t *)new_container;
        if (array->array != NULL &&
            (values = bitroarActiveDefragAlloc(bitmap, array->array)) != NULL)
            array->array = values;
        return (container_t *)new_container;
    }
    case BITSET_CONTAINER_TYPE: {
        bitset_container_t *bitset = CAST_bitset(container);
        if ((new_container = bitroarActiveDefragAlloc(bitmap, bitset)) != NULL)
            bitset = (bitset_container_t *)new_container;
        bitroarDefragBitsetWords(bitmap, bitset);
        return (container_t *)new_container;
    }
    case RUN_CONTAINER_TYPE: {
        run_container_t *run = CAST_run(container);
        rle16_t *runs;
        if ((new_container = bitroarActiveDefragAlloc(bitmap, run)) != NULL)
            run = (run_container_t *)new_container;
        if (run->runs != NULL &&
            (runs = bitroarActiveDefragAlloc(bitmap, run->runs)) != NULL)
            run->runs = runs;
        return (container_t *)new_container;
    }
    default:
        serverPanic("Unknown Roaring bitmap container type");
    }
}

/* Relocate the wrapper, bitmap and directory. Container payloads are
 * handled separately so the walk can be split into incremental steps. */
static void bitroarDefragTopLevel(robj *o) {
    bitroar *bitmap = bitroarGet(o), *newbitmap;
    roaring64_bitmap_t *r, *newroaring;

    if ((newbitmap = bitroarActiveDefragSelf(bitmap)) != NULL)
        o->ptr = bitmap = newbitmap;
    if (bitmap->r32) {
        roaring_bitmap_t *moved = bitroarActiveDefragAlloc(bitmap, bitmap->r32);
        if (moved) bitmap->r32 = moved;
        roaring_array_t *ra = &bitmap->r32->high_low_container;
        if (ra->containers) {
            container_t **block = bitroarActiveDefragAlloc(bitmap, ra->containers);
            if (block) {
                /* Match CRoaring's realloc_array layout, including spare slots. */
                ra->containers = block;
                ra->keys = (uint16_t *)(block + ra->allocation_size);
                ra->typecodes = (uint8_t *)(ra->keys + ra->allocation_size);
            }
        }
        return;
    }

    if ((newroaring = bitroarActiveDefragAlloc(bitmap, bitmap->u.r64)) != NULL)
        bitmap->u.r64 = newroaring;
    r = bitmap->u.r64;

    for (int i = BITROAR_ART_MIN_NODE_TYPE; i <= BITROAR_ART_MAX_NODE_TYPE; i++) {
        void *moved;
        if (r->art.nodes[i] != NULL &&
            (moved = bitroarActiveDefragAlloc(bitmap, r->art.nodes[i])) != NULL)
            r->art.nodes[i] = moved;
    }
    if (r->containers != NULL) {
        container_t **moved = bitroarActiveDefragAlloc(bitmap, r->containers);
        if (moved != NULL) r->containers = moved;
    }
}

static unsigned long bitroarDefragStep(robj *o, unsigned long cursor, size_t limit) {
    if (cursor == 0) bitroarDefragTopLevel(o);
    bitroar *bitmap = bitroarGet(o);
    bitroarIterator it;
    bitroarIterSeek(&it, bitmap, cursor);
    while (it.slot) {
        container_t *moved = bitroarDefragContainer(*it.slot, bitmap, it.type);
        if (moved) *it.slot = moved;
        server.stat_active_defrag_scanned++;
        uint64_t high = it.high;
        bitroarIterNext(&it);
        if (--limit == 0 && it.slot) return (unsigned long)(high + 1);
    }
    return 0;
}

void bitroarDefrag(robj *o) {
    bitroarDefragStep(o, 0, SIZE_MAX);
}

/* Incremental defrag step for bitmaps queued with defragLater(): 'cursor' is
 * one plus the high 48 bits of the last container processed (so it is never 0
 * mid-walk; 0 also relocates the top-level allocations). The key-space cursor
 * survives concurrent writes: containers added or removed between steps only
 * make the walk skip or revisit a few containers, which is harmless for
 * defrag. The cursor also fits where unsigned long is 32 bits: size_t is 32
 * bits there too, and bitroarCanRepresentBit() and the loaders keep
 * byte_len <= SIZE_MAX, so every set bit is below 2^35 and every high48 key
 * below 2^19. Returns the new cursor, 0 when done. */
unsigned long bitroarDefragIncremental(robj *o, unsigned long cursor) {
    return bitroarDefragStep(o, cursor, 128);
}

uint64_t bitroarCardinality(const robj *o) {
    bitroar *bitmap = bitroarGet(o);
    if (bitmap->r32) return roaring_bitmap_get_cardinality(bitmap->r32);
    return roaring64_bitmap_get_cardinality(bitmap->u.r64);
}

uint64_t bitroarRangeCardinality(const robj *o, uint64_t start, uint64_t end) {
    bitroar *bitmap = bitroarGet(o);
    uint64_t bit_len = bitmap->byte_len * 8;

    if (start >= end || start >= bit_len) return 0;
    if (end > bit_len) end = bit_len;
    if (bitmap->r32) return roaring_bitmap_range_cardinality(bitmap->r32, start, end);
    return roaring64_bitmap_range_cardinality(bitmap->u.r64, start, end);
}

/* Keep the public visitors 64-bit, widening bounded batches for the
 * compact representation. In particular UINT32_MAX + 1 must not wrap. */
typedef struct bitroarValues {
    roaring_uint32_iterator_t narrow;
    roaring64_iterator_t *wide;
} bitroarValues;

static void bitroarValuesInit(bitroarValues *it, const bitroar *bitmap, uint64_t start) {
    if (bitmap->r32) {
        it->wide = NULL;
        roaring_iterator_init(bitmap->r32, &it->narrow);
        if (start) roaring_uint32_iterator_move_equalorlarger(&it->narrow, (uint32_t)start);
    } else {
        it->wide = roaring64_iterator_create(bitmap->u.r64);
        if (start) roaring64_iterator_move_equalorlarger(it->wide, start);
    }
}

#define BITROAR_RANGE_BATCH 128
static size_t bitroarReadRanges(bitroarValues *it, roaring64_range_closed_t *ranges) {
    if (it->wide) return roaring64_iterator_read_ranges(it->wide, ranges, BITROAR_RANGE_BATCH);
    roaring_uint32_range_closed_t batch[BITROAR_RANGE_BATCH];
    size_t count = roaring_uint32_iterator_read_ranges(&it->narrow, batch, BITROAR_RANGE_BATCH);
    for (size_t i = 0; i < count; i++) {
        ranges[i].min = batch[i].min;
        ranges[i].max = batch[i].max;
    }
    return count;
}

void bitroarVisitSetBitRanges(const robj *o,
                              bitroarRangeCallback *callback,
                              void *privdata)
{
    bitroar *bitmap = bitroarGet(o);
    bitroarValues it;
    roaring64_range_closed_t ranges[BITROAR_RANGE_BATCH];
    size_t count;

    bitroarValuesInit(&it, bitmap, 0);
    do {
        count = bitroarReadRanges(&it, ranges);
        for (size_t i = 0; i < count; i++)
            callback(ranges[i].min, ranges[i].max + 1, privdata);
    } while (count == BITROAR_RANGE_BATCH);

    if (it.wide) roaring64_iterator_free(it.wide);
}

/* Visit the set bits in the half-open bit interval [start, end), in ascending
 * offset order. The iterator seeks directly to 'start' and uses a fixed
 * buffer instead of allocating an array proportional to the result size. */
static void bitroarVisitSetBits(bitroar *bitmap, uint64_t start, uint64_t end,
                                bitroarValuesCallback *callback, void *privdata)
{
    bitroarValues it;
    bitroarValuesInit(&it, bitmap, start);
    uint64_t values[256];
    const uint32_t requested = sizeof(values) / sizeof(values[0]);
    while (1) {
        uint64_t read;
        if (it.wide) {
            read = roaring64_iterator_read(it.wide, values, requested);
        } else {
            uint32_t batch[sizeof(values) / sizeof(values[0])];
            read = roaring_uint32_iterator_read(&it.narrow, batch, requested);
            for (size_t i = 0; i < read; i++) values[i] = batch[i];
        }
        /* Drop the values at or beyond 'end' from the last batch. */
        uint64_t inrange = read;
        while (inrange != 0 && values[inrange - 1] >= end) inrange--;
        if (inrange == 0 || !callback(values, (size_t)inrange, privdata)) break;
        if (inrange < requested) break;
    }

    if (it.wide) roaring64_iterator_free(it.wide);
}

/* Pass the offsets in [start, end) to 'callback' in batches of up to 256.
 * Return 0 once the callback asks to stop. */
static int bitroarVisitInterval(uint64_t start, uint64_t end,
                                bitroarValuesCallback *callback, void *privdata)
{
    uint64_t values[256];
    const size_t requested = sizeof(values) / sizeof(values[0]);
    while (start < end) {
        size_t count = 0;
        while (count < requested && start < end) values[count++] = start++;
        if (!callback(values, count, privdata)) return 0;
    }
    return 1;
}

/* Visit the clear bits in the half-open bit interval [start, end), in
 * ascending offset order. They are the gaps between the runs of set bits, so
 * reading whole runs skips long runs of set bits at once. */
static void bitroarVisitClearBits(bitroar *bitmap, uint64_t start, uint64_t end,
                                  bitroarValuesCallback *callback, void *privdata)
{
    bitroarValues it;
    roaring64_range_closed_t ranges[BITROAR_RANGE_BATCH];
    uint64_t next = start; /* The lowest offset not visited yet. */
    size_t count;

    bitroarValuesInit(&it, bitmap, start);
    do {
        count = bitroarReadRanges(&it, ranges);
        for (size_t i = 0; i < count; i++) {
            uint64_t gap_end = ranges[i].min < end ? ranges[i].min : end;
            if (!bitroarVisitInterval(next, gap_end, callback, privdata) ||
                ranges[i].max >= end - 1)
            {
                if (it.wide) roaring64_iterator_free(it.wide);
                return;
            }
            next = ranges[i].max + 1;
        }
    } while (count == BITROAR_RANGE_BATCH);
    if (it.wide) roaring64_iterator_free(it.wide);

    bitroarVisitInterval(next, end, callback, privdata);
}

/* Visit the bits set to 'bit' (0 or 1) in the half-open bit interval
 * [start, end), in ascending offset order, passing their offsets to 'callback'
 * in batches until it returns 0. */
void bitroarVisitBits(const robj *o, int bit, uint64_t start, uint64_t end,
                      bitroarValuesCallback *callback, void *privdata)
{
    bitroar *bitmap = bitroarGet(o);
    end = min(end, bitmap->byte_len * 8);
    if (start >= end) return;

    if (bit)
        bitroarVisitSetBits(bitmap, start, end, callback, privdata);
    else
        bitroarVisitClearBits(bitmap, start, end, callback, privdata);
}

static long long bitroarFirstSetBit(bitroar *bitmap, uint64_t start, uint64_t end) {
    if (start >= end) return -1;

    bitroarIterator it;
    bitroarIterSeek(&it, bitmap, start >> 16);
    while (it.slot) {
        uint64_t high48 = it.high;
        uint64_t container_base = high48 << 16;
        uint16_t low16;

        if (container_base >= end) break;

        uint8_t typecode = it.type;
        container_t *container = *it.slot;

        if (high48 == (start >> 16)) {
            roaring_container_iterator_t container_it = {0};
            if (container_iterator_lower_bound(container, typecode,
                                               &container_it, &low16,
                                               (uint16_t)(start & 0xffff))) {
                uint64_t value = container_base + low16;
                if (value < end) return (long long)value;
            }
        } else {
            uint64_t value = container_base + container_minimum(container, typecode);
            if (value < end) return (long long)value;
        }

        bitroarIterNext(&it);
    }
    return -1;
}

/* First clear bit in [from, 1<<16) within one container, or -1 if every bit
 * from 'from' to the end of the container is set. */
static int32_t bitroarContainerFirstClearBit(const container_t *container,
                                             uint8_t type, uint32_t from)
{
    switch (type) {
    case ARRAY_CONTAINER_TYPE: {
        const array_container_t *array = const_CAST_array(container);
        int32_t lo = 0, hi = array->cardinality;
        while (lo < hi) {
            int32_t mid = (lo + hi) / 2;
            if (array->array[mid] < from) lo = mid + 1;
            else hi = mid;
        }
        uint32_t expected = from;
        for (int32_t i = lo; i < array->cardinality; i++) {
            if (array->array[i] != expected) return (int32_t)expected;
            expected++;
        }
        return expected < (1 << 16) ? (int32_t)expected : -1;
    }
    case BITSET_CONTAINER_TYPE: {
        const bitset_container_t *bitset = const_CAST_bitset(container);
        uint32_t word_idx = from >> 6;
        uint64_t word = ~bitset->words[word_idx] & (UINT64_MAX << (from & 63));
        while (1) {
            if (word) return (int32_t)(word_idx * 64 + __builtin_ctzll(word));
            if (++word_idx >= BITSET_CONTAINER_SIZE_IN_WORDS) return -1;
            word = ~bitset->words[word_idx];
        }
    }
    case RUN_CONTAINER_TYPE: {
        const run_container_t *run = const_CAST_run(container);
        uint32_t pos = from;
        for (int32_t i = 0; i < run->n_runs; i++) {
            uint32_t rstart = run->runs[i].value;
            uint32_t rend = rstart + run->runs[i].length;
            if (pos < rstart) return (int32_t)pos;
            if (pos <= rend) pos = rend + 1;
        }
        return pos < (1 << 16) ? (int32_t)pos : -1;
    }
    default:
        serverPanic("Unknown Roaring bitmap container type");
    }
}

/* Walk containers in key order looking for the first clear bit: a gap before
 * the next container is all zeroes, and within a container each type can find
 * its first absent bit directly. This stays proportional to the containers
 * spanned by set bits, never to the number of set bits, so dense runs spanning
 * billions of bits do not degrade BITPOS. */
static long long bitroarFirstClearBit(bitroar *bitmap,
                                      uint64_t start, uint64_t end,
                                      int end_given)
{
    uint64_t pos = start;

    if (start >= end) return -1;

    bitroarIterator it;
    bitroarIterSeek(&it, bitmap, pos >> 16);
    while (pos < end) {
        if (!it.slot) return (long long)pos;
        uint64_t container_base = it.high << 16;
        if (container_base > pos) return (long long)pos;

        int32_t clear = bitroarContainerFirstClearBit(
            *it.slot, it.type, (uint32_t)(pos - container_base));
        if (clear >= 0) {
            uint64_t clear_pos = container_base + (uint64_t)clear;
            if (clear_pos < end) return (long long)clear_pos;
            break;
        }

        pos = container_base + (1 << 16);
        bitroarIterNext(&it);
    }

    /* Every bit in [start, end) is set. When the caller gave no explicit end
     * the range is implicitly followed by an imaginary trailing zero. */
    return end_given ? -1 : (long long)end;
}

long long bitroarBitpos(const robj *o, int bit, uint64_t start,
                        uint64_t end, int end_given)
{
    bitroar *bitmap = bitroarGet(o);
    uint64_t bit_len = bitmap->byte_len * 8;

    if (start >= end || start >= bit_len) return -1;
    if (end > bit_len) end = bit_len;

    return bit ? bitroarFirstSetBit(bitmap, start, end) :
                 bitroarFirstClearBit(bitmap, start, end, end_given);
}

/* Whether 'bitoffset' lies inside the logical range a bitmap may hold. Writes
 * from master and AOF clients skip the proto-max-bulk-len offset check, so
 * this is the only bound they meet. Where size_t is narrower than 64 bits it
 * also keeps byte_len (the byte index plus one) within SIZE_MAX: the RDB
 * loader and bitroarCreateFromPortable() reject larger lengths, so the same
 * build could not load such a bitmap back. */
int bitroarCanRepresentBit(uint64_t bitoffset) {
    if (bitoffset > BITROAR_MAX_BITOFFSET) return 0;
#if SIZE_MAX < UINT64_MAX
    if ((bitoffset >> 3) >= (uint64_t)SIZE_MAX) return 0;
#endif
    return 1;
}

int bitroarGetBit(const robj *o, uint64_t bitoffset) {
    bitroar *bitmap = bitroarGetUnordered(o);

    if (!bitroarCanRepresentBit(bitoffset)) return 0;
    if ((bitoffset >> 3) >= bitmap->byte_len) return 0;
    if (bitmap->r32) {
        const roaring_array_t *ra = &bitmap->r32->high_low_container;
        int32_t i = bitroarLookup32(bitmap, bitoffset >> 16);
        return i >= 0 && container_contains(ra->containers[i], (uint16_t)bitoffset, ra->typecodes[i]);
    }
    return roaring64_bitmap_contains(bitmap->u.r64, bitoffset);
}

/* SETBIT needs the old bit as well as the update. Search the directory
 * once and use the container's own change indicator. In particular this
 * avoids counting all runs twice as roaring_bitmap_add_checked does.
 * Redis never enables CRoaring copy-on-write. */
static int bitroarAddBit32(bitroar *bitmap, uint32_t offset) {
    roaring_array_t *ra = &bitmap->r32->high_low_container;
    uint16_t high = offset >> 16, low = (uint16_t)offset;
    int32_t i = bitroarLookup32(bitmap, high);
    int track = bitmap->alloc_size != BITROAR_ALLOC_SIZE_UNKNOWN;

    if (i < 0) {
        size_t before = track ? bitroarTopLevelAllocSize(bitmap) : 0;
        array_container_t *a = array_container_create();
        serverAssert(a != NULL);
        array_container_append(a, low);
        int32_t pos = -i - 1;
        if (bitmap->u.pending || ra->size - pos >= BITROAR_PENDING_THRESHOLD) {
            if (!bitmap->u.pending) pos = ra->size;
            bitmap->u.pending++;
        }
        ra_insert_new_key_value_at(ra, pos, high, (container_t *)a, ARRAY_CONTAINER_TYPE);
        if (bitmap->u.pending == BITROAR_PENDING_MAX) bitroarFlush32(bitmap);
        if (track) {
            size_t after = bitroarTopLevelAllocSize(bitmap) +
                bitroarContainerAllocSize(NULL, (container_t *)a, ARRAY_CONTAINER_TYPE);
            bitroarAdjustAllocSize(&bitmap->alloc_size, before, after);
        }
        return 0;
    }

    /* Only the payload can grow in an existing chunk. Bitsets have fixed
     * storage, and a duplicate write should not dirty a page during fork. */
    container_t *c = ra->containers[i];
    uint8_t type = ra->typecodes[i];
    if (type == BITSET_CONTAINER_TYPE) {
        if (bitset_container_get(CAST_bitset(c), low)) return 1;
        bitset_container_set(CAST_bitset(c), low);
        return 0;
    }
    size_t before = track ? bitroarContainerAllocSize(NULL, c, type) : 0;
    if (type == ARRAY_CONTAINER_TYPE) {
        int added = array_container_try_add(CAST_array(c), low, DEFAULT_MAX_SIZE);
        if (added == 0) return 1;
        if (added < 0) {
            /* The array is full. Let CRoaring replace it with a bitset. */
            uint8_t newtype;
            container_t *next = container_add(c, low, type, &newtype);
            serverAssert(next != c);
            container_free(c, type);
            ra_set_container_at_index(ra, i, next, newtype);
        }
    } else {
        serverAssert(type == RUN_CONTAINER_TYPE);
        if (!run_container_add(CAST_run(c), low)) return 1;
    }
    if (track) {
        size_t after = bitroarContainerAllocSize(NULL, ra->containers[i], ra->typecodes[i]);
        bitroarAdjustAllocSize(&bitmap->alloc_size, before, after);
    }
    return 0;
}

/* Return the previous bit or C_ERR for an unrepresentable offset. */
int bitroarSetBit(robj *o, uint64_t bitoffset, int on) {
    bitroar *bitmap = bitroarGetUnordered(o);
    if (!bitroarCanRepresentBit(bitoffset)) return C_ERR;

    bitroarGrow(bitmap, (bitoffset >> 3) + 1);
    if (bitmap->r32 && on)
        return bitroarAddBit32(bitmap, (uint32_t)bitoffset);

    int oldbit = bitroarGetBit(o, bitoffset);
    if (oldbit == on) return oldbit;

    if (bitmap->r32 && bitmap->u.pending) bitroarFlush32(bitmap);
    int track_alloc_size = bitmap->alloc_size != BITROAR_ALLOC_SIZE_UNKNOWN;
    size_t old_size = 0;
    if (track_alloc_size)
        old_size = bitroarRangeAllocSize(bitmap, bitoffset, bitoffset + 1);
    if (bitmap->r32)
        roaring_bitmap_remove(bitmap->r32, (uint32_t)bitoffset);
    else if (on)
        roaring64_bitmap_add(bitmap->u.r64, bitoffset);
    else
        roaring64_bitmap_remove(bitmap->u.r64, bitoffset);
    if (track_alloc_size)
        bitroarRefreshRangeAllocSize(bitmap, bitoffset, bitoffset + 1, old_size);
    return oldbit;
}

static const container_t *bitroarFindContainer(const bitroar *bitmap,
                                                uint64_t high, uint8_t *type) {
    if (bitmap->r32) {
        const roaring_array_t *ra = &bitmap->r32->high_low_container;
        int32_t i = ra_get_index(ra, (uint16_t)high);
        if (i < 0) return NULL;
        return ra_get_container_at_index(ra, (uint16_t)i, type);
    }
    art_key_chunk_t key[ART_KEY_BYTES];
    bitroarArtKeyFromHigh48(high, key);
    roaring64_leaf_t *leaf = art_find(&bitmap->u.r64->art, key);
    if (!leaf) return NULL;
    *type = roaring64_leaf_typecode(*leaf);
    return bitmap->u.r64->containers[roaring64_leaf_index(*leaf)];
}

uint64_t bitroarGetUnsignedBitfield(const robj *o, uint64_t offset, uint64_t bits) {
    bitroar *bitmap = bitroarGet(o);
    uint64_t bit_len = bitmap->byte_len * 8;
    uint64_t last_bit;
    uint64_t value = 0;
    uint64_t cached_high48 = UINT64_MAX;
    const container_t *container = NULL;
    uint8_t typecode = 0;

    if (bits == 0) return 0;
    if (!bitroarCanRepresentBit(offset) || offset >= bit_len) return 0;
    if (offset <= UINT64_MAX - (bits - 1)) {
        last_bit = offset + bits - 1;
        if (last_bit < bit_len && (offset >> 16) == (last_bit >> 16)) {
            uint64_t high48 = offset >> 16;
            container = bitroarFindContainer(bitmap, high48, &typecode);
            if (!container) return 0;
            if (container_contains_range(container, (uint16_t)offset,
                                         (uint32_t)(uint16_t)last_bit + 1, typecode))
            {
                return bits == 64 ? UINT64_MAX : ((UINT64_C(1) << bits) - 1);
            }
            cached_high48 = high48;
        }
    }

    for (uint64_t j = 0; j < bits; j++) {
        if (offset > UINT64_MAX - j) {
            value <<= bits - j;
            break;
        }

        uint64_t bitoffset = offset + j;
        if (!bitroarCanRepresentBit(bitoffset) || bitoffset >= bit_len) {
            value <<= bits - j;
            break;
        }

        uint64_t high48 = bitoffset >> 16;
        if (high48 != cached_high48) {
            container = bitroarFindContainer(bitmap, high48, &typecode);
            cached_high48 = high48;
        }

        uint64_t bitval = container != NULL &&
            container_contains(container, (uint16_t)bitoffset, typecode);
        value = (value << 1) | bitval;
    }

    return value;
}

int bitroarSetUnsignedBitfield(robj *o, uint64_t offset, uint64_t bits, uint64_t value) {
    bitroar *bitmap = bitroarGet(o);
    union {
        uint32_t narrow[64];
        uint64_t wide[64];
    } positions_to_add;
    uint64_t positions_to_remove[64];
    size_t add_count = 0, remove_count = 0;
    size_t old_size = 0;

    if (bits == 0) return C_OK;
    if (offset > UINT64_MAX - (bits - 1)) return C_ERR;

    uint64_t last_bit = offset + bits - 1;
    if (!bitroarCanRepresentBit(last_bit)) return C_ERR;

    uint64_t byte = last_bit >> 3;
    bitroarGrow(bitmap, byte + 1);
    int track_alloc_size = bitmap->alloc_size != BITROAR_ALLOC_SIZE_UNKNOWN;

    for (uint64_t j = 0; j < bits; j++) {
        uint64_t bitoffset = offset + j;
        int bitval = (value & ((uint64_t)1 << (bits - 1 - j))) != 0;
        if (!bitval)
            positions_to_remove[remove_count++] = bitoffset;
        else if (bitmap->r32)
            positions_to_add.narrow[add_count++] = (uint32_t)bitoffset;
        else
            positions_to_add.wide[add_count++] = bitoffset;
    }

    if (track_alloc_size)
        old_size = bitroarRangeAllocSize(bitmap, offset, last_bit + 1);
    if (bitmap->r32) {
        if (add_count)
            roaring_bitmap_add_many(bitmap->r32, add_count, positions_to_add.narrow);
        for (size_t j = 0; j < remove_count; j++)
            roaring_bitmap_remove(bitmap->r32, (uint32_t)positions_to_remove[j]);
    } else {
        if (add_count)
            roaring64_bitmap_add_many(bitmap->u.r64, add_count, positions_to_add.wide);
        /* remove_many can keep stale state after deleting a container. */
        for (size_t j = 0; j < remove_count; j++)
            roaring64_bitmap_remove(bitmap->u.r64, positions_to_remove[j]);
    }
    if (track_alloc_size)
        bitroarRefreshRangeAllocSize(bitmap, offset, last_bit + 1, old_size);

    return C_OK;
}

static void bitroarMaterializeRawRange(unsigned char *raw, size_t chunk_len,
                                      uint32_t start, uint32_t end)
{
    uint32_t bit = start;

    while (bit <= end) {
        size_t byte = bit >> 3;
        if (byte >= chunk_len) break;

        if ((bit & 7) == 0 && bit + 7 <= end) {
            size_t fill = ((size_t)end - bit + 1) >> 3;
            size_t remaining = chunk_len - byte;
            if (fill > remaining) fill = remaining;
            memset(raw + byte, 0xff, fill);
            bit += (uint32_t)(fill * 8);
        } else {
            raw[byte] |= 1 << (7 - (bit & 7));
            bit++;
        }
    }
}

static void bitroarMaterializeContainer(unsigned char *raw, size_t byte_len, uint64_t high48,
                                        const container_t *container, uint8_t typecode)
{
    const size_t container_bytes = BITSET_CONTAINER_SIZE_IN_WORDS * sizeof(uint64_t);
    uint64_t byte_base = high48 * container_bytes;
    if (byte_base >= byte_len) return;

    size_t chunk_len = byte_len - (size_t)byte_base;
    if (chunk_len > container_bytes) chunk_len = container_bytes;
    unsigned char *chunk = raw + (size_t)byte_base;

    container = container_unwrap_shared(container, &typecode);
    switch (typecode) {
    case BITSET_CONTAINER_TYPE: {
        const bitset_container_t *bitset = const_CAST_bitset(container);
        size_t byte = 0;
        for (int word = 0;
             word < BITSET_CONTAINER_SIZE_IN_WORDS && byte < chunk_len;
             word++)
        {
            uint64_t bits = bitset->words[word];
            for (int lane = 0; lane < 8 && byte < chunk_len; lane++, byte++)
                chunk[byte] = bitroarReverseByte((bits >> (lane * 8)) & 0xff);
        }
        break;
    }
    case ARRAY_CONTAINER_TYPE: {
        const array_container_t *array = const_CAST_array(container);
        for (int32_t i = 0; i < array->cardinality; i++) {
            uint16_t offset = array->array[i];
            size_t byte = offset >> 3;
            if (byte >= chunk_len) break;
            chunk[byte] |= 1 << (7 - (offset & 7));
        }
        break;
    }
    case RUN_CONTAINER_TYPE: {
        const run_container_t *run = const_CAST_run(container);
        for (int32_t i = 0; i < run->n_runs; i++) {
            uint32_t start = run->runs[i].value;
            uint32_t end = start + run->runs[i].length;
            bitroarMaterializeRawRange(chunk, chunk_len, start, end);
        }
        break;
    }
    default:
        serverPanic("Unknown Roaring bitmap container type");
    }
}

static sds bitroarMaterializeRoaring(const bitroar *bitmap,
                                     size_t byte_len, int try_alloc)
{
    sds raw = try_alloc ? sdstrynewlen(NULL, byte_len) : sdsnewlen(NULL, byte_len);
    if (raw == NULL) return NULL;

    bitroarIterator it;
    bitroarIterSeek(&it, bitmap, 0);
    while (it.slot) {
        bitroarMaterializeContainer((unsigned char *)raw, byte_len, it.high, *it.slot, it.type);
        bitroarIterNext(&it);
    }
    return raw;
}

static sds bitroarMaterializeRaw(const robj *o, int proto_limited, int try_alloc) {
    bitroar *bitmap = bitroarGet(o);
    if (proto_limited &&
        bitmap->byte_len > (uint64_t)server.proto_max_bulk_len) return NULL;
    if (bitmap->byte_len > (uint64_t)SIZE_MAX) return NULL;
    return bitroarMaterializeRoaring(bitmap, (size_t)bitmap->byte_len, try_alloc);
}

/* Flatten the bitmap for DEBUG BITMAP-RAW. This is deliberately not a general
 * production serialization API: it returns NULL when the logical length
 * exceeds proto-max-bulk-len. */
sds bitroarMaterializeForDebug(const robj *o) {
    return bitroarMaterializeRaw(o, 1, 0);
}

/* Serialize the internal containers in the RoaringFormatSpec 64-bit portable
 * format. Its size is proportional to resident bitmap data rather than the
 * logical byte length, so sparse bitmaps with high offsets remain cheap to
 * persist. */
sds bitroarSerializePortable(const robj *o) {
    bitroar *bitmap = bitroarGet(o);
    if (bitmap->r32) {
        if (roaring_bitmap_is_empty(bitmap->r32)) return sdsnewlen(NULL, sizeof(uint64_t));
        size_t header = sizeof(bitroarSingleBucket);
        size_t len = roaring_bitmap_portable_size_in_bytes(bitmap->r32);
        sds payload = sdsnewlen(SDS_NOINIT, header + len);
        memcpy(payload, bitroarSingleBucket, header);
        size_t written = roaring_bitmap_portable_serialize(bitmap->r32, payload + header);
        serverAssert(written == len);
        return payload;
    }
    size_t len = roaring64_bitmap_portable_size_in_bytes(bitmap->u.r64);
    sds payload = sdsnewlen(SDS_NOINIT, len);
    size_t written = roaring64_bitmap_portable_serialize(bitmap->u.r64, payload);
    serverAssert(written == len);
    return payload;
}

/* Borrow native operands of the result width. Cache at most one temporary,
 * either an owned string conversion or a read-only view of a compact
 * operand in a wide operation. Never promote a keyspace operand. */
typedef struct bitroarOpSources {
    robj **objects;
    size_t numkeys;
    uint64_t maxlen;
    int wide;
    const robj *cached_obj;
    bitroar *cached_source;
    bitroar view;
    roaring64_bitmap_t wide_index;
} bitroarOpSources;

typedef struct bitroarRawOpSource {
    const unsigned char *raw;
    sds owned;
    size_t len;
} bitroarRawOpSource;

/* Dense mixed operands are cheaper to flatten and combine as machine words
 * than to convert every string source into a temporary Roaring bitmap. This is
 * the only non-debug raw materialization path. Keep it deliberately narrow:
 * Roaring-only and sparse workloads retain Roaring algebra, while the 1 MiB
 * result and aggregate-input caps bound all temporary raw buffers. */
static int bitroarUseMixedRawOp(robj **objects, size_t numkeys, uint64_t maxlen) {
    int has_string = 0;
    int has_roaring = 0;

    if (maxlen > BITROAR_BITOP_FAST_RESULT_MAX_BYTES) return 0;

    for (size_t i = 0; i < numkeys; i++) {
        robj *o = objects[i];
        if (o == NULL) continue;

        if (o->type == OBJ_BITMAP) {
            has_roaring = 1;
        } else {
            serverAssert(o->type == OBJ_STRING);
            has_string = 1;
        }
    }

    if (!has_string || !has_roaring) return 0;

    /* Cardinality is a full container walk, so only pay it after the cheap
     * type scan proves this is a genuinely mixed operation. Keep the sum of
     * all retained roaring buffers within the same cap as an individual result;
     * otherwise many small operands could make the temporary memory unbounded.
     * At least one set bit per logical byte is a conservative signal that
     * flattening is preferable to sparse container algebra. */
    uint64_t materialized_bytes = 0;
    for (size_t i = 0; i < numkeys; i++) {
        robj *o = objects[i];
        if (o == NULL || o->type != OBJ_BITMAP) continue;

        uint64_t logical_len = bitroarLen(o);
        if (logical_len > BITROAR_BITOP_FAST_RESULT_MAX_BYTES - materialized_bytes)
            return 0;
        materialized_bytes += logical_len;
        if (bitroarCardinality(o) < logical_len) return 0;
    }

    return 1;
}

static uint64_t bitroarRawOpLoadWord(const bitroarRawOpSource *source, size_t offset) {
    uint64_t word = 0;
    if (offset >= source->len) return 0;

    size_t copy = source->len - offset;
    if (copy > sizeof(word)) copy = sizeof(word);
    memcpy(&word, source->raw + offset, copy);
    return word;
}

static uint64_t bitroarRawOpWord(bitroarOp op,
                                 bitroarRawOpSource *sources,
                                 size_t numkeys, size_t offset)
{
    uint64_t output = bitroarRawOpLoadWord(&sources[0], offset);

    switch (op) {
    case BITOP_AND:
        for (size_t i = 1; i < numkeys; i++)
            output &= bitroarRawOpLoadWord(&sources[i], offset);
        break;
    case BITOP_OR:
        for (size_t i = 1; i < numkeys; i++)
            output |= bitroarRawOpLoadWord(&sources[i], offset);
        break;
    case BITOP_XOR:
        for (size_t i = 1; i < numkeys; i++)
            output ^= bitroarRawOpLoadWord(&sources[i], offset);
        break;
    case BITOP_NOT:
        output = ~output;
        break;
    case BITOP_DIFF:
    case BITOP_DIFF1:
    case BITOP_ANDOR: {
        uint64_t disjunction = 0;
        for (size_t i = 1; i < numkeys; i++)
            disjunction |= bitroarRawOpLoadWord(&sources[i], offset);
        if (op == BITOP_DIFF)
            output &= ~disjunction;
        else if (op == BITOP_DIFF1)
            output = ~output & disjunction;
        else
            output &= disjunction;
        break;
    }
    case BITOP_ONE: {
        uint64_t common = 0;
        for (size_t i = 1; i < numkeys; i++) {
            uint64_t word = bitroarRawOpLoadWord(&sources[i], offset);
            common |= output & word;
            output ^= word;
            output &= ~common;
        }
        break;
    }
    default:
        serverPanic("Unknown Roaring bitmap BITOP");
    }

    return output;
}

static bitroar *bitroarApplyMixedRawOp(bitroarOp op, robj **objects,
                                       size_t numkeys, size_t maxlen, int try_alloc)
{
    bitroarRawOpSource *sources = zcalloc(sizeof(*sources) * numkeys);
    unsigned char **raw_sources = zmalloc(sizeof(*raw_sources) * numkeys);
    size_t minlen = maxlen;

    for (size_t i = 0; i < numkeys; i++) {
        robj *o = objects[i];
        if (o == NULL) {
            raw_sources[i] = NULL;
            minlen = 0;
            continue;
        }

        if (o->type == OBJ_BITMAP) {
            sources[i].len = (size_t)bitroarLen(o);
            /* The mixed-path cap, rather than proto-max-bulk-len, bounds this
             * internal temporary so lowering the protocol limit cannot change
             * whether an otherwise valid Roaring BITOP succeeds. */
            sources[i].owned = bitroarMaterializeRaw(o, 0, try_alloc);
            if (sources[i].owned == NULL) {
                for (size_t j = 0; j < i; j++) sdsfree(sources[j].owned);
                zfree(raw_sources);
                zfree(sources);
                return NULL;
            }
            sources[i].raw = (unsigned char *)sources[i].owned;
        } else {
            serverAssert(o->type == OBJ_STRING);
            sources[i].len = sdslen(o->ptr);
            sources[i].raw = (unsigned char *)o->ptr;
        }
        raw_sources[i] = (unsigned char *)sources[i].raw;
        if (sources[i].len < minlen) minlen = sources[i].len;
    }

    sds raw_result = try_alloc ? sdstrynewlen(SDS_NOINIT, maxlen) :
                                 sdsnewlen(SDS_NOINIT, maxlen);
    if (raw_result == NULL) {
        for (size_t i = 0; i < numkeys; i++) sdsfree(sources[i].owned);
        zfree(raw_sources);
        zfree(sources);
        return NULL;
    }
    size_t offset = 0;
    int used_vector = 0;
#ifdef HAVE_AVX512
    if (__builtin_cpu_supports("avx512f") && minlen >= 10000 && numkeys >= 8) {
        offset = bitopCommandAVX512(raw_sources,
                                    (unsigned char *)raw_result, op,
                                    (unsigned long)numkeys,
                                    (unsigned long)minlen);
        used_vector = 1;
    }
#endif
#ifdef HAVE_AVX2
    if (!used_vector && __builtin_cpu_supports("avx2")) {
        offset = bitopCommandAVX(raw_sources, (unsigned char *)raw_result, op,
                                (unsigned long)numkeys,
                                (unsigned long)minlen);
    }
#else
    UNUSED(used_vector);
#endif
    for (; offset + sizeof(uint64_t) <= maxlen; offset += sizeof(uint64_t)) {
        uint64_t output = bitroarRawOpWord(op, sources, numkeys, offset);
        memcpy(raw_result + offset, &output, sizeof(output));
    }
    if (offset < maxlen) {
        uint64_t output = bitroarRawOpWord(op, sources, numkeys, offset);
        memcpy(raw_result + offset, &output, maxlen - offset);
    }

    bitroar *result = bitroarFromRaw((unsigned char *)raw_result, maxlen, 0);
    sdsfree(raw_result);
    for (size_t i = 0; i < numkeys; i++) sdsfree(sources[i].owned);
    zfree(raw_sources);
    zfree(sources);
    return result;
}

static int bitroarOpSourcesBorrowedWithoutRuns(const bitroarOpSources *sources) {
    for (size_t i = 0; i < sources->numkeys; i++) {
        robj *o = sources->objects[i];
        if (o == NULL) continue;
        if (o->type != OBJ_BITMAP) return 0;
        bitroarIterator it;
        bitroarIterSeek(&it, bitroarGet(o), 0);
        while (it.slot) {
            if (it.type == RUN_CONTAINER_TYPE) return 0;
            bitroarIterNext(&it);
        }
    }
    return 1;
}

static bitroar *bitroarEmptyOpResult(const bitroarOpSources *sources) {
    if (sources->wide)
        return bitroarNew(sources->maxlen, NULL, roaring64_bitmap_create());
    return bitroarEmpty(sources->maxlen);
}

/* Seed an accumulator directly from an operand in the result's width. */
static bitroar *bitroarCopyOpSource(const bitroarOpSources *sources, size_t i) {
    robj *o = sources->objects[i];
    if (!o) return bitroarEmptyOpResult(sources);
    bitroar *copy;
    if (o->type == OBJ_BITMAP) {
        copy = bitroarCopy(bitroarGet(o));
    } else {
        serverAssert(o->type == OBJ_STRING);
        copy = bitroarFromRaw((unsigned char *)o->ptr, sdslen(o->ptr), 0);
    }
    if (sources->wide && copy->r32) bitroarPromote(copy);
    copy->byte_len = sources->maxlen;
    return copy;
}

static void bitroarReleaseOpSource(bitroarOpSources *sources) {
    if (sources->cached_source == &sources->view)
        art_free(&sources->wide_index.art);
    else if (sources->cached_source)
        bitroarRelease(sources->cached_source);
    sources->cached_source = NULL;
    sources->cached_obj = NULL;
}

/* Index a compact operand for read-only use by CRoaring's 64-bit operations.
 * The view owns only the ART. The key retains the pointer array and all
 * payloads, and remains alive until the operation finishes, even for an
 * aliased destination. */
static bitroar *bitroarWideView(bitroarOpSources *sources, const bitroar *bitmap) {
    const roaring_array_t *ra = &bitmap->r32->high_low_container;
    roaring64_bitmap_t *index = &sources->wide_index;
    art_init_cleared(&index->art);
    index->containers = ra->containers;
    index->capacity = index->first_free = ra->size;
    for (int32_t i = 0; i < ra->size; i++)
        bitroarIndexContainer(index, ra->keys[i], i, ra->typecodes[i]);
    sources->view.u.r64 = index;
    sources->view.byte_len = bitmap->byte_len;
    return &sources->view;
}

/* The returned pointer is valid until the next call. */
static const bitroar *bitroarGetOpSource(bitroarOpSources *sources, size_t i) {
    robj *o = sources->objects[i];
    if (!o) return NULL;
    if (o->type == OBJ_BITMAP && (!sources->wide || !bitroarGet(o)->r32))
        return bitroarGet(o);

    if (sources->cached_obj != o) {
        bitroarReleaseOpSource(sources);
        sources->cached_source = o->type == OBJ_BITMAP ?
            bitroarWideView(sources, bitroarGet(o)) : bitroarCopyOpSource(sources, i);
        sources->cached_obj = o;
    }
    return sources->cached_source;
}

/* Return the missing-chunk allocation budget for BITOP NOT. Any value clients
 * can create under the current proto-max-bulk-len must stay complementable,
 * as its string form is, so the fixed floor is raised to the chunks such a
 * value can span. BITFIELD checks only a field's first bit against the limit,
 * so a 64-bit field can extend the logical length up to 8 bytes past it.
 * Longer values (restored, loaded or created under a larger limit) remain
 * bounded. */
uint64_t bitroarBitopNotMissingChunkLimit(void) {
    uint64_t reachable_len = (uint64_t)server.proto_max_bulk_len + 8;
    uint64_t reachable_chunks = ((reachable_len - 1) >> 13) + 1;
    return max(reachable_chunks, BITROAR_BITOP_NOT_MAX_MISSING_CHUNKS);
}

/* Return whether complementing this borrowed Roaring source stays within the
 * given missing-chunk allocation budget. Every nonempty container accounts for
 * one logical chunk that NOT does not have to create from nothing. Stop once
 * enough leaves have been seen, so rejecting a huge sparse value is
 * proportional to its resident containers rather than its logical length. */
int bitroarBitopNotWithinMissingChunkLimit(const robj *o, uint64_t max_missing) {
    bitroar *bitmap = bitroarGet(o);
    if (bitmap->byte_len == 0) return 1;

    uint64_t logical_chunks = ((bitmap->byte_len - 1) >> 13) + 1;
    if (logical_chunks <= max_missing) return 1;

    uint64_t required_present = logical_chunks - max_missing;
    if (bitmap->r32)
        return (uint64_t)bitmap->r32->high_low_container.size >= required_present;
    uint64_t present = 0;
    art_iterator_t it = art_init_iterator(&bitmap->u.r64->art, true);
    while (it.value != NULL && present < required_present) {
        present++;
        art_iterator_next(&it);
    }
    return present == required_present;
}

static uint32_t bitroarNotChunkEnd(uint64_t high48, uint64_t last_high48,
                                   uint64_t bit_len)
{
    if (high48 != last_high48) return 1U << 16;
    return (uint32_t)(bit_len - (high48 << 16));
}

/* CRoaring negates an ARRAY container by first expanding it to an 8 KiB
 * BITSET. A compact source with one ARRAY container per logical chunk would
 * retain all of those bitsets until the final run-optimization pass. Build a
 * borrowed source's complement one chunk at a time instead, using a temporary
 * RUN only when the complement's run representation is smaller than the
 * direct ARRAY or BITSET result. */
static void bitroarAppendNotChunk(bitroar *result, const container_t *source_container,
                                  uint8_t source_type, uint64_t high48, uint32_t chunk_end)
{
    container_t *complement;
    uint8_t complement_type;

    if (!source_container) {
        complement = container_range_of_ones(0, chunk_end, &complement_type);
    } else {
        if (source_type == ARRAY_CONTAINER_TYPE) {
            const array_container_t *source_array = const_CAST_array(source_container);
            serverAssert(source_array->cardinality > 0);
            serverAssert(source_array->array[source_array->cardinality - 1] < chunk_end);

            int32_t complement_cardinality = (int32_t)chunk_end - source_array->cardinality;
            int32_t complement_runs = array_container_number_of_runs(source_array) + 1;
            if (source_array->array[0] == 0) complement_runs--;
            if (source_array->array[source_array->cardinality - 1] ==
                chunk_end - 1)
                complement_runs--;
            serverAssert(complement_cardinality >= 0);
            serverAssert(complement_runs >= 0);

            int32_t direct_size = complement_cardinality <= DEFAULT_MAX_SIZE ?
                array_container_serialized_size_in_bytes(complement_cardinality) :
                    bitset_container_serialized_size_in_bytes();
            int32_t run_size = run_container_serialized_size_in_bytes(complement_runs);

            if (run_size < direct_size) {
                run_container_t *source_run = run_container_from_array(source_array);
                serverAssert(source_run != NULL);
                complement_type = (uint8_t)run_container_negation_range(
                    source_run, 0, chunk_end, &complement);
                run_container_free(source_run);
            } else {
                complement = container_not_range(source_container, source_type,
                                                 0, chunk_end,
                                                 &complement_type);
            }
        } else {
            complement = container_not_range(source_container, source_type,
                                             0, chunk_end, &complement_type);
        }
    }

    serverAssert(complement != NULL);
    if (container_nonzero_cardinality(complement, complement_type)) {
        bitroarAppendContainer(result, high48, complement, complement_type);
    } else {
        container_free(complement, complement_type);
    }
}

static bitroar *bitroarNotOpSource(const bitroar *source, uint64_t bit_len) {
    bitroar *result = bitroarEmpty(bit_len >> 3);
    if (!bit_len) return result;

    bitroarIterator it;
    bitroarIterSeek(&it, source, 0);
    uint64_t last = (bit_len - 1) >> 16;
    for (uint64_t high = 0; high <= last; high++) {
        uint32_t end = bitroarNotChunkEnd(high, last, bit_len);
        if (it.slot && it.high == high) {
            bitroarAppendNotChunk(result, *it.slot, it.type, high, end);
            bitroarIterNext(&it);
        } else {
            bitroarAppendNotChunk(result, NULL, 0, high, end);
        }
    }
    return result;
}

/* Merge into a new directory without retaining a third set of payloads
 * alongside the accumulator and a converted string. CRoaring's in-place
 * OR and XOR shift the remaining directory on each insertion/deletion,
 * which is quadratic for interleaved keys or identical XOR operands.
 * Move unmatched accumulator containers and free replaced ones as we go.
 * Redis never enables CRoaring copy-on-write. */
static void bitroarMerge32(roaring_bitmap_t *dst, const roaring_bitmap_t *src, bitroarOp op) {
    roaring_array_t *a = &dst->high_low_container;
    const roaring_array_t *b = &src->high_low_container;
    if (!b->size) return;

    roaring_array_t merged;
    serverAssert(ra_init_with_capacity(&merged, a->size + b->size));
    int32_t i = 0, j = 0;
    while (i < a->size || j < b->size) {
        if (j == b->size || (i < a->size && a->keys[i] < b->keys[j])) {
            ra_append(&merged, a->keys[i], a->containers[i], a->typecodes[i]);
            i++;
        } else if (i == a->size || b->keys[j] < a->keys[i]) {
            ra_append_copy(&merged, b, (uint16_t)j, false);
            j++;
        } else {
            uint8_t type;
            container_t *c = op == BITOP_OR ?
                container_or(a->containers[i], a->typecodes[i],
                             b->containers[j], b->typecodes[j], &type) :
                container_xor(a->containers[i], a->typecodes[i],
                              b->containers[j], b->typecodes[j], &type);
            container_free(a->containers[i], a->typecodes[i]);
            if (container_nonzero_cardinality(c, type))
                ra_append(&merged, a->keys[i], c, type);
            else
                container_free(c, type);
            i++;
            j++;
        }
    }
    ra_clear_without_containers(a);
    *a = merged;
}

static void bitroarCombine(bitroar *dst, const bitroar *src, bitroarOp op) {
    if (!src) {
        if (op == BITOP_AND) {
            if (dst->r32) roaring_bitmap_clear(dst->r32);
            else roaring64_bitmap_clear(dst->u.r64);
        }
        return;
    }

    serverAssert((dst->r32 != NULL) == (src->r32 != NULL));
    switch (op) {
    case BITOP_AND:
        if (dst->r32) roaring_bitmap_and_inplace(dst->r32, src->r32);
        else roaring64_bitmap_and_inplace(dst->u.r64, src->u.r64);
        break;
    case BITOP_OR:
    case BITOP_XOR:
        if (dst->r32) {
            bitroarMerge32(dst->r32, src->r32, op);
        } else if (op == BITOP_OR) {
            roaring64_bitmap_or_inplace(dst->u.r64, src->u.r64);
        } else {
            roaring64_bitmap_xor_inplace(dst->u.r64, src->u.r64);
        }
        break;
    case BITOP_DIFF:
        if (dst->r32) roaring_bitmap_andnot_inplace(dst->r32, src->r32);
        else roaring64_bitmap_andnot_inplace(dst->u.r64, src->u.r64);
        break;
    default:
        serverPanic("Unexpected Roaring bitmap operation");
    }
}

/* For a compact union or XOR, build the first result directly from the
 * borrowed pair so we do not make a redundant copy of the first bitmap. */
static bitroar *bitroarFold(bitroarOpSources *sources, size_t start, bitroarOp op) {
    robj **objects = sources->objects;
    bitroar *result;
    if (!sources->wide && (op == BITOP_OR || op == BITOP_XOR) &&
        start + 1 < sources->numkeys &&
        objects[start] && objects[start]->type == OBJ_BITMAP &&
        objects[start + 1] && objects[start + 1]->type == OBJ_BITMAP)
    {
        const roaring_bitmap_t *a = bitroarGet(objects[start])->r32;
        const roaring_bitmap_t *b = bitroarGet(objects[start + 1])->r32;
        roaring_bitmap_t *merged = op == BITOP_OR ? roaring_bitmap_or(a, b) :
                                                    roaring_bitmap_xor(a, b);
        result = bitroarNew(sources->maxlen, merged, NULL);
        start += 2;
    } else {
        result = bitroarCopyOpSource(sources, start++);
    }
    for (size_t i = start; i < sources->numkeys; i++) {
        /* Further intersections or subtractions cannot add bits. The
         * result already has the longest operand's logical length. */
        if ((op == BITOP_AND || op == BITOP_DIFF) &&
            (result->r32 ? roaring_bitmap_is_empty(result->r32) :
                           roaring64_bitmap_is_empty(result->u.r64)))
            break;
        bitroarCombine(result, bitroarGetOpSource(sources, i), op);
    }
    return result;
}

/* After each step, result holds bits seen exactly once and multiple holds
 * bits seen at least twice. Subtract multiple to keep later occurrences
 * from toggling a previously excluded bit back on. */
static bitroar *bitroarExactlyOneOpSources(bitroarOpSources *sources) {
    bitroar *result = bitroarCopyOpSource(sources, 0);
    bitroar *multiple = bitroarEmptyOpResult(sources);
    for (size_t i = 1; i < sources->numkeys; i++) {
        const bitroar *source = bitroarGetOpSource(sources, i);
        if (!source) continue;

        bitroar *both = result->r32 ?
            bitroarNew(sources->maxlen, roaring_bitmap_and(result->r32, source->r32), NULL) :
            bitroarNew(sources->maxlen, NULL, roaring64_bitmap_and(result->u.r64, source->u.r64));
        bitroarCombine(multiple, both, BITOP_OR);
        bitroarRelease(both);
        bitroarCombine(result, source, BITOP_XOR);
        bitroarCombine(result, multiple, BITOP_DIFF);
    }
    bitroarRelease(multiple);
    return result;
}

/* Compute a BITOP over string and Roaring bitmap sources and return the result
 * as a new Roaring bitmap object whose logical length is 'maxlen', matching the
 * string semantics where the destination length equals the longest source.
 * Sparse, large and Roaring-only operations stay entirely in Roaring space;
 * bounded dense mixed operands use the raw-word path above. With 'try_alloc'
 * set, failing to allocate that path's raw temporaries returns NULL instead
 * of aborting; otherwise this never returns NULL. */
robj *bitroarApplyOp(bitroarOp op, robj **objects, size_t numkeys, uint64_t maxlen,
                     int try_alloc)
{
    bitroarOpSources sources = {.objects = objects, .numkeys = numkeys, .maxlen = maxlen};
    bitroar *result;
    int optimize = 1;

    serverAssert(numkeys > 0);
    serverAssert(maxlen <= BITROAR_MAX_BYTES);

    if (bitroarUseMixedRawOp(objects, numkeys, maxlen)) {
        result = bitroarApplyMixedRawOp(op, objects, numkeys, (size_t)maxlen, try_alloc);
        return result ? bitroarObject(result) : NULL;
    }

    sources.wide = maxlen > BITROAR32_MAX_BYTES;
    /* The general portable reader also accepts noncanonical payloads with
     * extra empty buckets. Those can have a wide index even for short keys. */
    for (size_t i = 0; !sources.wide && i < numkeys; i++) {
        if (objects[i] && objects[i]->type == OBJ_BITMAP && !bitroarGet(objects[i])->r32)
            sources.wide = 1;
    }

    switch (op) {
    case BITOP_AND:
    case BITOP_OR:
    case BITOP_XOR:
    case BITOP_DIFF:
        if (op == BITOP_AND && maxlen <= BITROAR_BITOP_FAST_RESULT_MAX_BYTES &&
            bitroarOpSourcesBorrowedWithoutRuns(&sources))
            optimize = 0;
        result = bitroarFold(&sources, 0, op);
        break;
    case BITOP_NOT:
        if (objects[0] && objects[0]->type == OBJ_STRING) {
            result = bitroarFromRaw((unsigned char *)objects[0]->ptr, maxlen, 1);
        } else {
            result = bitroarNotOpSource(bitroarGetOpSource(&sources, 0), maxlen * 8);
        }
        break;
    case BITOP_DIFF1:
    case BITOP_ANDOR:
        result = bitroarFold(&sources, 1, BITOP_OR);
        bitroarCombine(result, bitroarGetOpSource(&sources, 0),
                       op == BITOP_DIFF1 ? BITOP_DIFF : BITOP_AND);
        break;
    case BITOP_ONE:
        result = bitroarExactlyOneOpSources(&sources);
        break;
    default:
        serverPanic("Unknown Roaring bitmap BITOP");
    }

    bitroarReleaseOpSource(&sources);
    if (optimize) bitroarOptimize(result);
    return bitroarObject(result);
}
