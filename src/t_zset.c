/* t_zset.c -- zset data type implementation.
 *
 * Copyright (c) 2009-Present, Redis Ltd.
 * All rights reserved.
 *
 * Copyright (c) 2024-present, Valkey contributors.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 *
 * Portions of this file are available under BSD3 terms; see REDISCONTRIBUTIONS for more information.
 */

/*-----------------------------------------------------------------------------
 * Sorted set API
 *----------------------------------------------------------------------------*/

/* Large ZSETs use the packed B+ tree and compact member hash index
 * implemented in zset_btree.c. The skiplist below is only used as a
 * temporary structure by ZUNION/ZINTER/ZDIFF and their STORE variants:
 * a SKIPLIST-encoded zset is never stored in the keyspace.
 *
 * The skiplist holds every element in both a hash table and a skiplist. The
 * hash table finds a member directly, while the skiplist keeps score order.
 *
 * Note that the SDS string representing the element is the same in both
 * the hash table and skiplist in order to save memory. What we do in order
 * to manage the shared SDS string more easily is to free the SDS string
 * only in zslFreeNode(). The dictionary has no value free method set.
 * So we should always remove an element from the dictionary, and later from
 * the skiplist.
 *
 * This skiplist implementation is almost a C translation of the original
 * algorithm described by William Pugh in "Skip Lists: A Probabilistic
 * Alternative to Balanced Trees", modified in three ways:
 * a) this implementation allows for repeated scores.
 * b) the comparison is not just by key (our 'score') but by satellite data.
 * c) there is a back pointer, so it's a doubly linked list with the back
 * pointers being only at "level 1". This allows to traverse the list
 * from tail to head, useful for ZREVRANGE. */
#include "fast_float_strtod.h"
#include "server.h"
#include "zset_btree.h"
#include "hashpack.h"
#include "intset.h"  /* Compact integer set structure */
#include <math.h>

#define ZSL_OFFSET_MAX_ELE  UINT16_MAX
#define ZSL_OFFSET_NO_ELE   UINT16_MAX

const void *zslGetNodeElementForDict(const void *node);

/* dictType for zset's dict (maps sds to zskiplistNode*) */
dictType zsetDictType = {
    dictSdsHash,        /* hash function */
    NULL,               /* key dup */
    NULL,               /* val dup */
    dictSdsKeyCompare,  /* compares embedded sds by keyFromStoredKey */
    NULL,               /* key destructor - skiplist owns the node memory */
    NULL,               /* val destructor */
    NULL,               /* allow to expand */
    .no_value = 1,      /* no values stored (only nodes) */
    .keyFromStoredKey = zslGetNodeElementForDict,  /* extract embedded sds from node */
};

/*-----------------------------------------------------------------------------
 * Skiplist implementation of the low level API
 *----------------------------------------------------------------------------*/

int zslLexValueGteMin(sds value, zlexrangespec *spec);
int zslLexValueLteMax(sds value, zlexrangespec *spec);
static zskiplistNode *zslGetElementByRankFromNode(zskiplistNode *start_node, int start_level, unsigned long rank);

static inline unsigned long zslGetNodeSpanAtLevel(zskiplistNode *x, int level) {
    /* At level 0, span stores node level instead of distance, so return the actual span value:
     * 1 for all nodes except the last node (which has span 0). */
    if (level > 0) return x->level[level].span;
    /* For level 0, if regular node, span is 1. If tail node, span is 0. */
    return x->level[0].forward ? 1 : 0;
}

static inline void zslSetNodeSpanAtLevel(zskiplistNode *x, int level, unsigned long span) {
    /* Skip level 0 since it stores node level, not span. */
    if (level > 0)
        x->level[level].span = span;
}

static inline void zslIncrNodeSpanAtLevel(zskiplistNode *x, int level, unsigned long incr) {
    /* Skip level 0 since it stores node level, not span. */
    if (level > 0)
        x->level[level].span += incr;
}

static inline void zslDecrNodeSpanAtLevel(zskiplistNode *x, int level, unsigned long decr) {
    /* Skip level 0 since it stores node level, not span. */
    if (level > 0)
        x->level[level].span -= decr;
}

/* Get zskiplistNodeInfo from node (stored in level[0].span). */
static_assert(sizeof(zskiplistNodeInfo) <= sizeof(((zskiplistNode *)0)->level[0].span), "Must fit in level[0].span");
static inline zskiplistNodeInfo *zslGetNodeInfo(const zskiplistNode *node) {
    return (zskiplistNodeInfo *)&node->level[0].span;
}

/* Set zskiplistNodeInfo in node (stored in level[0].span) */
static inline void zslSetNodeInfo(zskiplistNode *node, uint8_t levels, uint16_t sdsoffset) {
    union {
        zskiplistNodeInfo info;
        unsigned long span;
    } u = { .info = { .levels = levels, .sdsoffset = sdsoffset } };
    node->level[0].span = u.span;
}

/* Compare {score, ele} with node. Returns: 1=bigger 0=equal -1=smaller
 *
 * Ordering is by score first, then lexicographically by element.
 * NULL is treated as +infinity (comes after any real node). */
int zslCompareWithNode(double score, sds ele, const zskiplistNode *n) {
    if (/*score < */ n == NULL) return -1; /* NULL is +infinity, comes after any real node */
    if (score < n->score) return -1;
    if (score > n->score) return 1;
    /* Scores are equal, compare elements lexicographically */
    return sdscmp(ele, zslGetNodeElement(n));
}

/* Get embedded sds from node. Uses the stored offset to directly access the sds data */
sds zslGetNodeElement(const zskiplistNode *node) {
    zskiplistNodeInfo *info = zslGetNodeInfo(node);
    debugServerAssert(info->sdsoffset != ZSL_OFFSET_NO_ELE);
    return (char*)node + info->sdsoffset;
}

/* Wrapper for dict getKeyId callback - extracts sds from node pointer.
 * This allows the dict to store zskiplistNode* but look them up using sds. */
const void *zslGetNodeElementForDict(const void *node) {
    return zslGetNodeElement((zskiplistNode*)node);
}

/* Create a skiplist header node with ZSKIPLIST_MAXLEVEL levels */
static zskiplistNode *zslCreateHeaderNode(zskiplist *zsl) {
    size_t usable;
    zskiplistNode *zn = zmalloc_usable(sizeof(*zn) + ZSKIPLIST_MAXLEVEL * sizeof(struct zskiplistLevel), &usable);

    /* Initialize all fields */
    zn->score = 0;
    zn->backward = NULL;

    /* Initialize all level pointers and spans */
    for (int j = 0; j < ZSKIPLIST_MAXLEVEL; j++) {
        zn->level[j].forward = NULL;
        zn->level[j].span = 0;  /* Will be overwritten for level[0] below */
    }

    /* Use ZSL_OFFSET_NO_ELE as sentinel to indicate no embedded sds (header node) */
    zslSetNodeInfo(zn, ZSKIPLIST_MAXLEVEL, ZSL_OFFSET_NO_ELE);

    /* Track allocation size */
    zsl->alloc_size += usable;

    return zn;
}

/* Create a skiplist node with the specified number of levels.
 * The SDS string 'ele' is COPIED into an embedded sds within the node allocation.
 * This creates a single allocation containing: node + level[] + embedded sds.
 * The caller is responsible for freeing 'ele' if it's no longer needed. */
static zskiplistNode *zslCreateNode(zskiplist *zsl, int level, double score, sds ele) {
    size_t usable;
    size_t ele_len = sdslen(ele);
    char sds_type = sdsReqType(ele_len);
    size_t sds_hdr_len = sdsHdrSize(sds_type);

    /* Calculate total size: node fixed part + level[] + sds buffer space */
    size_t node_size = sizeof(zskiplistNode) + level * sizeof(struct zskiplistLevel);
    size_t sds_buf_size = sds_hdr_len + ele_len + 1;  /* header + data + null terminator */
    size_t total_size = node_size + sds_buf_size;

    /* Allocate single block for everything */
    zskiplistNode *zn = zmalloc_usable(total_size, &usable);

    /* Initialize node fields */
    zn->score = score;
    zn->backward = NULL;

    /* Calculate offset from node start to sds data (after sds header) */
    size_t sds_offset = node_size + sds_hdr_len;
    debugServerAssert(sds_offset < ZSL_OFFSET_MAX_ELE);

    /* Initialize embedded sds using sdsnewplacement */
    char *sds_buf = (char*)zn + node_size;
    sds embedded_sds = sdsnewplacement(sds_buf, sds_buf_size, sds_type, ele, ele_len);

    /* Store node info in level[0].span */
    zslSetNodeInfo(zn, level, sds_offset);

    /* Verify that embedded_sds matches our calculated offset */
    serverAssert(embedded_sds == (sds)((char*)zn + sds_offset));

    /* Update allocation size tracking */
    zsl->alloc_size += usable;

    return zn;
}

/* Create a new skiplist. */
zskiplist *zslCreate(void) {
    zskiplist *zsl;
    size_t zsl_size;

    zsl = zmalloc_usable(sizeof(*zsl), &zsl_size);
    zsl->level = 1;
    zsl->length = 0;
    zsl->alloc_size = zsl_size;
    zsl->header = zslCreateHeaderNode(zsl);
    zsl->header->backward = NULL;
    zsl->tail = NULL;
    return zsl;
}

/* Free the specified skiplist node. The embedded SDS is freed as part of
 * the single allocation (node + level[] + embedded sds). */
static void zslFreeNode(zskiplist *zsl, zskiplistNode *node) {
    size_t usable;
    /* No separate sdsfree() needed - embedded sds is part of node allocation */
    zfree_usable(node, &usable);
    zsl->alloc_size -= usable;
}

/* Free a whole skiplist. */
void zslFree(zskiplist *zsl) {
    zskiplistNode *node = zsl->header->level[0].forward, *next;
    size_t usable;

    zfree_usable(zsl->header, &usable);
    zsl->alloc_size -= usable;
    while(node) {
        next = node->level[0].forward;
        zslFreeNode(zsl, node);
        node = next;
    }
    debugServerAssert(zsl->alloc_size == zmalloc_usable_size(zsl));
    zfree(zsl);
}

/* Return cached total memory used (in bytes) */
size_t zslAllocSize(const zskiplist *zsl) { return zsl->alloc_size; }

/* Returns a random level for the new skiplist node we are going to create.
 * The return value of this function is between 1 and ZSKIPLIST_MAXLEVEL
 * (both inclusive), with a powerlaw-alike distribution where higher
 * levels are less likely to be returned. */
static int zslRandomLevel(void) {
    static const int threshold = ZSKIPLIST_P*RAND_MAX;
    int level = 1;
    while (random() < threshold)
        level += 1;
    return (level<ZSKIPLIST_MAXLEVEL) ? level : ZSKIPLIST_MAXLEVEL;
}

/* Insert an already-created node, with its score, element set into the skiplist 
 * at the correct position. Updates all forward/backward pointers and spans.
 * The node's level must already be set via zslSetNodeInfo(). */
static void zslInsertNode(zskiplist *zsl, zskiplistNode *node) {
    zskiplistNode *update[ZSKIPLIST_MAXLEVEL];  /* Nodes that will point to the new node at each level */
    unsigned long rank[ZSKIPLIST_MAXLEVEL];     /* Rank (0-based) at each level during traversal */
    zskiplistNode *x;
    int i, level;
    double score = node->score;
    sds ele = zslGetNodeElement(node);
    level = zslGetNodeInfo(node)->levels;
    serverAssert(!isnan(score));

    /* Find the position where this node should be inserted */
    x = zsl->header;
    for (i = zsl->level-1; i >= 0; i--) {
        /* store rank that is crossed to reach the insert position */
        rank[i] = i == (zsl->level-1) ? 0 : rank[i+1];
        while (zslCompareWithNode(score, ele, x->level[i].forward) > 0) {
            rank[i] += zslGetNodeSpanAtLevel(x, i);
            x = x->level[i].forward;
        }
        update[i] = x;
    }

    /* Update skiplist level if needed */
    if (level > zsl->level) {
        for (i = zsl->level; i < level; i++) {
            rank[i] = 0;
            update[i] = zsl->header;
            zslSetNodeSpanAtLevel(update[i], i, zsl->length);
        }
        zsl->level = level;
        zslGetNodeInfo(zsl->header)->levels = level;
    }

    /* Insert the node at the found position */
    for (i = 0; i < level; i++) {
        node->level[i].forward = update[i]->level[i].forward;
        update[i]->level[i].forward = node;

        /* update span covered by update[i] as node is inserted here */
        zslSetNodeSpanAtLevel(node, i, zslGetNodeSpanAtLevel(update[i], i) - (rank[0] - rank[i]));
        zslSetNodeSpanAtLevel(update[i], i, (rank[0] - rank[i]) + 1);
    }

    /* increment span for untouched levels */
    for (i = level; i < zsl->level; i++) {
        zslIncrNodeSpanAtLevel(update[i], i, 1);
    }

    /* Update backward pointers */
    node->backward = (update[0] == zsl->header) ? NULL : update[0];
    if (node->level[0].forward)
        node->level[0].forward->backward = node;
    else
        zsl->tail = node;

    zsl->length++;
}

/* Insert a new node in the skiplist. Assumes the element does not already
 * exist (up to the caller to enforce that). The element 'ele' is COPIED
 * into the new node, so the caller retains ownership and can free it. */
zskiplistNode *zslInsert(zskiplist *zsl, double score, sds ele) {
    int level;

    serverAssert(!isnan(score));

    /* we assume the element is not already inside, since we allow duplicated
     * scores, reinserting the same element should never happen since the
     * caller of zslInsert() should test in the hash table if the element is
     * already inside or not. */
    level = zslRandomLevel();
    zskiplistNode *node = zslCreateNode(zsl, level, score, ele);
    zslInsertNode(zsl, node);
    return node;
}

/* Internal function used by zslDelete, zslDeleteRangeByScore and
 * zslDeleteRangeByRank.
 * This function only unlinks the node from the skiplist structure but does NOT free it.
 * The caller is responsible for freeing the node with zslFreeNode(). */
static void zslUnlinkNode(zskiplist *zsl, zskiplistNode *x, zskiplistNode **update) {
    int i;
    for (i = 0; i < zsl->level; i++) {
        if (update[i]->level[i].forward == x) {
            zslIncrNodeSpanAtLevel(update[i], i, zslGetNodeSpanAtLevel(x, i) - 1);
            update[i]->level[i].forward = x->level[i].forward;
        } else {
            zslDecrNodeSpanAtLevel(update[i], i, 1);
        }
    }
    if (x->level[0].forward) {
        x->level[0].forward->backward = x->backward;
    } else {
        zsl->tail = x->backward;
    }
    /* Decrease skiplist level if top levels are empty, and clear their spans */
    while(zsl->level > 1 && zsl->header->level[zsl->level-1].forward == NULL) {
        zsl->header->level[zsl->level-1].span = 0;
        zsl->level--;
    }
    zsl->length--;
}

/* Delete the specified node from the skiplist.
 * The node is unlinked from all levels and then freed by zslFreeNode(),
 * which also frees the embedded SDS string. */
static void zslDelete(zskiplist *zsl, zskiplistNode *node) {
    zskiplistNode *update[ZSKIPLIST_MAXLEVEL], *x;
    int i;
    double score = node->score;
    sds ele = zslGetNodeElement(node);

    x = zsl->header;
    for (i = zsl->level-1; i >= 0; i--) {
        while (zslCompareWithNode(score, ele, x->level[i].forward) > 0) {
            x = x->level[i].forward;
        }
        update[i] = x;
    }

    /* Verify we truly found the node */
    serverAssert(x->level[0].forward == node);

    zslUnlinkNode(zsl, node, update);
    zslFreeNode(zsl, node);
}

/* Update the score of an element inside the sorted set skiplist.
 * If the new score would keep the node in its current position, updates in-place and returns NULL.
 * Otherwise, unlinks the node, updates score, reinserts at correct position, and returns node.
 * Anyway, the node pointer stays the same (no dict update needed). */
static void zslUpdateScore(zskiplist *zsl, zskiplistNode *node, double newscore) {
    /* Fast path: if the node, after the score update, would be still exactly
     * at the same position, we can just update the score without
     * actually removing and re-inserting the element in the skiplist. */
    if ((node->backward == NULL || node->backward->score < newscore) &&
        (node->level[0].forward == NULL || node->level[0].forward->score > newscore))
    {
        node->score = newscore;
        return;
    }

    /* Slow path: need to reposition the node.
     * Find the update[] array for unlinking. */
    zskiplistNode *update[ZSKIPLIST_MAXLEVEL], *x;
    int i;
    double curscore = node->score;
    sds ele = zslGetNodeElement(node);

    x = zsl->header;
    for (i = zsl->level-1; i >= 0; i--) {
        while (zslCompareWithNode(curscore, ele, x->level[i].forward) > 0) {
            x = x->level[i].forward;
        }
        update[i] = x;
    }

    /* Verify we found the right node */
    serverAssert(x->level[0].forward == node);

    /* Unlink, update score, and reinsert at new position.
     * We reuse the same node to avoid dict updates. */
    zslUnlinkNode(zsl, node, update);
    node->score = newscore;
    zslInsertNode(zsl, node);
}

int zslValueGteMin(double value, zrangespec *spec) {
    return spec->minex ? (value > spec->min) : (value >= spec->min);
}

int zslValueLteMax(double value, zrangespec *spec) {
    return spec->maxex ? (value < spec->max) : (value <= spec->max);
}

/* Returns if there is a part of the zset is in range. */
static int zslIsInRange(zskiplist *zsl, zrangespec *range) {
    zskiplistNode *x;

    /* Test for ranges that will always be empty. */
    if (range->min > range->max ||
            (range->min == range->max && (range->minex || range->maxex)))
        return 0;
    x = zsl->tail;
    if (x == NULL || !zslValueGteMin(x->score,range))
        return 0;
    x = zsl->header->level[0].forward;
    if (x == NULL || !zslValueLteMax(x->score,range))
        return 0;
    return 1;
}

/* Find the Nth element within the specified score range.
 *
 * Parameters:
 *   - N is 0-based for forward direction (0 = first element in range)
 *   - N can be negative for reverse direction (-1 = last element in range)
 *
 * Returns:
 *   - The skiplist node at position N within the range, or NULL if:
 *     * N is out of bounds for the range
 *     * The range contains no elements
 *   - If out_rank!=NULL, it receives the 1-based absolute rank of the returned node 
 */
zskiplistNode *zslNthInRange(zskiplist *zsl, zrangespec *range, long n, unsigned long *out_rank) {
    zskiplistNode *x;
    int i;
    long edge_rank = 0; /* 0-based rank of the last element smaller than the range. */
    long last_highest_level_rank = 0;
    zskiplistNode *last_highest_level_node = NULL;
    unsigned long rank_diff;

    /* If everything is out of range, return early. */
    if (!zslIsInRange(zsl,range)) return NULL;

    /* Go forward while *OUT* of range at level of zsl->level-1. */
    x = zsl->header;
    i = zsl->level - 1;
    while (x->level[i].forward && !zslValueGteMin(x->level[i].forward->score, range)) {
        edge_rank += zslGetNodeSpanAtLevel(x, i);
        x = x->level[i].forward;
    }
    /* Remember the last node which has zsl->level-1 levels and its rank. */
    last_highest_level_node = x;
    last_highest_level_rank = edge_rank;

    if (n >= 0) {
        for (i = zsl->level - 2; i >= 0; i--) {
            /* Go forward while *OUT* of range. */
            while (x->level[i].forward && !zslValueGteMin(x->level[i].forward->score, range)) {
                /* Count the rank of the last element smaller than the range. */
                edge_rank += zslGetNodeSpanAtLevel(x, i);
                x = x->level[i].forward;
            }
        }
        /* Check if zsl is long enough. */
        if ((unsigned long)(edge_rank + n) >= zsl->length) return NULL;
        if (n < ZSKIPLIST_MAX_SEARCH) {
            /* If offset is small, we can just jump node by node */
            /* rank+1 is the first element in range, so we need n+1 steps to reach target. */
            for (i = 0; i < n + 1; i++) { 
                x = x->level[0].forward;
            }
        } else {
            /* If offset is big, we can jump from the last zsl->level-1 node. */
            rank_diff = edge_rank + 1 + n - last_highest_level_rank;
            x = zslGetElementByRankFromNode(last_highest_level_node, zsl->level - 1, rank_diff);
        }
        /* Check if score <= max. */
        if (x && !zslValueLteMax(x->score,range)) return NULL;
        /* Store rank if requested. For n >= 0, the returned node is at rank edge_rank + n + 1. */
        if (x && out_rank) *out_rank = edge_rank + n + 1;
    } else  {
        for (i = zsl->level - 1; i >= 0; i--) {
            /* Go forward while *IN* range. */
            while (x->level[i].forward && zslValueLteMax(x->level[i].forward->score, range)) {
                /* Count the rank of the last element in range. */
                edge_rank += zslGetNodeSpanAtLevel(x, i);
                x = x->level[i].forward;
            }
        }
        /* Check if the range is big enough. */
        if (edge_rank < -n) return NULL;
        if (n + 1 > -ZSKIPLIST_MAX_SEARCH) {
            /* If offset is small, we can just jump node by node */
            /* rank is the -1th element in range, so we need -n-1 steps to reach target. */
            for (i = 0; i < -n - 1; i++) {
                x = x->backward;
            }
        } else {
            /* If offset is big, we can jump from the last zsl->level-1 node. */
            /* rank is the last element in range, n is -1-based, so we need n+1 to count backwards. */
            rank_diff = edge_rank + 1 + n - last_highest_level_rank;
            x = zslGetElementByRankFromNode(last_highest_level_node, zsl->level - 1, rank_diff);
        }
        /* Check if score >= min. */
        if (x && !zslValueGteMin(x->score, range)) return NULL;
        /* Store rank if requested. For n < 0, the returned node is at rank edge_rank + n + 1. */
        if (x && out_rank) *out_rank = edge_rank + n + 1;
    }

    return x;
}

/* Delete all the elements with score between min and max from the skiplist.
 * Both min and max can be inclusive or exclusive (see range->minex and
 * range->maxex). When inclusive a score >= min && score <= max is deleted.
 * Note that this function takes the reference to the hash table view of the
 * sorted set, in order to remove the elements from the hash table too. */
static unsigned long zslDeleteRangeByScore(zskiplist *zsl, zrangespec *range, dict *dict) {
    zskiplistNode *update[ZSKIPLIST_MAXLEVEL], *x;
    unsigned long removed = 0;
    int i;

    x = zsl->header;
    for (i = zsl->level-1; i >= 0; i--) {
        while (x->level[i].forward &&
            !zslValueGteMin(x->level[i].forward->score, range))
                x = x->level[i].forward;
        update[i] = x;
    }

    /* Current node is the last with score < or <= min. */
    x = x->level[0].forward;

    /* Delete nodes while in range. */
    while (x && zslValueLteMax(x->score, range)) {
        zskiplistNode *next = x->level[0].forward;
        zslUnlinkNode(zsl,x,update);
        dictDelete(dict,zslGetNodeElement(x));
        zslFreeNode(zsl, x); /* Here is where x->ele is actually released. */
        removed++;
        x = next;
    }
    return removed;
}

static unsigned long zslDeleteRangeByLex(zskiplist *zsl, zlexrangespec *range, dict *dict) {
    zskiplistNode *update[ZSKIPLIST_MAXLEVEL], *x;
    unsigned long removed = 0;
    int i;


    x = zsl->header;
    for (i = zsl->level-1; i >= 0; i--) {
        while (x->level[i].forward &&
            !zslLexValueGteMin(zslGetNodeElement(x->level[i].forward),range))
                x = x->level[i].forward;
        update[i] = x;
    }

    /* Current node is the last with score < or <= min. */
    x = x->level[0].forward;

    /* Delete nodes while in range. */
    while (x && zslLexValueLteMax(zslGetNodeElement(x),range)) {
        zskiplistNode *next = x->level[0].forward;
        zslUnlinkNode(zsl,x,update);
        dictDelete(dict,zslGetNodeElement(x));
        zslFreeNode(zsl, x); /* Here is where x->ele is actually released. */
        removed++;
        x = next;
    }
    return removed;
}

/* Delete all the elements with rank between start and end from the skiplist.
 * Start and end are inclusive. Note that start and end need to be 1-based */
static unsigned long zslDeleteRangeByRank(zskiplist *zsl, unsigned int start, unsigned int end, dict *dict) {
    zskiplistNode *update[ZSKIPLIST_MAXLEVEL], *x;
    unsigned long traversed = 0, removed = 0;
    int i;

    x = zsl->header;
    for (i = zsl->level-1; i >= 0; i--) {
        while (x->level[i].forward && (traversed + zslGetNodeSpanAtLevel(x, i)) < start) {
            traversed += zslGetNodeSpanAtLevel(x, i);
            x = x->level[i].forward;
        }
        update[i] = x;
    }

    traversed++;
    x = x->level[0].forward;
    while (x && traversed <= end) {
        zskiplistNode *next = x->level[0].forward;
        zslUnlinkNode(zsl,x,update);
        dictDelete(dict,zslGetNodeElement(x));
        zslFreeNode(zsl, x);
        removed++;
        traversed++;
        x = next;
    }
    return removed;
}

/* Find the rank for an element by both score and key.
 * Returns 0 when the element cannot be found, rank otherwise.
 * Note that the rank is 1-based due to the span of zsl->header to the
 * first element. */
unsigned long zslGetRank(zskiplist *zsl, double score, sds ele) {
    zskiplistNode *x;
    unsigned long rank = 0;
    int i;

    x = zsl->header;
    for (i = zsl->level-1; i >= 0; i--) {
        while (zslCompareWithNode(score, ele, x->level[i].forward) >= 0) {
            rank += zslGetNodeSpanAtLevel(x, i);
            x = x->level[i].forward;
        }

        if (x != zsl->header && zslCompareWithNode(score, ele, x) == 0) {
            return rank;
        }
    }
    return 0;
}

/* Find the rank for a skiplist node by walking forward from the node to the end.
 * This avoids expensive string comparisons during traversal. The algorithm:
 * 1. Start at the given node's top level
 * 2. Walk forward to the tail, jumping at each node's top level
 * 3. Sum the spans to get distance from node to end
 * 4. Calculate rank as (list_length - distance_to_end)
 * Time complexity: O(log N) on average, same as traditional approach but faster
 * due to avoiding string comparisons. */
unsigned long zslGetRankByNode(zskiplist *zsl, zskiplistNode *x) {
    unsigned long distance_to_end = 0;
    int level;
    
    /* Walk forward from x to the end, using top level of each node for fast jumps */
    while (x) {
        level = zslGetNodeInfo(x)->levels - 1;
        distance_to_end += zslGetNodeSpanAtLevel(x, level);
        x = x->level[level].forward;
    }
    
    /* Rank = total nodes - nodes after this one */
    return zsl->length - distance_to_end;
}

/* Finds an element by its rank from start node. The rank argument needs to be 1-based. */
static zskiplistNode *zslGetElementByRankFromNode(zskiplistNode *start_node, int start_level, unsigned long rank) {
    zskiplistNode *x;
    unsigned long traversed = 0;
    int i;

    x = start_node;
    for (i = start_level; i >= 0; i--) {
        while (x->level[i].forward && (traversed + zslGetNodeSpanAtLevel(x, i)) <= rank)
        {
            traversed += zslGetNodeSpanAtLevel(x, i);
            x = x->level[i].forward;
        }
        if (traversed == rank) {
            return x;
        }
    }
    return NULL;
}

/* Finds an element by its rank. The rank argument needs to be 1-based. */
zskiplistNode *zslGetElementByRank(zskiplist *zsl, unsigned long rank) {
    return zslGetElementByRankFromNode(zsl->header, zsl->level - 1, rank);
}

/* Populate the rangespec according to the objects min and max. */
static int zslParseRange(robj *min, robj *max, zrangespec *spec) {
    char *eptr;
    spec->minex = spec->maxex = 0;

    /* Parse the min-max interval. If one of the values is prefixed
     * by the "(" character, it's considered "open". For instance
     * ZRANGEBYSCORE zset (1.5 (2.5 will match min < x < max
     * ZRANGEBYSCORE zset 1.5 2.5 will instead match min <= x <= max */
    if (min->encoding == OBJ_ENCODING_INT) {
        spec->min = (long)min->ptr;
    } else {
        size_t len = sdslen(min->ptr);
        if (((char*)min->ptr)[0] == '(') {
            spec->min = fast_float_strtod((char*)min->ptr+1,len-1,&eptr);
            if (eptr[0] != '\0' || isnan(spec->min)) return C_ERR;
            spec->minex = 1;
        } else {
            spec->min = fast_float_strtod((char*)min->ptr,len,&eptr);
            if (eptr[0] != '\0' || isnan(spec->min)) return C_ERR;
        }
    }
    if (max->encoding == OBJ_ENCODING_INT) {
        spec->max = (long)max->ptr;
    } else {
        size_t len = sdslen(max->ptr);
        if (((char*)max->ptr)[0] == '(') {
            spec->max = fast_float_strtod((char*)max->ptr+1,len-1,&eptr);
            if (eptr[0] != '\0' || isnan(spec->max)) return C_ERR;
            spec->maxex = 1;
        } else {
            spec->max = fast_float_strtod((char*)max->ptr,len,&eptr);
            if (eptr[0] != '\0' || isnan(spec->max)) return C_ERR;
        }
    }

    return C_OK;
}

/* ------------------------ Lexicographic ranges ---------------------------- */

/* Parse max or min argument of ZRANGEBYLEX.
  * (foo means foo (open interval)
  * [foo means foo (closed interval)
  * - means the min string possible
  * + means the max string possible
  *
  * If the string is valid the *dest pointer is set to the redis object
  * that will be used for the comparison, and ex will be set to 0 or 1
  * respectively if the item is exclusive or inclusive. C_OK will be
  * returned.
  *
  * If the string is not a valid range C_ERR is returned, and the value
  * of *dest and *ex is undefined. */
static int zslParseLexRangeItem(robj *item, sds *dest, int *ex) {
    char *c = item->ptr;

    switch(c[0]) {
    case '+':
        if (c[1] != '\0') return C_ERR;
        *ex = 1;
        *dest = shared.maxstring;
        return C_OK;
    case '-':
        if (c[1] != '\0') return C_ERR;
        *ex = 1;
        *dest = shared.minstring;
        return C_OK;
    case '(':
        *ex = 1;
        *dest = sdsnewlen(c+1,sdslen(c)-1);
        return C_OK;
    case '[':
        *ex = 0;
        *dest = sdsnewlen(c+1,sdslen(c)-1);
        return C_OK;
    default:
        return C_ERR;
    }
}

/* Free a lex range structure, must be called only after zslParseLexRange()
 * populated the structure with success (C_OK returned). */
void zslFreeLexRange(zlexrangespec *spec) {
    if (spec->min != shared.minstring &&
        spec->min != shared.maxstring) sdsfree(spec->min);
    if (spec->max != shared.minstring &&
        spec->max != shared.maxstring) sdsfree(spec->max);
}

/* Populate the lex rangespec according to the objects min and max.
 *
 * Return C_OK on success. On error C_ERR is returned.
 * When OK is returned the structure must be freed with zslFreeLexRange(),
 * otherwise no release is needed. */
int zslParseLexRange(robj *min, robj *max, zlexrangespec *spec) {
    /* The range can't be valid if objects are integer encoded.
     * Every item must start with ( or [. */
    if (min->encoding == OBJ_ENCODING_INT ||
        max->encoding == OBJ_ENCODING_INT) return C_ERR;

    spec->min = spec->max = NULL;
    if (zslParseLexRangeItem(min, &spec->min, &spec->minex) == C_ERR ||
        zslParseLexRangeItem(max, &spec->max, &spec->maxex) == C_ERR) {
        zslFreeLexRange(spec);
        return C_ERR;
    } else {
        return C_OK;
    }
}

/* This is just a wrapper to sdscmp() that is able to
 * handle shared.minstring and shared.maxstring as the equivalent of
 * -inf and +inf for strings */
static int sdscmplex(sds a, sds b) {
    if (a == b) return 0;
    if (a == shared.minstring || b == shared.maxstring) return -1;
    if (a == shared.maxstring || b == shared.minstring) return 1;
    return sdscmp(a,b);
}

int zslLexValueGteMin(sds value, zlexrangespec *spec) {
    return spec->minex ?
        (sdscmplex(value,spec->min) > 0) :
        (sdscmplex(value,spec->min) >= 0);
}

int zslLexValueLteMax(sds value, zlexrangespec *spec) {
    return spec->maxex ?
        (sdscmplex(value,spec->max) < 0) :
        (sdscmplex(value,spec->max) <= 0);
}

/* Compare a member read in place (the 'len' bytes at 'value', from a listpack
 * or a B+ tree) with a lexical range bound, like sdscmplex() does. */
static int zsetLexCompare(const unsigned char *value, size_t len, sds bound) {
    if (bound == shared.minstring) return 1;
    if (bound == shared.maxstring) return -1;
    return memcmplen(value, len, bound, sdslen(bound));
}

/* Test a member read in place against the lower lexical bound. */
int zsetLexValueGteMin(const unsigned char *value, size_t len, zlexrangespec *spec) {
    int cmp = zsetLexCompare(value, len, spec->min);
    return spec->minex ? cmp > 0 : cmp >= 0;
}

/* Test a member read in place against the upper lexical bound. */
int zsetLexValueLteMax(const unsigned char *value, size_t len, zlexrangespec *spec) {
    int cmp = zsetLexCompare(value, len, spec->max);
    return spec->maxex ? cmp < 0 : cmp <= 0;
}

/* Returns if there is a part of the zset is in the lex range. */
static int zslIsInLexRange(zskiplist *zsl, zlexrangespec *range) {
    zskiplistNode *x;

    /* Test for ranges that will always be empty. */
    int cmp = sdscmplex(range->min,range->max);
    if (cmp > 0 || (cmp == 0 && (range->minex || range->maxex)))
        return 0;
    x = zsl->tail;
    if ((x == NULL) || (!zslLexValueGteMin(zslGetNodeElement(x),range)))
        return 0;
    x = zsl->header->level[0].forward;
    if ((x == NULL) || (!zslLexValueLteMax(zslGetNodeElement(x),range)))
        return 0;
    return 1;
}

/* Find the Nth node that is contained in the specified range. N should be 0-based.
 * Negative N works for reversed order (-1 represents the last element). Returns
 * NULL when no element is contained in the range.
 * If out_rank is not NULL, stores the 1-based rank of the returned node. */
zskiplistNode *zslNthInLexRange(zskiplist *zsl, zlexrangespec *range, long n, unsigned long *out_rank) {
    zskiplistNode *x;
    int i;
    long edge_rank = 0;
    long last_highest_level_rank = 0;
    zskiplistNode *last_highest_level_node = NULL;
    unsigned long rank_diff;

    /* If everything is out of range, return early. */
    if (!zslIsInLexRange(zsl,range)) return NULL;

    /* Go forward while *OUT* of range at level of zsl->level-1. */
    x = zsl->header;
    i = zsl->level - 1;
    while (x->level[i].forward && !zslLexValueGteMin(zslGetNodeElement(x->level[i].forward), range)) {
        edge_rank += zslGetNodeSpanAtLevel(x, i);
        x = x->level[i].forward;
    }
    /* Remember the last node which has zsl->level-1 levels and its rank. */
    last_highest_level_node = x;
    last_highest_level_rank = edge_rank;

    if (n >= 0) {
        for (i = zsl->level - 2; i >= 0; i--) {
            /* Go forward while *OUT* of range. */
            while (x->level[i].forward && !zslLexValueGteMin(zslGetNodeElement(x->level[i].forward), range)) {
                /* Count the rank of the last element smaller than the range. */
                edge_rank += zslGetNodeSpanAtLevel(x, i);
                x = x->level[i].forward;
            }
        }
        /* Check if zsl is long enough. */
        if ((unsigned long)(edge_rank + n) >= zsl->length) return NULL; 
        if (n < ZSKIPLIST_MAX_SEARCH) {
            /* If offset is small, we can just jump node by node */
            /* rank+1 is the first element in range, so we need n+1 steps to reach target. */
            for (i = 0; i < n + 1; i++) { 
                x = x->level[0].forward;
            }
        } else {
            /* If offset is big, we can jump from the last zsl->level-1 node. */
            rank_diff = edge_rank + 1 + n - last_highest_level_rank;
            x = zslGetElementByRankFromNode(last_highest_level_node, zsl->level - 1, rank_diff);
        }
        /* Check if score <= max. */
        if (x && !zslLexValueLteMax(zslGetNodeElement(x),range)) return NULL;
        /* Store rank if requested. For n >= 0, the returned node is at rank edge_rank + n + 1. */
        if (x && out_rank) *out_rank = edge_rank + n + 1;
    } else {
        for (i = zsl->level - 1; i >= 0; i--) {
            /* Go forward while *IN* range. */
            while (x->level[i].forward && zslLexValueLteMax(zslGetNodeElement(x->level[i].forward), range)) {
                /* Count the rank of the last element in range. */
                edge_rank += zslGetNodeSpanAtLevel(x, i);
                x = x->level[i].forward;
            }
        }
        /* Check if the range is big enough. */
        if (edge_rank < -n) return NULL;
        if (n + 1 > -ZSKIPLIST_MAX_SEARCH) {
            /* If offset is small, we can just jump node by node */
            for (i = 0; i < -n - 1; i++) {
                x = x->backward;
            }
        } else {
            /* If offset is big, we can jump from the last zsl->level-1 node. */
            /* rank is the last element in range, n is -1-based, so we need n+1 to count backwards. */
            rank_diff = edge_rank + 1 + n - last_highest_level_rank;
            x = zslGetElementByRankFromNode(last_highest_level_node, zsl->level - 1, rank_diff);
        }
        /* Check if score >= min. */
        if (x && !zslLexValueGteMin(zslGetNodeElement(x), range)) return NULL;
        /* Store rank if requested. For n < 0, the returned node is at rank edge_rank + n + 1. */
        if (x && out_rank) *out_rank = edge_rank + n + 1;
    }

    return x;
}

/*-----------------------------------------------------------------------------
 * Listpack-backed sorted set API
 *----------------------------------------------------------------------------*/

static double zzlStrtod(unsigned char *vstr, unsigned int vlen) {
    return fast_float_strtod((char*)vstr, vlen, NULL);
}

double zzlGetScore(unsigned char *sptr) {
    unsigned char *vstr;
    unsigned int vlen;
    long long vlong;
    double score;

    serverAssert(sptr != NULL);
    vstr = lpGetValue(sptr,&vlen,&vlong);

    if (vstr) {
        score = zzlStrtod(vstr,vlen);
    } else {
        score = vlong;
    }

    return score;
}

/* Return a listpack element as an SDS string. */
sds lpGetObject(unsigned char *sptr) {
    unsigned char *vstr;
    unsigned int vlen;
    long long vlong;

    serverAssert(sptr != NULL);
    vstr = lpGetValue(sptr,&vlen,&vlong);

    if (vstr) {
        return sdsnewlen((char*)vstr,vlen);
    } else {
        return sdsfromlonglong(vlong);
    }
}

/* Compare element in sorted set with given element. */
static int zzlCompareElements(unsigned char *eptr, unsigned char *cstr, unsigned int clen) {
    unsigned char *vstr;
    unsigned int vlen;
    long long vlong;
    unsigned char vbuf[32];
    int minlen, cmp;

    vstr = lpGetValue(eptr,&vlen,&vlong);
    if (vstr == NULL) {
        /* Store string representation of long long in buf. */
        vlen = ll2string((char*)vbuf,sizeof(vbuf),vlong);
        vstr = vbuf;
    }

    minlen = (vlen < clen) ? vlen : clen;
    cmp = memcmp(vstr,cstr,minlen);
    if (cmp == 0) return vlen-clen;
    return cmp;
}

static unsigned int zzlLength(unsigned char *zl) {
    return lpLength(zl)/2;
}

/* Move to next entry based on the values in eptr and sptr. Both are set to
 * NULL when there is no next entry. */
void zzlNext(unsigned char *zl, unsigned char **eptr, unsigned char **sptr) {
    unsigned char *_eptr, *_sptr;
    serverAssert(*eptr != NULL && *sptr != NULL);

    _eptr = lpNext(zl,*sptr);
    if (_eptr != NULL) {
        _sptr = lpNext(zl,_eptr);
        serverAssert(_sptr != NULL);
    } else {
        /* No next entry. */
        _sptr = NULL;
    }

    *eptr = _eptr;
    *sptr = _sptr;
}

/* Move to the previous entry based on the values in eptr and sptr. Both are
 * set to NULL when there is no prev entry. */
void zzlPrev(unsigned char *zl, unsigned char **eptr, unsigned char **sptr) {
    unsigned char *_eptr, *_sptr;
    serverAssert(*eptr != NULL && *sptr != NULL);

    _sptr = lpPrev(zl,*eptr);
    if (_sptr != NULL) {
        _eptr = lpPrev(zl,_sptr);
        serverAssert(_eptr != NULL);
    } else {
        /* No previous entry. */
        _eptr = NULL;
    }

    *eptr = _eptr;
    *sptr = _sptr;
}

/* Returns if there is a part of the zset is in range. Should only be used
 * internally by zzlFirstInRange and zzlLastInRange. */
static int zzlIsInRange(unsigned char *zl, zrangespec *range) {
    unsigned char *p;
    double score;

    /* Test for ranges that will always be empty. */
    if (range->min > range->max ||
            (range->min == range->max && (range->minex || range->maxex)))
        return 0;

    p = lpSeek(zl,-1); /* Last score. */
    if (p == NULL) return 0; /* Empty sorted set */
    score = zzlGetScore(p);
    if (!zslValueGteMin(score,range))
        return 0;

    p = lpSeek(zl,1); /* First score. */
    serverAssert(p != NULL);
    score = zzlGetScore(p);
    if (!zslValueLteMax(score,range))
        return 0;

    return 1;
}

/* Find pointer to the first element contained in the specified range.
 * Returns NULL when no element is contained in the range. */
unsigned char *zzlFirstInRange(unsigned char *zl, zrangespec *range) {
    unsigned char *eptr = lpSeek(zl,0), *sptr;
    double score;

    /* If everything is out of range, return early. */
    if (!zzlIsInRange(zl,range)) return NULL;

    while (eptr != NULL) {
        sptr = lpNext(zl,eptr);
        serverAssert(sptr != NULL);

        score = zzlGetScore(sptr);
        if (zslValueGteMin(score,range)) {
            /* Check if score <= max. */
            if (zslValueLteMax(score,range))
                return eptr;
            return NULL;
        }

        /* Move to next element. */
        eptr = lpNext(zl,sptr);
    }

    return NULL;
}

/* Find pointer to the last element contained in the specified range.
 * Returns NULL when no element is contained in the range. */
unsigned char *zzlLastInRange(unsigned char *zl, zrangespec *range) {
    unsigned char *eptr = lpSeek(zl,-2), *sptr;
    double score;

    /* If everything is out of range, return early. */
    if (!zzlIsInRange(zl,range)) return NULL;

    while (eptr != NULL) {
        sptr = lpNext(zl,eptr);
        serverAssert(sptr != NULL);

        score = zzlGetScore(sptr);
        if (zslValueLteMax(score,range)) {
            /* Check if score >= min. */
            if (zslValueGteMin(score,range))
                return eptr;
            return NULL;
        }

        /* Move to previous element by moving to the score of previous element.
         * When this returns NULL, we know there also is no element. */
        sptr = lpPrev(zl,eptr);
        if (sptr != NULL)
            serverAssert((eptr = lpPrev(zl,sptr)) != NULL);
        else
            eptr = NULL;
    }

    return NULL;
}

int zzlLexValueGteMin(unsigned char *p, zlexrangespec *spec) {
    unsigned char buf[LP_INTBUF_SIZE];
    int64_t len;
    unsigned char *value = lpGet(p,&len,buf);
    return zsetLexValueGteMin(value,len,spec);
}

int zzlLexValueLteMax(unsigned char *p, zlexrangespec *spec) {
    unsigned char buf[LP_INTBUF_SIZE];
    int64_t len;
    unsigned char *value = lpGet(p,&len,buf);
    return zsetLexValueLteMax(value,len,spec);
}

/* Returns if there is a part of the zset is in range. Should only be used
 * internally by zzlFirstInLexRange and zzlLastInLexRange. */
static int zzlIsInLexRange(unsigned char *zl, zlexrangespec *range) {
    unsigned char *p;

    /* Test for ranges that will always be empty. */
    int cmp = sdscmplex(range->min,range->max);
    if (cmp > 0 || (cmp == 0 && (range->minex || range->maxex)))
        return 0;

    p = lpSeek(zl,-2); /* Last element. */
    if (p == NULL) return 0;
    if (!zzlLexValueGteMin(p,range))
        return 0;

    p = lpSeek(zl,0); /* First element. */
    serverAssert(p != NULL);
    if (!zzlLexValueLteMax(p,range))
        return 0;

    return 1;
}

/* Find pointer to the first element contained in the specified lex range.
 * Returns NULL when no element is contained in the range. */
unsigned char *zzlFirstInLexRange(unsigned char *zl, zlexrangespec *range) {
    unsigned char *eptr = lpSeek(zl,0), *sptr;

    /* If everything is out of range, return early. */
    if (!zzlIsInLexRange(zl,range)) return NULL;

    while (eptr != NULL) {
        if (zzlLexValueGteMin(eptr,range)) {
            /* Check if score <= max. */
            if (zzlLexValueLteMax(eptr,range))
                return eptr;
            return NULL;
        }

        /* Move to next element. */
        sptr = lpNext(zl,eptr); /* This element score. Skip it. */
        serverAssert(sptr != NULL);
        eptr = lpNext(zl,sptr); /* Next element. */
    }

    return NULL;
}

/* Find pointer to the last element contained in the specified lex range.
 * Returns NULL when no element is contained in the range. */
unsigned char *zzlLastInLexRange(unsigned char *zl, zlexrangespec *range) {
    unsigned char *eptr = lpSeek(zl,-2), *sptr;

    /* If everything is out of range, return early. */
    if (!zzlIsInLexRange(zl,range)) return NULL;

    while (eptr != NULL) {
        if (zzlLexValueLteMax(eptr,range)) {
            /* Check if score >= min. */
            if (zzlLexValueGteMin(eptr,range))
                return eptr;
            return NULL;
        }

        /* Move to previous element by moving to the score of previous element.
         * When this returns NULL, we know there also is no element. */
        sptr = lpPrev(zl,eptr);
        if (sptr != NULL)
            serverAssert((eptr = lpPrev(zl,sptr)) != NULL);
        else
            eptr = NULL;
    }

    return NULL;
}

static unsigned char *zzlFind(unsigned char *lp, sds ele, double *score) {
    unsigned char *eptr, *sptr;

    if ((eptr = lpFirst(lp)) == NULL) return NULL;
    eptr = lpFind(lp, eptr, (unsigned char*)ele, sdslen(ele), 1);
    if (eptr) {
        sptr = lpNext(lp,eptr);
        serverAssert(sptr != NULL);

        /* Matching element, pull out score. */
        if (score != NULL) *score = zzlGetScore(sptr);
        return eptr;
    }

    return NULL;
}

/* Delete (element,score) pair from listpack. Use local copy of eptr because we
 * don't want to modify the one given as argument. */
static unsigned char *zzlDelete(unsigned char *zl, unsigned char *eptr) {
    return lpDeleteRangeWithEntry(zl,&eptr,2);
}

static unsigned char *zzlInsertAt(unsigned char *zl, unsigned char *eptr, sds ele, double score) {
    char scorebuf[MAX_D2STRING_CHARS];
    int scorelen = 0;
    long long lscore;
    int score_is_long = double2ll(score, &lscore);
    if (!score_is_long)
        scorelen = d2string(scorebuf,sizeof(scorebuf),score);

    listpackEntry entries[2];
    entries[0].sval = (unsigned char*)ele;
    entries[0].slen = sdslen(ele);
    if (score_is_long) {
        entries[1].sval = NULL;
        entries[1].lval = lscore;
    } else {
        entries[1].sval = (unsigned char*)scorebuf;
        entries[1].slen = scorelen;
    }

    if (eptr == NULL)
        zl = lpBatchAppend(zl, entries, 2);
    else
        zl = lpBatchInsert(zl, eptr, LP_BEFORE, entries, 2, NULL);

    return zl;
}

/* Insert (element,score) pair in listpack. This function assumes the element is
 * not yet present in the list. */
unsigned char *zzlInsert(unsigned char *zl, sds ele, double score) {
    unsigned char *eptr = lpSeek(zl,0), *sptr;
    double s;

    /* Fast path: a score greater than the last one goes to the tail, no need
     * to scan. Equal scores take the scan to keep lexicographical ordering. */
    if (eptr != NULL && zzlGetScore(lpLast(zl)) < score) eptr = NULL;

    while (eptr != NULL) {
        sptr = lpNext(zl,eptr);
        serverAssert(sptr != NULL);
        s = zzlGetScore(sptr);

        if (s > score) {
            /* First element with score larger than score for element to be
             * inserted. This means we should take its spot in the list to
             * maintain ordering. */
            zl = zzlInsertAt(zl,eptr,ele,score);
            break;
        } else if (s == score) {
            /* Ensure lexicographical ordering for elements. */
            if (zzlCompareElements(eptr,(unsigned char*)ele,sdslen(ele)) > 0) {
                zl = zzlInsertAt(zl,eptr,ele,score);
                break;
            }
        }

        /* Move to next element. */
        eptr = lpNext(zl,sptr);
    }

    /* Push on tail of list when it was not yet inserted. */
    if (eptr == NULL)
        zl = zzlInsertAt(zl,NULL,ele,score);
    return zl;
}

static unsigned char *zzlDeleteRangeByScore(unsigned char *zl, zrangespec *range, unsigned long *deleted) {
    unsigned char *eptr, *sptr;
    double score;
    unsigned long num = 0;

    if (deleted != NULL) *deleted = 0;

    eptr = zzlFirstInRange(zl,range);
    if (eptr == NULL) return zl;

    /* When the tail of the listpack is deleted, eptr will be NULL. */
    while (eptr && (sptr = lpNext(zl,eptr)) != NULL) {
        score = zzlGetScore(sptr);
        if (zslValueLteMax(score,range)) {
            /* Delete both the element and the score. */
            zl = lpDeleteRangeWithEntry(zl,&eptr,2);
            num++;
        } else {
            /* No longer in range. */
            break;
        }
    }

    if (deleted != NULL) *deleted = num;
    return zl;
}

static unsigned char *zzlDeleteRangeByLex(unsigned char *zl, zlexrangespec *range, unsigned long *deleted) {
    unsigned char *eptr, *sptr;
    unsigned long num = 0;

    if (deleted != NULL) *deleted = 0;

    eptr = zzlFirstInLexRange(zl,range);
    if (eptr == NULL) return zl;

    /* When the tail of the listpack is deleted, eptr will be NULL. */
    while (eptr && (sptr = lpNext(zl,eptr)) != NULL) {
        if (zzlLexValueLteMax(eptr,range)) {
            /* Delete both the element and the score. */
            zl = lpDeleteRangeWithEntry(zl,&eptr,2);
            num++;
        } else {
            /* No longer in range. */
            break;
        }
    }

    if (deleted != NULL) *deleted = num;
    return zl;
}

/* Delete all the elements with rank between start and end from the skiplist.
 * Start and end are inclusive. Note that start and end need to be 1-based */
static unsigned char *zzlDeleteRangeByRank(unsigned char *zl, unsigned int start, unsigned int end, unsigned long *deleted) {
    unsigned int num = (end-start)+1;
    if (deleted) *deleted = num;
    zl = lpDeleteRange(zl,2*(start-1),2*num);
    return zl;
}

/* Reply with the listpack member at 'eptr' and its score at 'sptr', reading
 * both in place. When 'use_nested_array' is set, the pair is sent as a
 * two-element array. */
static void zzlAddReply(client *c, unsigned char *eptr, unsigned char *sptr,
                        int use_nested_array)
{
    unsigned int vlen;
    long long vlong;
    unsigned char *vstr = lpGetValue(eptr,&vlen,&vlong);

    if (use_nested_array) addReplyArrayLen(c,2);
    if (vstr)
        addReplyBulkCBuffer(c,vstr,vlen);
    else
        addReplyBulkLongLong(c,vlong);
    addReplyDouble(c,zzlGetScore(sptr));
}

/*-----------------------------------------------------------------------------
 * Hashpack-backed sorted set API, see hashpack.h
 *----------------------------------------------------------------------------*/

/* Every write to a hashpack is self-checked in debug builds. */
#ifdef DEBUG_ASSERTIONS
#define zzpDebugVerify(zp) hashpackVerify(HASHPACK_ZSET, zp)
#else
#define zzpDebugVerify(zp) ((void)(zp))
#endif

/* The encoding for small sorted sets: hashpack, unless it's disabled or the
 * listpack limits go past what a hashpack holds. */
int zsetSmallEncoding(void) {
    if (server.zset_hashpack_encoding &&
        server.zset_max_listpack_value <= HASHPACK_MAX_LEN &&
        server.zset_max_listpack_entries <= HASHPACK_MAX_COUNT)
        return OBJ_ENCODING_HASHPACK;
    return OBJ_ENCODING_LISTPACK;
}

/* Convert a listpack sorted set to a hashpack when that is the small encoding.
 * This is how small sets saved by versions before RDB_TYPE_ZSET_HASHPACK (as
 * RDB_TYPE_ZSET_LISTPACK or RDB_TYPE_ZSET_ZIPLIST) become hashpacks on load:
 * hashpackFromListpack() validates every entry as it converts it.
 * A listpack that a hashpack can't hold, because it is out of order, repeats a
 * member, has a NaN score or a member longer than HASHPACK_MAX_LEN (it may
 * come from a corrupt or older payload), stays a listpack. Returns 1 if the
 * set was converted. */
int zsetTryConvertToHashpack(robj *zobj) {
    if (zobj->encoding != OBJ_ENCODING_LISTPACK ||
        zsetSmallEncoding() != OBJ_ENCODING_HASHPACK ||
        zzlLength(zobj->ptr) > server.zset_max_listpack_entries)
        return 0;
    unsigned char *zp = hashpackFromListpack(HASHPACK_ZSET, zobj->ptr);
    if (zp == NULL) return 0;
    zzpDebugVerify(zp);
    zobj->ptr = zp;
    zobj->encoding = OBJ_ENCODING_HASHPACK;
    return 1;
}

long zzpFirstInRange(unsigned char *zp, zrangespec *range) {
    return hashpackFirstInRange(zp, range->min, range->minex, range->max, range->maxex);
}

long zzpLastInRange(unsigned char *zp, zrangespec *range) {
    return hashpackLastInRange(zp, range->min, range->minex, range->max, range->maxex);
}

/* Test member i, at member offset 'off', against a lex range bound. */
int zzpLexValueGteMin(unsigned char *zp, unsigned int i, size_t off, zlexrangespec *spec) {
    unsigned char buf[HASHPACK_ENTRY_BUF];
    size_t len;
    const unsigned char *s = hashpackKeyString(HASHPACK_ZSET, zp, i, off, buf, &len);
    return zsetLexValueGteMin(s, len, spec);
}

int zzpLexValueLteMax(unsigned char *zp, unsigned int i, size_t off, zlexrangespec *spec) {
    unsigned char buf[HASHPACK_ENTRY_BUF];
    size_t len;
    const unsigned char *s = hashpackKeyString(HASHPACK_ZSET, zp, i, off, buf, &len);
    return zsetLexValueLteMax(s, len, spec);
}

/* The zzlIsInLexRange() checks: an empty range, then the two ends. */
static int zzpIsInLexRange(unsigned char *zp, zlexrangespec *range) {
    unsigned int n = hashpackCount(zp);
    int cmp = sdscmplex(range->min, range->max);
    if (cmp > 0 || (cmp == 0 && (range->minex || range->maxex))) return 0;
    if (n == 0) return 0;
    if (!zzpLexValueGteMin(zp, n - 1, hashpackItemOffset(HASHPACK_ZSET, zp, n - 1), range)) return 0;
    if (!zzpLexValueLteMax(zp, 0, 0, range)) return 0;
    return 1;
}

/* With equal scores the members are sorted, so the walks below are searches. */
static int zzpScoresAllEqual(unsigned char *zp) {
    unsigned int n = hashpackCount(zp);
    return n > 0 && hashpackScoreAt(zp, 0) == hashpackScoreAt(zp, n - 1);
}

/* First and last index in a lexicographic range, or -1. They give the same
 * results as zzlFirstInLexRange() and zzlLastInLexRange(), including on sets
 * whose scores differ, where they use the same linear walk. */
long zzpFirstInLexRange(unsigned char *zp, zlexrangespec *range) {
    if (!zzpIsInLexRange(zp, range)) return -1;
    unsigned int n = hashpackCount(zp), q;
    size_t off;
    if (zzpScoresAllEqual(zp)) {
        unsigned int a = 0, b = n;
        while (a < b) {
            unsigned int mid = a + (b - a) / 2;
            if (zzpLexValueGteMin(zp, mid, hashpackItemOffset(HASHPACK_ZSET, zp, mid), range)) b = mid;
            else a = mid + 1;
        }
        q = a;
        if (q >= n) return -1;
        off = hashpackItemOffset(HASHPACK_ZSET, zp, q);
    } else {
        /* The first member past 'min' in score order. */
        off = 0;
        for (q = 0; q < n; q++) {
            if (zzpLexValueGteMin(zp, q, off, range)) break;
            off += hashpackKeySize(HASHPACK_ZSET, zp, q);
        }
        if (q >= n) return -1;
    }
    return zzpLexValueLteMax(zp, q, off, range) ? (long)q : -1;
}

long zzpLastInLexRange(unsigned char *zp, zlexrangespec *range) {
    if (!zzpIsInLexRange(zp, range)) return -1;
    unsigned int n = hashpackCount(zp);
    long q;
    size_t off;
    if (zzpScoresAllEqual(zp)) {
        unsigned int a = 0, b = n;
        while (a < b) {
            unsigned int mid = a + (b - a) / 2;
            if (zzpLexValueLteMax(zp, mid, hashpackItemOffset(HASHPACK_ZSET, zp, mid), range)) a = mid + 1;
            else b = mid;
        }
        if (a == 0) return -1;
        q = a - 1;
        off = hashpackItemOffset(HASHPACK_ZSET, zp, q);
    } else {
        /* The last member before 'max' in score order. */
        off = hashpackBytes(zp) - (hashpackData(HASHPACK_ZSET, zp) - zp);
        for (q = n - 1; q >= 0; q--) {
            off -= hashpackKeySize(HASHPACK_ZSET, zp, q);
            if (zzpLexValueLteMax(zp, q, off, range)) break;
        }
        if (q < 0) return -1;
    }
    return zzpLexValueGteMin(zp, q, off, range) ? q : -1;
}

/* Reply-side view of member i: the string or the integer. */
static inline void zzpGetMember(unsigned char *zp, hashpackPos *pos, unsigned char **vstr,
                                unsigned int *vlen, long long *vlong)
{
    hashpackGetKey(HASHPACK_ZSET, zp, pos->idx, pos->off, vstr, vlen, vlong);
}

/* Member i, at member offset 'off', as a new sds. */
sds zzpGetObject(unsigned char *zp, unsigned int i, size_t off) {
    unsigned char *vstr;
    unsigned int vlen = 0;
    long long vlong = 0;
    hashpackGetKey(HASHPACK_ZSET, zp, i, off, &vstr, &vlen, &vlong);
    return vstr ? sdsnewlen(vstr, vlen) : sdsfromlonglong(vlong);
}

/* Number of members with a score in 'range', and in *first the index of the
 * first of them: the scores are sorted, so they are one run. */
static unsigned int zzpScoreRangeCount(unsigned char *zp, zrangespec *range, unsigned int *first) {
    unsigned int lb = hashpackScoreLowerBound(zp, range->min, range->minex);
    unsigned int ub = hashpackScoreUpperBound(zp, range->max, range->maxex);
    *first = lb;
    return ub > lb ? ub - lb : 0;
}

/* Move 'pos' one member on, back to front when 'reverse'. Returns 0 without
 * moving at the end of the hashpack. */
static inline int zzpStep(unsigned char *zp, hashpackPos *pos, int reverse) {
    if (reverse) {
        if (pos->idx == 0) return 0;
        hashpackPosPrev(HASHPACK_ZSET, zp, pos);
    } else {
        if (pos->idx + 1 >= hashpackCount(zp)) return 0;
        hashpackPosNext(HASHPACK_ZSET, zp, pos);
    }
    return 1;
}

/* The index 'offset' members after index 'i' in the direction of the walk,
 * or -1 if 'i' is -1 or that index is outside the hashpack. */
static inline long zzpSkip(unsigned char *zp, long i, long offset, int reverse) {
    if (i < 0) return -1;
    i = reverse ? i - offset : i + offset;
    return (i < 0 || i >= (long)hashpackCount(zp)) ? -1 : i;
}

/* Reply with the score of member i. A set with text scores sends the stored
 * text: the bytes addReplyDouble() would format, without formatting. */
static inline void zzpAddReplyScore(client *c, const unsigned char *zp, unsigned int i) {
    size_t len;
    const unsigned char *t = hashpackScoreText(zp, i, &len);
    if (t) addReplyDoubleText(c, (const char *)t, len);
    else addReplyDouble(c, hashpackScoreAt(zp, i));
}

/* Reply with member 'pos' and, with 'withscore', its score, the two in an
 * array of two when 'pair'. */
static void zzpAddReplyMember(client *c, unsigned char *zp, hashpackPos *pos, int pair, int withscore) {
    unsigned char *vstr;
    unsigned int vlen = 0;
    long long vlong = 0;
    zzpGetMember(zp, pos, &vstr, &vlen, &vlong);
    if (pair) addReplyArrayLen(c, 2);
    if (vstr) addReplyBulkCBuffer(c, vstr, vlen);
    else addReplyBulkLongLong(c, vlong);
    if (withscore) zzpAddReplyScore(c, zp, pos->idx);
}

/* Number of members from 'first' on that are not past the lex 'max'. */
static unsigned int zzpLexRunLength(unsigned char *zp, unsigned int first, zlexrangespec *range) {
    unsigned int n = hashpackCount(zp), k = 0;
    hashpackPos pos;
    hashpackPosSeek(HASHPACK_ZSET, zp, first, &pos);
    while (pos.idx < n && zzpLexValueLteMax(zp, pos.idx, pos.off, range)) {
        k++;
        hashpackPosNext(HASHPACK_ZSET, zp, &pos);
    }
    return k;
}

/*-----------------------------------------------------------------------------
 * Common sorted set API
 *----------------------------------------------------------------------------*/

unsigned long zsetLength(const robj *zobj) {
    unsigned long length = 0;
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        length = hashpackCount(zobj->ptr);
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        length = zzlLength(zobj->ptr);
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        length = ((const zset*)zobj->ptr)->zsl->length;
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        length = zbtreeLength(zobj->ptr);
    } else {
        serverPanic("Unknown sorted set encoding");
    }
    return length;
}

size_t zsetAllocSize(const robj *o) {
    serverAssertWithInfo(NULL,o,o->type == OBJ_ZSET);
    size_t size = 0;
    if (o->encoding == OBJ_ENCODING_HASHPACK) {
        size = hashpackBytes(o->ptr);
    } else if (o->encoding == OBJ_ENCODING_LISTPACK) {
        size = lpBytes(o->ptr);
    } else if (o->encoding == OBJ_ENCODING_SKIPLIST) {
        dict *d = ((zset*)o->ptr)->dict;
        zskiplist *zsl = ((zset*)o->ptr)->zsl;
        size = sizeof(zset) + zslAllocSize(zsl) +
            sizeof(dict) + dictMemUsage(d);
    } else if (o->encoding == OBJ_ENCODING_BTREE) {
        size = zbtreeAllocSize(o->ptr);
    } else {
        serverPanic("Unknown sorted set encoding");
    }
    return size;
}

/* Factory method to return a zset.
 *
 * The size hint indicates approximately how many items will be added,
 * and the value len hint indicates the approximate individual size of the added elements,
 * they are used to determine the initial representation.
 *
 * If the hints are not known, and underestimation or 0 is suitable. 
 * We should never pass a negative value because it will convert to a very large unsigned number. */
robj *zsetTypeCreate(size_t size_hint, size_t val_len_hint) {
    if (size_hint <= server.zset_max_listpack_entries &&
        val_len_hint <= server.zset_max_listpack_value)
    {
        return zsetSmallEncoding() == OBJ_ENCODING_HASHPACK ?
            createZsetHashpackObject() : createZsetListpackObject();
    }

    return createZsetBtreeObject();
}

/* Check if the existing zset should be converted to another encoding based off the
 * size hint, and return 1 if it was converted.
 *
 * ZADD's hint counts its score-member pairs, and the B+ tree member index is
 * presized for them. The pairs may repeat a member or be skipped by
 * NX/XX/GT/LT, so the caller must call zbtreeShrinkToFit() once they are
 * added. */
int zsetTypeMaybeConvert(robj *zobj, size_t size_hint) {
    if ((zobj->encoding == OBJ_ENCODING_LISTPACK ||
         zobj->encoding == OBJ_ENCODING_HASHPACK) &&
        size_hint > server.zset_max_listpack_entries)
    {
        zsetConvertAndExpand(zobj, OBJ_ENCODING_BTREE, size_hint);
        return 1;
    }
    return 0;
}

/* Convert the zset to specified encoding. The zset dict (when converting
 * to a skiplist) is presized to hold the number of elements in the original
 * zset. */
void zsetConvert(robj *zobj, int encoding) {
    zsetConvertAndExpand(zobj, encoding, zsetLength(zobj));
}

/* Decode one listpack zset member into a flat (raw bytes, length) view.
 * Integer members are formatted into the caller-supplied buffer (must be at
 * least LONG_STR_SIZE bytes); string members are returned as a direct
 * pointer into the listpack itself, valid as long as the listpack isn't
 * modified. */
static const unsigned char *zzlDecodeElement(unsigned char *eptr, char *buf,
                                             size_t bufsize, size_t *rawlen)
{
    unsigned int vlen;
    long long vlong;
    unsigned char *vstr = lpGetValue(eptr, &vlen, &vlong);
    if (vstr == NULL) {
        *rawlen = ll2string(buf, bufsize, vlong);
        return (unsigned char *)buf;
    }
    *rawlen = vlen;
    return vstr;
}

/* Converts a zset to the specified encoding, pre-sizing it for 'cap' elements. */
void zsetConvertAndExpand(robj *zobj, int encoding, unsigned long cap) {
    zset *zs;
    zskiplistNode *node, *next;
    sds ele;
    double score;

    if (zobj->encoding == encoding) return;
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = zobj->ptr;
        unsigned int n = hashpackCount(zp);
        hashpackPos pos = {0, 0};

        if (encoding == OBJ_ENCODING_LISTPACK) {
            zobj->ptr = hashpackToListpack(HASHPACK_ZSET, zp);
            zobj->encoding = OBJ_ENCODING_LISTPACK;
            hashpackFree(zp);
            return;
        }

        if (encoding == OBJ_ENCODING_BTREE) {
            zbtreeSet *bt = zbtreeCreate();
            if (cap < n) cap = n;
            zbtreeReserve(bt, cap);
            /* A hashpack is sorted and repeats no member by construction. The
             * two ways in from outside check it: hashpackFromListpack() refuses a
             * listpack that isn't, and hashpackValidateIntegrity() a
             * loaded or restored hashpack, with or without deep sanitization.
             * So it can take the descent-free append path, like a skiplist
             * below. */
            zbtreeAppendBatch *batch = zbtreeAppendBatchCreate(bt);
            for (unsigned int i = 0; i < n; i++) {
                unsigned char buf[HASHPACK_ENTRY_BUF];
                size_t len;
                const unsigned char *s = hashpackKeyString(HASHPACK_ZSET, zp, i, pos.off, buf, &len);
                zbtreeAppendBatchAdd(batch, hashpackScoreAt(zp, i), s, len);
                hashpackPosNext(HASHPACK_ZSET, zp, &pos);
            }
            zbtreeAppendBatchFinish(batch);
            hashpackFree(zp);
            zobj->ptr = bt;
            zobj->encoding = OBJ_ENCODING_BTREE;
            return;
        }

        /* Nothing converts a hashpack to a skiplist, a set operation's
         * temporary encoding. */
        serverPanic("Unknown target encoding");
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = zobj->ptr;
        unsigned char *eptr, *sptr = NULL;
        unsigned char *vstr;
        unsigned int vlen;
        long long vlong;

        if (encoding == OBJ_ENCODING_BTREE) {
            zbtreeSet *bt = zbtreeCreate();
            /* ZADD's hint counts its arguments, which can be fewer than the
             * existing members after a listpack limit is lowered. */
            unsigned long length = zzlLength(zl);
            if (cap < length) cap = length;
            /* Presize the member index to avoid rehashing, mirroring the
             * dictExpand(zs->dict, cap) a few lines below for the
             * LISTPACK->SKIPLIST branch. cap here is always a real element
             * count, never an unvalidated RDB/client length: zsetConvert()'s
             * callers (SORT/SORT_RO, RDB listpack-promotion loads) pass
             * zsetLength(zobj), the listpack's own already-decoded length;
             * zsetTypeMaybeConvert()'s ZADD caller passes elements, this
             * command's own argc-derived count of score-member pairs;
             * and ZADD's listpack-overflow path below passes
             * zsetLength(zobj) + 1.
             * zsetConvertAfterBulkInsert()'s zsetConvert() calls never reach
             * here: it returns immediately on OBJ_ENCODING_LISTPACK, so its
             * BTREE conversion always lands in the SKIPLIST->BTREE branch
             * below instead. */
            zbtreeReserve(bt, cap);

            eptr = lpSeek(zl,0);
            if (eptr != NULL) {
                sptr = lpNext(zl,eptr);
                serverAssertWithInfo(NULL,zobj,sptr != NULL);
            }

            /* A corrupt listpack may contain a duplicate, even one that is
             * still ordered by (score, member) such as (a,1),(a,2), so every
             * member is looked up before it is inserted. dictAdd() used to
             * catch this when the target was always a skiplist. */
            while (eptr != NULL) {
                score = zzlGetScore(sptr);
                serverAssert(!isnan(score));
                char buf[LONG_STR_SIZE];
                size_t rawlen;
                const unsigned char *raw = zzlDecodeElement(eptr, buf, sizeof(buf), &rawlen);
                int duplicate = zbtreeScoreRaw(bt,raw,rawlen,NULL);
                serverAssert(!duplicate);
                zbtreeInsertNewRaw(bt,score,raw,rawlen,NULL);
                zzlNext(zl,&eptr,&sptr);
            }

            zfree(zobj->ptr);
            zobj->ptr = bt;
            zobj->encoding = OBJ_ENCODING_BTREE;
            return;
        }

        if (encoding != OBJ_ENCODING_SKIPLIST)
            serverPanic("Unknown target encoding");

        zs = zmalloc(sizeof(*zs));
        zs->dict = dictCreate(&zsetDictType);
        zs->zsl = zslCreate();

        /* Presize the dict to avoid rehashing */
        dictExpand(zs->dict, cap);

        eptr = lpSeek(zl,0);
        if (eptr != NULL) {
            sptr = lpNext(zl,eptr);
            serverAssertWithInfo(NULL,zobj,sptr != NULL);
        }

        while (eptr != NULL) {
            score = zzlGetScore(sptr);
            vstr = lpGetValue(eptr,&vlen,&vlong);
            if (vstr == NULL)
                ele = sdsfromlonglong(vlong);
            else
                ele = sdsnewlen((char*)vstr,vlen);

            node = zslInsert(zs->zsl,score,ele);
            serverAssert(dictAdd(zs->dict, node, NULL) == DICT_OK);
            sdsfree(ele); /* zslInsert copied it, we can free our copy */
            zzlNext(zl,&eptr,&sptr);
        }

        zfree(zobj->ptr);
        zobj->ptr = zs;
        zobj->encoding = OBJ_ENCODING_SKIPLIST;
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        if (encoding == OBJ_ENCODING_BTREE) {
            zs = zobj->ptr;
            zbtreeSet *bt = zbtreeCreate();
            /* Same reserve mechanism as the LISTPACK->BTREE branch above.
             * This branch is reached only via zsetConvert(), so cap is
             * always zsetLength(zobj) here -- the skiplist's own real
             * length, not a size_hint/overflow-derived count. */
            zbtreeReserve(bt, cap);
            node = zs->zsl->header->level[0].forward;
            zbtreeAppendBatch *batch = zbtreeAppendBatchCreate(bt);
            while (node) {
                /* The skiplist is Redis's own, always sorted, never
                 * corrupted -- unlike the listpack branch above, safe to
                 * use the descent-free append path (zbtScoreInsertAppend's
                 * precondition holds by construction: zslInsert never
                 * produces (score, member) out of order or duplicated). */
                sds ele = zslGetNodeElement(node);
                zbtreeAppendBatchAdd(batch, node->score, (unsigned char *)ele, sdslen(ele));
                node = node->level[0].forward;
            }
            zbtreeAppendBatchFinish(batch);
            dictRelease(zs->dict);
            zslFree(zs->zsl);
            zfree(zs);
            zobj->ptr = bt;
            zobj->encoding = OBJ_ENCODING_BTREE;
            return;
        }
        if (encoding == OBJ_ENCODING_HASHPACK) {
            /* The skiplist is sorted, so the hashpack is written in one pass.
             * Its members are read before the skiplist is freed. */
            zs = zobj->ptr;
            hashpackBuilder *b = hashpackBuildStart(HASHPACK_ZSET, zs->zsl->length);
            for (node = zs->zsl->header->level[0].forward; node; node = node->level[0].forward) {
                sds e = zslGetNodeElement(node);
                hashpackBuildAddScore(b, node->score, (unsigned char *)e, sdslen(e));
            }
            unsigned char *zp = hashpackBuildFinish(b);
            zzpDebugVerify(zp);
            dictRelease(zs->dict);
            zslFree(zs->zsl);
            zfree(zs);
            zobj->ptr = zp;
            zobj->encoding = OBJ_ENCODING_HASHPACK;
            return;
        }
        if (encoding != OBJ_ENCODING_LISTPACK)
            serverPanic("Unknown target encoding");

        /* Approach similar to zslFree(), since we want to free the skiplist at
         * the same time as creating the listpack. */
        unsigned char *zl = lpNew(0);
        zs = zobj->ptr;
        dictRelease(zs->dict);
        node = zs->zsl->header->level[0].forward;
        zfree(zs->zsl->header);

        while (node) {
            zl = zzlInsertAt(zl,NULL,zslGetNodeElement(node),node->score);
            next = node->level[0].forward;
            zslFreeNode(zs->zsl, node);
            node = next;
        }

        zfree(zs->zsl);
        zfree(zs);
        zobj->ptr = zl;
        zobj->encoding = OBJ_ENCODING_LISTPACK;
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        if (encoding == OBJ_ENCODING_SKIPLIST) {
            zs = zmalloc(sizeof(*zs));
            zs->dict = dictCreate(&zsetDictType);
            zs->zsl = zslCreate();
            dictExpand(zs->dict, cap);

            zbtreeIterator iter;
            const unsigned char *raw;
            size_t len;
            zbtreeIteratorStart(zobj->ptr, 0, &iter);
            while (zbtreeIteratorNext(&iter, 0, &raw, &len, &score)) {
                ele = sdsnewlen(raw, len);
                node = zslInsert(zs->zsl, score, ele);
                serverAssert(dictAdd(zs->dict, node, NULL) == DICT_OK);
                sdsfree(ele);
            }
            zbtreeFree(zobj->ptr);
            zobj->ptr = zs;
            zobj->encoding = OBJ_ENCODING_SKIPLIST;
            return;
        }

        if (encoding == OBJ_ENCODING_HASHPACK) {
            /* In order, so written in one pass, before the B+ tree goes. */
            hashpackBuilder *b = hashpackBuildStart(HASHPACK_ZSET, zbtreeLength(zobj->ptr));
            zbtreeIterator iter;
            const unsigned char *raw;
            size_t len;
            zbtreeIteratorStart(zobj->ptr, 0, &iter);
            while (zbtreeIteratorNext(&iter, 0, &raw, &len, &score))
                hashpackBuildAddScore(b, score, raw, len);
            unsigned char *zp = hashpackBuildFinish(b);
            zzpDebugVerify(zp);
            zbtreeFree(zobj->ptr);
            zobj->ptr = zp;
            zobj->encoding = OBJ_ENCODING_HASHPACK;
            return;
        }

        if (encoding != OBJ_ENCODING_LISTPACK)
            serverPanic("Unknown target encoding");

        unsigned char *zl = lpNew(0);
        zbtreeIterator iter;
        const unsigned char *raw;
        size_t len;
        zbtreeIteratorStart(zobj->ptr, 0, &iter);
        while (zbtreeIteratorNext(&iter, 0, &raw, &len, &score)) {
            ele = sdsnewlen(raw, len);
            zl = zzlInsertAt(zl, NULL, ele, score);
            sdsfree(ele);
        }
        zbtreeFree(zobj->ptr);
        zobj->ptr = zl;
        zobj->encoding = OBJ_ENCODING_LISTPACK;
    } else {
        serverPanic("Unknown sorted set encoding");
    }
}

/* Choose the best encoding after a sorted set was built in bulk. Small sets
 * take the small encoding (see zsetSmallEncoding()) and larger skiplist sets
 * become B+ trees. */
void zsetConvertAfterBulkInsert(robj *zobj, size_t maxelelen, size_t totelelen) {
    if (zobj->encoding == OBJ_ENCODING_LISTPACK ||
        zobj->encoding == OBJ_ENCODING_HASHPACK) return;
    unsigned long length = zsetLength(zobj);
    if (length <= server.zset_max_listpack_entries &&
        maxelelen <= server.zset_max_listpack_value &&
        lpSafeToAdd(NULL, totelelen))
    {
        zsetConvert(zobj,zsetSmallEncoding());
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zsetConvert(zobj,OBJ_ENCODING_BTREE);
    }
}

/* Return (by reference) the score of the specified member of the sorted set
 * storing it into *score. If the element does not exist C_ERR is returned
 * otherwise C_OK is returned and *score is correctly populated.
 * If 'zobj' or 'member' is NULL, C_ERR is returned. */
int zsetScore(robj *zobj, sds member, double *score) {
    if (!zobj || !member) return C_ERR;

    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        if (hashpackFindScore(zobj->ptr, (unsigned char *)member, sdslen(member), score) < 0) return C_ERR;
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        if (zzlFind(zobj->ptr, member, score) == NULL) return C_ERR;
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        dictEntry *de = dictFind(zs->dict, member);
        if (de == NULL) return C_ERR;
        zskiplistNode *znode = dictGetKey(de);
        *score = znode->score;
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        if (!zbtreeScore(zobj->ptr, member, score)) return C_ERR;
    } else {
        serverPanic("Unknown sorted set encoding");
    }
    return C_OK;
}

/* Add a new element or update the score of an existing element in a sorted
 * set, regardless of its encoding.
 *
 * The set of flags change the command behavior. 
 *
 * The input flags are the following:
 *
 * ZADD_INCR: Increment the current element score by 'score' instead of updating
 *            the current element score. If the element does not exist, we
 *            assume 0 as previous score.
 * ZADD_NX:   Perform the operation only if the element does not exist.
 * ZADD_XX:   Perform the operation only if the element already exist.
 * ZADD_GT:   Perform the operation on existing elements only if the new score is 
 *            greater than the current score.
 * ZADD_LT:   Perform the operation on existing elements only if the new score is 
 *            less than the current score.
 *
 * When ZADD_INCR is used, the new score of the element is stored in
 * '*newscore' if 'newscore' is not NULL.
 *
 * The returned flags are the following:
 *
 * ZADD_NAN:     The resulting score is not a number.
 * ZADD_ADDED:   The element was added (not present before the call).
 * ZADD_UPDATED: The element score was updated.
 * ZADD_NOP:     No operation was performed because of NX or XX.
 *
 * Return value:
 *
 * The function returns 1 on success, and sets the appropriate flags
 * ADDED or UPDATED to signal what happened during the operation (note that
 * none could be set if we re-added an element using the same score it used
 * to have, or in the case a zero increment is used).
 *
 * The function returns 0 on error, currently only when the increment
 * produces a NAN condition, or when the 'score' value is NAN since the
 * start.
 *
 * The command as a side effect of adding a new element may convert the sorted
 * set internal encoding from listpack to hashtable+skiplist.
 *
 * Memory management of 'ele':
 *
 * The function does not take ownership of the 'ele' SDS string, but copies
 * it if needed. */
int zsetAdd(robj *zobj, double score, sds ele, int in_flags, int *out_flags, double *newscore) {
    /* Turn options into simple to check vars. */
    int incr = (in_flags & ZADD_IN_INCR) != 0;
    int nx = (in_flags & ZADD_IN_NX) != 0;
    int xx = (in_flags & ZADD_IN_XX) != 0;
    int gt = (in_flags & ZADD_IN_GT) != 0;
    int lt = (in_flags & ZADD_IN_LT) != 0;
    *out_flags = 0; /* We'll return our response flags. */
    double curscore;

    /* NaN as input is an error regardless of all the other parameters. */
    if (isnan(score)) {
        *out_flags = ZADD_OUT_NAN;
        return 0;
    }

    /* Update the sorted set according to its encoding. */
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = zobj->ptr;
        /* Hashed once for the lookup and the insert. A member too long for a
         * hashpack isn't there and converts the set below, so it isn't hashed. */
        const size_t elelen = sdslen(ele);
        const unsigned char tag = elelen <= HASHPACK_MAX_LEN ?
                                  hashpackKeyTag(HASHPACK_ZSET, (unsigned char *)ele, elelen) : 0;
        long i = hashpackFindScoreTag(zp, (unsigned char *)ele, elelen, tag, &curscore);

        if (i >= 0) {
            if (nx) {
                *out_flags |= ZADD_OUT_NOP;
                return 1;
            }
            if (incr) {
                score += curscore;
                if (isnan(score)) {
                    *out_flags |= ZADD_OUT_NAN;
                    return 0;
                }
            }
            if ((lt && score >= curscore) || (gt && score <= curscore)) {
                *out_flags |= ZADD_OUT_NOP;
                return 1;
            }
            if (newscore) *newscore = score;
            /* Update in place, or move the member within the hashpack. */
            if (score != curscore) {
                zobj->ptr = hashpackUpdateScore(zp, i, score, NULL);
                zzpDebugVerify(zobj->ptr);
                *out_flags |= ZADD_OUT_UPDATED;
            }
            return 1;
        } else if (!xx) {
            /* Check the limits *before* inserting, like the listpack does. */
            if (hashpackCount(zp) + 1 > server.zset_max_listpack_entries ||
                sdslen(ele) > server.zset_max_listpack_value)
            {
                zsetConvertAndExpand(zobj, OBJ_ENCODING_BTREE, zsetLength(zobj) + 1);
            } else if (hashpackCount(zp) + 1 > HASHPACK_MAX_COUNT || sdslen(ele) > HASHPACK_MAX_LEN) {
                /* Within the listpack limits, which were raised past what a
                 * hashpack holds after this set was created: carry on as a
                 * listpack. */
                zsetConvert(zobj, OBJ_ENCODING_LISTPACK);
            } else {
                zobj->ptr = hashpackInsertSorted(zp, score, (unsigned char *)ele, elelen, tag);
                zzpDebugVerify(zobj->ptr);
                if (newscore) *newscore = score;
                *out_flags |= ZADD_OUT_ADDED;
                return 1;
            }
        } else {
            *out_flags |= ZADD_OUT_NOP;
            return 1;
        }
    }

    /* The hashpack block either returned or converted the key. */
    if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *eptr;

        if ((eptr = zzlFind(zobj->ptr,ele,&curscore)) != NULL) {
            /* NX? Return, same element already exists. */
            if (nx) {
                *out_flags |= ZADD_OUT_NOP;
                return 1;
            }

            /* Prepare the score for the increment if needed. */
            if (incr) {
                score += curscore;
                if (isnan(score)) {
                    *out_flags |= ZADD_OUT_NAN;
                    return 0;
                }
            }

            /* GT/LT? Only update if score is greater/less than current. */
            if ((lt && score >= curscore) || (gt && score <= curscore)) {
                *out_flags |= ZADD_OUT_NOP;
                return 1;
            }

            if (newscore) *newscore = score;

            /* Remove and re-insert when score changed. */
            if (score != curscore) {
                zobj->ptr = zzlDelete(zobj->ptr,eptr);
                zobj->ptr = zzlInsert(zobj->ptr,ele,score);
                *out_flags |= ZADD_OUT_UPDATED;
            }
            return 1;
        } else if (!xx) {
            /* check if the element is too large or the list
             * becomes too long *before* executing zzlInsert. */
            if (zzlLength(zobj->ptr)+1 > server.zset_max_listpack_entries ||
                sdslen(ele) > server.zset_max_listpack_value ||
                !lpSafeToAdd(zobj->ptr, sdslen(ele)))
            {
                zsetConvertAndExpand(zobj, OBJ_ENCODING_BTREE, zsetLength(zobj) + 1);
            } else {
                zobj->ptr = zzlInsert(zobj->ptr,ele,score);
                if (newscore) *newscore = score;
                *out_flags |= ZADD_OUT_ADDED;
                return 1;
            }
        } else {
            *out_flags |= ZADD_OUT_NOP;
            return 1;
        }
    }

    /* The listpack block either returned or converted the key. */
    if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        zskiplistNode *znode;
        dictEntry *de;
        dictEntryLink bucket, link;

        /* Use dictFindLink to find the element and get the bucket for potential insertion.
         * This avoids a second lookup in dictAdd() if the element doesn't exist. */
        link = dictFindLink(zs->dict, ele, &bucket);

        if (link != NULL) {
            /* Element exists - get the dictEntry from the link */
            de = *link;

            /* NX? Return, same element already exists. */
            if (nx) {
                *out_flags |= ZADD_OUT_NOP;
                return 1;
            }

            /* Get the node pointer from dict entry */
            znode = dictGetKey(de);
            curscore = znode->score;

            /* Prepare the score for the increment if needed. */
            if (incr) {
                score += curscore;
                if (isnan(score)) {
                    *out_flags |= ZADD_OUT_NAN;
                    return 0;
                }
            }

            /* GT/LT? Only update if score is greater/less than current. */
            if ((lt && score >= curscore) || (gt && score <= curscore)) {
                *out_flags |= ZADD_OUT_NOP;
                return 1;
            }

            if (newscore) *newscore = score;

            /* Remove and re-insert when score changes. */
            if (score != curscore) {
                zslUpdateScore(zs->zsl, znode, score);
                /* Note that we did not remove the original element from
                 * the hash table representing the sorted set, so we don't
                 * need to update the dict - the node pointer stays the same. */
                *out_flags |= ZADD_OUT_UPDATED;
            }
            return 1;
        } else if (!xx) {
            /* Element doesn't exist - create node with embedded sds and add to skiplist */
            znode = zslInsert(zs->zsl, score, ele);

            /* Add node pointer to dict using the bucket we already found */
            dictSetKeyAtLink(zs->dict, znode, &bucket, 1);

            *out_flags |= ZADD_OUT_ADDED;
            if (newscore) *newscore = score;
            return 1;
        } else {
            *out_flags |= ZADD_OUT_NOP;
            return 1;
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeSet *zs = zobj->ptr;
        zbtreeInsertPosition position;
        int exists = zbtreeFindForAdd(zs, ele, &curscore, &position);

        if (exists) {
            if (nx) {
                *out_flags |= ZADD_OUT_NOP;
                return 1;
            }
            if (incr) {
                score += curscore;
                if (isnan(score)) {
                    *out_flags |= ZADD_OUT_NAN;
                    return 0;
                }
            }
            if ((lt && score >= curscore) || (gt && score <= curscore)) {
                *out_flags |= ZADD_OUT_NOP;
                return 1;
            }
            if (newscore) *newscore = score;
            if (score != curscore) {
                zbtreeUpdateScore(zs, ele, score, &position);
                *out_flags |= ZADD_OUT_UPDATED;
            }
            return 1;
        } else if (!xx) {
            zbtreeInsertNew(zs, score, ele, &position);
            *out_flags |= ZADD_OUT_ADDED;
            if (newscore) *newscore = score;
            return 1;
        } else {
            *out_flags |= ZADD_OUT_NOP;
            return 1;
        }
    } else {
        serverPanic("Unknown sorted set encoding");
    }
    return 0; /* Never reached. */
}

/* Deletes the element 'ele' from the sorted set encoded as a skiplist+dict,
 * returning 1 if the element existed and was deleted, 0 otherwise (the
 * element was not there). It does not resize the dict after deleting the
 * element. */
static int zsetRemoveFromSkiplist(zset *zs, sds ele) {
    dictEntry *de;

    de = dictUnlink(zs->dict,ele);
    if (de != NULL) {
        /* Get the node and score in order to delete from the skiplist later. */
        zskiplistNode *znode = dictGetKey(de);

        /* Delete from the hash table and later from the skiplist.
         * Note that the order is important: deleting from the skiplist
         * actually releases the SDS string representing the element,
         * which is shared between the skiplist and the hash table, so
         * we need to delete from the skiplist as the final step. */
        dictFreeUnlinkedEntry(zs->dict,de);

        /* Delete from skiplist. */
        zslDelete(zs->zsl, znode);

        return 1;
    }

    return 0;
}

/* Delete the element 'ele' from the sorted set, returning 1 if the element
 * existed and was deleted, 0 otherwise (the element was not there). */
int zsetDel(robj *zobj, sds ele) {
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        long i = hashpackFind(HASHPACK_ZSET, zobj->ptr, (unsigned char *)ele, sdslen(ele), NULL);
        if (i >= 0) {
            zobj->ptr = hashpackDeleteRange(HASHPACK_ZSET, zobj->ptr, i, 1);
            zzpDebugVerify(zobj->ptr);
            return 1;
        }
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *eptr;

        if ((eptr = zzlFind(zobj->ptr,ele,NULL)) != NULL) {
            zobj->ptr = zzlDelete(zobj->ptr,eptr);
            return 1;
        }
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        if (zsetRemoveFromSkiplist(zs, ele)) {
            return 1;
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        return zbtreeDelete(zobj->ptr, ele);
    } else {
        serverPanic("Unknown sorted set encoding");
    }
    return 0; /* No such element found. */
}

/* Given a sorted set object returns the 0-based rank of the object or
 * -1 if the object does not exist.
 *
 * For rank we mean the position of the element in the sorted collection
 * of elements. So the first element has rank 0, the second rank 1, and so
 * forth up to length-1 elements.
 *
 * If 'reverse' is false, the rank is returned considering as first element
 * the one with the lowest score. Otherwise if 'reverse' is non-zero
 * the rank is computed considering as element with rank 0 the one with
 * the highest score. */
long zsetRank(robj *zobj, sds ele, int reverse, double *output_score) {
    unsigned long llen;
    unsigned long rank;

    llen = zsetLength(zobj);

    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        long i = hashpackFindScore(zobj->ptr, (unsigned char *)ele, sdslen(ele), output_score);
        if (i < 0) return -1;
        return reverse ? (long)(llen - 1 - i) : i;
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = zobj->ptr;
        unsigned char *eptr, *sptr;

        eptr = lpSeek(zl,0);
        serverAssert(eptr != NULL);
        sptr = lpNext(zl,eptr);
        serverAssert(sptr != NULL);
        const size_t ele_len = sdslen(ele);
        long long cached_val = 0;
        int cached_valid = 0;
        rank = 1;
        while(eptr != NULL) {
            if (lpCompare(eptr,(unsigned char*)ele,ele_len,&cached_val,&cached_valid))
                break;
            rank++;
            zzlNext(zl,&eptr,&sptr);
        }

        if (eptr != NULL) {
            if (output_score) 
                *output_score = zzlGetScore(sptr);
            if (reverse)
                return llen-rank;
            else
                return rank-1;
        } else {
            return -1;
        }
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        zskiplist *zsl = zs->zsl;
        dictEntry *de;

        de = dictFind(zs->dict,ele);
        if (de != NULL) {
            zskiplistNode *n = dictGetKey(de);
            rank = zslGetRankByNode(zsl, n);
            /* Existing elements always have a rank. */
            serverAssert(rank != 0);
            if (output_score)
                *output_score = n->score;
            if (reverse)
                return llen-rank;
            else
                return rank-1;
        } else {
            return -1;
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        return zbtreeRank(zobj->ptr, ele, reverse, output_score);
    } else {
        serverPanic("Unknown sorted set encoding");
    }
}

/* This is a helper function for the COPY command.
 * Duplicate a sorted set object, with the guarantee that the returned object
 * has the same encoding as the original one.
 *
 * The resulting object always has refcount set to 1 */
robj *zsetDup(robj *o) {
    robj *zobj;
    zset *zs;
    zset *new_zs;

    serverAssert(o->type == OBJ_ZSET);

    /* Create a new sorted set object that have the same encoding as the original object's encoding */
    if (o->encoding == OBJ_ENCODING_HASHPACK) {
        zobj = createObject(OBJ_ZSET, hashpackDup(o->ptr));
        zobj->encoding = OBJ_ENCODING_HASHPACK;
    } else if (o->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = o->ptr;
        size_t sz = lpBytes(zl);
        unsigned char *new_zl = zmalloc(sz);
        memcpy(new_zl, zl, sz);
        zobj = createObject(OBJ_ZSET, new_zl);
        zobj->encoding = OBJ_ENCODING_LISTPACK;
    } else if (o->encoding == OBJ_ENCODING_SKIPLIST) {
        zobj = createZsetObject();
        zs = o->ptr;
        new_zs = zobj->ptr;
        dictExpand(new_zs->dict,dictSize(zs->dict));
        zskiplist *zsl = zs->zsl;
        zskiplistNode *ln;
        sds ele;
        long llen = zsetLength(o);

        /* We copy the skiplist elements from the greatest to the
         * smallest (that's trivial since the elements are already ordered in
         * the skiplist): this improves the load process, since the next loaded
         * element will always be the smaller, so adding to the skiplist
         * will always immediately stop at the head, making the insertion
         * O(1) instead of O(log(N)). */
        ln = zsl->tail;
        while (llen--) {
            ele = zslGetNodeElement(ln);
            zskiplistNode *znode = zslInsert(new_zs->zsl,ln->score,ele);
            dictAdd(new_zs->dict, znode, NULL);
            ln = ln->backward;
        }
    } else if (o->encoding == OBJ_ENCODING_BTREE) {
        zobj = createObject(OBJ_ZSET, zbtreeDup(o->ptr));
        zobj->encoding = OBJ_ENCODING_BTREE;
    } else {
        serverPanic("Unknown sorted set encoding");
    }
    return zobj;
}

/* Create a new sds string from the listpack entry. */
sds zsetSdsFromListpackEntry(listpackEntry *e) {
    return e->sval ? sdsnewlen(e->sval, e->slen) : sdsfromlonglong(e->lval);
}

/* Reply with bulk string from the listpack entry. */
void zsetReplyFromListpackEntry(client *c, listpackEntry *e) {
    if (e->sval)
        addReplyBulkCBuffer(c, e->sval, e->slen);
    else
        addReplyBulkLongLong(c, e->lval);
}


/* Return random element from a non empty zset.
 * 'key' and 'val' will be set to hold the element.
 * The memory in `key` is not to be freed or modified by the caller.
 * 'score' can be NULL in which case it's not extracted. */
void zsetTypeRandomElement(robj *zsetobj, unsigned long zsetsize, listpackEntry *key, double *score) {
    if (zsetobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zsetobj->ptr;
        dictEntry *de = dictGetFairRandomKey(zs->dict);
        zskiplistNode *znode = dictGetKey(de);
        sds s = zslGetNodeElement(znode);
        key->sval = (unsigned char*)s;
        key->slen = sdslen(s);
        if (score) {
            *score = znode->score;
        }
    } else if (zsetobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = zsetobj->ptr;
        unsigned int i = randomULong() % zsetsize;
        unsigned int slen = 0;
        hashpackGetKey(HASHPACK_ZSET, zp, i, hashpackItemOffset(HASHPACK_ZSET, zp, i), &key->sval, &slen, &key->lval);
        key->slen = slen;
        if (score) *score = hashpackScoreAt(zp, i);
    } else if (zsetobj->encoding == OBJ_ENCODING_LISTPACK) {
        listpackEntry val;
        lpRandomPair(zsetobj->ptr, zsetsize, key, &val, 2);
        if (score) {
            if (val.sval) {
                *score = zzlStrtod(val.sval,val.slen);
            } else {
                *score = (double)val.lval;
            }
        }
    } else if (zsetobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeIterator iter;
        const unsigned char *ele;
        size_t len;
        unsigned long rank = randomULong() % zsetsize;
        serverAssert(zbtreeIteratorSeekRank(zsetobj->ptr, rank, &iter));
        serverAssert(zbtreeIteratorNext(&iter, 0, &ele, &len, score));
        key->sval = (unsigned char *)ele;
        key->slen = len;
    } else {
        serverPanic("Unknown zset encoding");
    }
}

static int zsetGetPositionOrReply(client *c, robj *arg, int *where) {
    if (!strcasecmp(arg->ptr, "MIN")) {
        *where = ZSET_MIN;
    } else if (!strcasecmp(arg->ptr, "MAX")) {
        *where = ZSET_MAX;
    } else {
        addReplyErrorObject(c, shared.syntaxerr);
        return C_ERR;
    }
    return C_OK;
}

/*-----------------------------------------------------------------------------
 * Sorted set commands
 *----------------------------------------------------------------------------*/

/* This generic command implements both ZADD and ZINCRBY. */
void zaddGenericCommand(client *c, int flags) {
    static char *nanerr = "resulting score is not a number (NaN)";
    robj *key = c->argv[1];
    robj *zobj;
    sds ele;
    size_t oldsize = 0;
    double score = 0, *scores = NULL;
    int j, elements, ch = 0;
    int scoreidx = 0;
    /* The following vars are used in order to track what the command actually
     * did during the execution, to reply to the client and to trigger the
     * notification of keyspace change. */
    int added = 0;      /* Number of new elements added. */
    int updated = 0;    /* Number of elements with updated score. */
    int processed = 0;  /* Number of elements processed, may remain zero with
                           options like XX. */
    int converted = 0;  /* This command converted the zset to a B+ tree. */

    /* Parse options. At the end 'scoreidx' is set to the argument position
     * of the score of the first score-element pair. */
    scoreidx = 2;
    while(scoreidx < c->argc) {
        char *opt = c->argv[scoreidx]->ptr;
        if (!strcasecmp(opt,"nx")) flags |= ZADD_IN_NX;
        else if (!strcasecmp(opt,"xx")) flags |= ZADD_IN_XX;
        else if (!strcasecmp(opt,"ch")) ch = 1; /* Return num of elements added or updated. */
        else if (!strcasecmp(opt,"incr")) flags |= ZADD_IN_INCR;
        else if (!strcasecmp(opt,"gt")) flags |= ZADD_IN_GT;
        else if (!strcasecmp(opt,"lt")) flags |= ZADD_IN_LT;
        else break;
        scoreidx++;
    }

    /* Turn options into simple to check vars. */
    int incr = (flags & ZADD_IN_INCR) != 0;
    int nx = (flags & ZADD_IN_NX) != 0;
    int xx = (flags & ZADD_IN_XX) != 0;
    int gt = (flags & ZADD_IN_GT) != 0;
    int lt = (flags & ZADD_IN_LT) != 0;

    /* After the options, we expect to have an even number of args, since
     * we expect any number of score-element pairs. */
    elements = c->argc-scoreidx;
    if (elements % 2 || !elements) {
        addReplyErrorObject(c,shared.syntaxerr);
        return;
    }
    elements /= 2; /* Now this holds the number of score-element pairs. */

    /* Check for incompatible options. */
    if (nx && xx) {
        addReplyError(c,
            "XX and NX options at the same time are not compatible");
        return;
    }
    
    if ((gt && nx) || (lt && nx) || (gt && lt)) {
        addReplyError(c,
            "GT, LT, and/or NX options at the same time are not compatible");
        return;
    }
    /* Note that XX is compatible with either GT or LT */

    if (incr && elements > 1) {
        addReplyError(c,
            "INCR option supports a single increment-element pair");
        return;
    }

    /* Start parsing all the scores, we need to emit any syntax error
     * before executing additions to the sorted set, as the command should
     * either execute fully or nothing at all. */
    scores = zmalloc(sizeof(double)*elements);
    for (j = 0; j < elements; j++) {
        if (getDoubleFromObjectOrReply(c,c->argv[scoreidx+j*2],&scores[j],NULL)
            != C_OK) goto cleanup;
    }

    /* Lookup the key and create the sorted set if does not exist. */
    zobj = lookupKeyWrite(c->db,key);
    if (checkType(c,zobj,OBJ_ZSET)) goto cleanup;
    if (zobj == NULL) {
        if (xx) goto reply_to_client; /* No key + XX option: nothing to do. */
        robj *o = zsetTypeCreate(elements, sdslen(c->argv[scoreidx + 1]->ptr));
        zobj = dbAdd(c->db,key,&o);
    } else {
        if (server.memory_tracking_enabled)
            oldsize = kvobjAllocSize(zobj);
        converted = zsetTypeMaybeConvert(zobj, elements);
        if (server.memory_tracking_enabled)
            updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
    }

    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(zobj);
    unsigned long llen = zsetLength(zobj);
    for (j = 0; j < elements; j++) {
        double newscore;
        score = scores[j];
        int retflags = 0;

        ele = c->argv[scoreidx+1+j*2]->ptr;
        int retval = zsetAdd(zobj, score, ele, flags, &retflags, &newscore);
        if (retval == 0) {
            addReplyError(c,nanerr);
            if (server.memory_tracking_enabled)
                updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
            goto cleanup;
        }
        if (retflags & ZADD_OUT_ADDED) added++;
        if (retflags & ZADD_OUT_UPDATED) updated++;
        if (!(retflags & ZADD_OUT_NOP)) processed++;
        score = newscore;
    }
    /* The index was presized for every pair. Release what repeated or
     * skipped pairs left unused. */
    if (converted) zbtreeShrinkToFit(zobj->ptr);
    server.dirty += (added+updated);
    if (server.memory_tracking_enabled)
        updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
    updateKeysizesHist(c->db, OBJ_ZSET, llen, llen+added);

reply_to_client:
    if (incr) { /* ZINCRBY or INCR option. */
        if (processed)
            addReplyDouble(c,score);
        else
            addReplyNull(c);
    } else { /* ZADD. */
        addReplyLongLong(c,ch ? added+updated : added);
    }

cleanup:
    zfree(scores);
    if (added || updated) {
        keyModified(c,c->db,key,zobj,1);
        notifyKeyspaceEvent(NOTIFY_ZSET,
            incr ? "zincr" : "zadd", key, c->db->id);
    }
}

void zaddCommand(client *c) {
    zaddGenericCommand(c,ZADD_IN_NONE);
}

void zincrbyCommand(client *c) {
    zaddGenericCommand(c,ZADD_IN_INCR);
}

void zremCommand(client *c) {
    robj *key = c->argv[1];
    int deleted = 0, keyremoved = 0, j;
    size_t oldsize = 0;

    kvobj *zobj = lookupKeyWriteOrReply(c, key, shared.czero); 
    if (zobj == NULL || checkType(c,zobj,OBJ_ZSET)) return;

    int64_t oldlen = (int64_t) zsetLength(zobj);
    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(zobj);
    if (zobj->encoding == OBJ_ENCODING_SKIPLIST)
        dictPauseAutoResize(((zset*)zobj->ptr)->dict);
    for (j = 2; j < c->argc; j++) {
        if (zsetDel(zobj, c->argv[j]->ptr)) deleted++;
        if (zsetLength(zobj) == 0) {
            if (server.memory_tracking_enabled)
                updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
            /* Del key but don't update KEYSIZES. Else it will decr wrong bin in histogram */
            dbDeleteSkipKeysizesUpdate(c->db, key);
            keyremoved = 1;
            break;
        }
    }
    if (!keyremoved && zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        dictResumeAutoResize(((zset*)zobj->ptr)->dict);
        dictShrinkIfNeeded(((zset*)zobj->ptr)->dict);
    }

    if (server.memory_tracking_enabled && !keyremoved)
        updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
    if (deleted) {
        int64_t newlen = oldlen - deleted;
        notifyKeyspaceEvent(NOTIFY_ZSET,"zrem",key,c->db->id);
        if (keyremoved) {
            notifyKeyspaceEvent(NOTIFY_GENERIC, "del", key, c->db->id);
            newlen = -1; /* means key got deleted */
        }

        updateKeysizesHist(c->db, OBJ_ZSET, oldlen, newlen);
        keyModified(c, c->db, key, keyremoved ? NULL : zobj, 1);
        server.dirty += deleted;
    }
    addReplyLongLong(c,deleted);
}

typedef enum {
    ZRANGE_AUTO = 0,
    ZRANGE_RANK,
    ZRANGE_SCORE,
    ZRANGE_LEX,
} zrange_type;

/* Implements ZREMRANGEBYRANK, ZREMRANGEBYSCORE, ZREMRANGEBYLEX commands. */
void zremrangeGenericCommand(client *c, zrange_type rangetype) {
    robj *key = c->argv[1];
    int keyremoved = 0;
    unsigned long deleted = 0;
    zrangespec range;
    zlexrangespec lexrange;
    long start, end, llen;
    char *notify_type = NULL;
    size_t oldsize = 0;

    /* Step 1: Parse the range. */
    if (rangetype == ZRANGE_RANK) {
        notify_type = "zremrangebyrank";
        if ((getLongFromObjectOrReply(c,c->argv[2],&start,NULL) != C_OK) ||
            (getLongFromObjectOrReply(c,c->argv[3],&end,NULL) != C_OK))
            return;
    } else if (rangetype == ZRANGE_SCORE) {
        notify_type = "zremrangebyscore";
        if (zslParseRange(c->argv[2],c->argv[3],&range) != C_OK) {
            addReplyError(c,"min or max is not a float");
            return;
        }
    } else if (rangetype == ZRANGE_LEX) {
        notify_type = "zremrangebylex";
        if (zslParseLexRange(c->argv[2],c->argv[3],&lexrange) != C_OK) {
            addReplyError(c,"min or max not valid string range item");
            return;
        }
    } else {
        serverPanic("unknown rangetype %d", (int)rangetype);
    }

    /* Step 2: Lookup & range sanity checks if needed. */
    kvobj *zobj = lookupKeyWriteOrReply(c, key, shared.czero);
    if (zobj == NULL || checkType(c, zobj, OBJ_ZSET)) goto cleanup;

    if (rangetype == ZRANGE_RANK) {
        /* Sanitize indexes. */
        llen = zsetLength(zobj);
        if (start < 0) start = llen+start;
        if (end < 0) end = llen+end;
        if (start < 0) start = 0;

        /* Invariant: start >= 0, so this test will be true when end < 0.
         * The range is empty when start > end or start >= length. */
        if (start > end || start >= llen) {
            addReply(c,shared.czero);
            goto cleanup;
        }
        if (end >= llen) end = llen-1;
    }

    /* Step 3: Perform the range deletion operation. */
    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(zobj);
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = zobj->ptr;
        long first = -1;
        switch(rangetype) {
        case ZRANGE_AUTO:
        case ZRANGE_RANK:
            first = start;
            deleted = end - start + 1;
            break;
        case ZRANGE_SCORE: {
            unsigned int f;
            deleted = zzpScoreRangeCount(zp, &range, &f);
            first = f;
            break;
        }
        case ZRANGE_LEX:
            first = zzpFirstInLexRange(zp, &lexrange);
            if (first >= 0) deleted = zzpLexRunLength(zp, first, &lexrange);
            break;
        }
        if (deleted) {
            zobj->ptr = hashpackDeleteRange(HASHPACK_ZSET, zp, first, deleted);
            zzpDebugVerify(zobj->ptr);
        }
        if (hashpackCount(zobj->ptr) == 0) {
            if (server.memory_tracking_enabled)
                updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
            dbDeleteSkipKeysizesUpdate(c->db, key);
            keyremoved = 1;
        }
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        switch(rangetype) {
        case ZRANGE_AUTO:
        case ZRANGE_RANK:
            zobj->ptr = zzlDeleteRangeByRank(zobj->ptr,start+1,end+1,&deleted);
            break;
        case ZRANGE_SCORE:
            zobj->ptr = zzlDeleteRangeByScore(zobj->ptr,&range,&deleted);
            break;
        case ZRANGE_LEX:
            zobj->ptr = zzlDeleteRangeByLex(zobj->ptr,&lexrange,&deleted);
            break;
        }
        if (zzlLength(zobj->ptr) == 0) {
            if (server.memory_tracking_enabled)
                updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
            dbDeleteSkipKeysizesUpdate(c->db, key);
            keyremoved = 1;
        }
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        dictPauseAutoResize(zs->dict);
        switch(rangetype) {
        case ZRANGE_AUTO:
        case ZRANGE_RANK:
            deleted = zslDeleteRangeByRank(zs->zsl,start+1,end+1,zs->dict);
            break;
        case ZRANGE_SCORE:
            deleted = zslDeleteRangeByScore(zs->zsl,&range,zs->dict);
            break;
        case ZRANGE_LEX:
            deleted = zslDeleteRangeByLex(zs->zsl,&lexrange,zs->dict);
            break;
        }
        dictResumeAutoResize(zs->dict);
        if (dictSize(zs->dict) == 0) {
            if (server.memory_tracking_enabled)
                updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
            dbDeleteSkipKeysizesUpdate(c->db, key);
            keyremoved = 1;
        } else {
            dictShrinkIfNeeded(zs->dict);
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeSet *zs = zobj->ptr;
        switch(rangetype) {
        case ZRANGE_AUTO:
        case ZRANGE_RANK:
            deleted = zbtreeDeleteRangeByRank(zs, start, end);
            break;
        case ZRANGE_SCORE:
            deleted = zbtreeDeleteRangeByScore(zs, range.min, range.minex, range.max, range.maxex);
            break;
        case ZRANGE_LEX: {
            zbtreeIterator first_iter, last_iter;
            unsigned long first, last;
            if (zbtreeIteratorSeekLex(zs, lexrange.min, lexrange.minex, 0, &first_iter, &first) &&
                zbtreeIteratorSeekLex(zs, lexrange.max, lexrange.maxex, 1, &last_iter, &last) &&
                last >= first)
            {
                deleted = zbtreeDeleteRangeByRank(zs, first, last);
            }
            break;
        }
        }
        if (zbtreeLength(zs) == 0) {
            if (server.memory_tracking_enabled)
                updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
            dbDeleteSkipKeysizesUpdate(c->db, key);
            keyremoved = 1;
        }
    } else {
        serverPanic("Unknown sorted set encoding");
    }

    /* Step 4: Notifications and reply. */
    if (server.memory_tracking_enabled && !keyremoved)
        updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
    if (deleted) {
        int64_t  oldlen, newlen;
        keyModified(c,c->db,key,NULL,1);
        notifyKeyspaceEvent(NOTIFY_ZSET,notify_type,key,c->db->id);
        if (keyremoved) {
            notifyKeyspaceEvent(NOTIFY_GENERIC, "del", key, c->db->id);
            newlen = -1;
            oldlen = deleted;
        } else {
            newlen = zsetLength(zobj);
            oldlen = newlen + deleted;
        }
        updateKeysizesHist(c->db, OBJ_ZSET, oldlen, newlen);
    }
    server.dirty += deleted;
    addReplyLongLong(c,deleted);

cleanup:
    if (rangetype == ZRANGE_LEX) zslFreeLexRange(&lexrange);
}

void zremrangebyrankCommand(client *c) {
    zremrangeGenericCommand(c,ZRANGE_RANK);
}

void zremrangebyscoreCommand(client *c) {
    zremrangeGenericCommand(c,ZRANGE_SCORE);
}

void zremrangebylexCommand(client *c) {
    zremrangeGenericCommand(c,ZRANGE_LEX);
}

/* Unified iterator source for set operations (ZUNION/ZINTER/ZDIFF).
 * Provides polymorphic iteration over sets and sorted sets with different encodings. */
typedef struct {
    robj *subject;
    int type; /* Set, sorted set */
    int encoding;
    double weight;
    size_t oldsize;
    int noscore; /* Skip B+ tree score decoding when reading this input. */

    union {
        /* Set iterators. */
        union _iterset {
            struct {
                intset *is;
                int ii;
            } is;
            struct {
                dict *dict;
                dictIterator *di;
                dictEntry *de;
            } ht;
            struct {
                unsigned char *lp;
                unsigned char *p;
            } lp;
        } set;

        /* Sorted set iterators. */
        union _iterzset {
            struct {
                unsigned char *zl;
                unsigned char *eptr, *sptr;
            } zl;
            struct {
                unsigned char *zp;
                hashpackPos pos;
                int valid;
            } zp;
            struct {
                zset *zs;
                zskiplistNode *node;
            } sl;
            struct {
                zbtreeIterator iter;
            } bt;
        } zset;
    } iter;
} zsetopsrc;


/* Use dirty flags for pointers that need to be cleaned up in the next
 * iteration over the zsetopval. The dirty flag for the long long value is
 * special, since long long values don't need cleanup. Instead, it means that
 * we already checked that "ell" holds a long long, or tried to convert another
 * representation into a long long value. When this was successful,
 * OPVAL_VALID_LL is set as well. */
#define OPVAL_DIRTY_SDS 1
#define OPVAL_DIRTY_LL 2
#define OPVAL_VALID_LL 4
#define OPVAL_VALID_HASH 8

/* Store value retrieved from the iterator. */
typedef struct {
    int flags;
    uint32_t hash; /* B+ tree member hash, valid with OPVAL_VALID_HASH. */
    unsigned char _buf[32]; /* Private buffer. */
    sds ele;
    unsigned char *estr;
    size_t elen;
    long long ell;
    double score;
} zsetopval;

/* zuiNext() clears a zsetopval per member, so keep it small. */
static_assert(sizeof(zsetopval) <= 80, "zsetopval grew past 80 bytes");

typedef union _iterset iterset;
typedef union _iterzset iterzset;

void zuiInitIterator(zsetopsrc *op) {
    if (op->subject == NULL)
        return;

    if (op->type == OBJ_SET) {
        iterset *it = &op->iter.set;
        if (op->encoding == OBJ_ENCODING_INTSET) {
            it->is.is = op->subject->ptr;
            it->is.ii = 0;
        } else if (op->encoding == OBJ_ENCODING_HT) {
            it->ht.dict = op->subject->ptr;
            it->ht.di = dictGetIterator(op->subject->ptr);
            it->ht.de = dictNext(it->ht.di);
        } else if (op->encoding == OBJ_ENCODING_LISTPACK) {
            it->lp.lp = op->subject->ptr;
            it->lp.p = lpFirst(it->lp.lp);
        } else if (op->encoding == OBJ_ENCODING_LISTPACK_EX) {
            /* (member, ttl) pairs. The sets with a ttl are refused before. */
            it->lp.lp = setListpackExGetLp(op->subject);
            it->lp.p = lpFirst(it->lp.lp);
        } else {
            serverPanic("Unknown set encoding");
        }
    } else if (op->type == OBJ_ZSET) {
        /* Sorted sets are traversed in reverse order to optimize for
         * the insertion of the elements in a new list as in
         * ZDIFF/ZINTER/ZUNION */
        iterzset *it = &op->iter.zset;
        if (op->encoding == OBJ_ENCODING_HASHPACK) {
            unsigned char *zp = op->subject->ptr;
            unsigned int n = hashpackCount(zp);
            it->zp.zp = zp;
            it->zp.valid = n > 0;
            if (n > 0) hashpackPosSeek(HASHPACK_ZSET, zp, n - 1, &it->zp.pos);
        } else if (op->encoding == OBJ_ENCODING_LISTPACK) {
            it->zl.zl = op->subject->ptr;
            it->zl.eptr = lpSeek(it->zl.zl,-2);
            if (it->zl.eptr != NULL) {
                it->zl.sptr = lpNext(it->zl.zl,it->zl.eptr);
                serverAssert(it->zl.sptr != NULL);
            }
        } else if (op->encoding == OBJ_ENCODING_SKIPLIST) {
            it->sl.zs = op->subject->ptr;
            it->sl.node = it->sl.zs->zsl->tail;
        } else if (op->encoding == OBJ_ENCODING_BTREE) {
            zbtreeIteratorStart(op->subject->ptr, 1, &it->bt.iter);
        } else {
            serverPanic("Unknown sorted set encoding");
        }
    } else {
        serverPanic("Unsupported type");
    }
}

void zuiClearIterator(zsetopsrc *op) {
    if (op->subject == NULL)
        return;

    if (op->type == OBJ_SET) {
        iterset *it = &op->iter.set;
        if (op->encoding == OBJ_ENCODING_INTSET) {
            UNUSED(it); /* skip */
        } else if (op->encoding == OBJ_ENCODING_HT) {
            dictReleaseIterator(it->ht.di);
        } else if (op->encoding == OBJ_ENCODING_LISTPACK ||
                   op->encoding == OBJ_ENCODING_LISTPACK_EX) {
            UNUSED(it);
        } else {
            serverPanic("Unknown set encoding");
        }
    } else if (op->type == OBJ_ZSET) {
        iterzset *it = &op->iter.zset;
        if (op->encoding == OBJ_ENCODING_LISTPACK ||
            op->encoding == OBJ_ENCODING_HASHPACK) {
            UNUSED(it); /* skip */
        } else if (op->encoding == OBJ_ENCODING_SKIPLIST) {
            UNUSED(it); /* skip */
        } else if (op->encoding == OBJ_ENCODING_BTREE) {
            UNUSED(it); /* skip */
        } else {
            serverPanic("Unknown sorted set encoding");
        }
    } else {
        serverPanic("Unsupported type");
    }
}

void zuiDiscardDirtyValue(zsetopval *val) {
    if (val->flags & OPVAL_DIRTY_SDS) {
        sdsfree(val->ele);
        val->ele = NULL;
        val->flags &= ~OPVAL_DIRTY_SDS;
    }
}

unsigned long zuiLength(zsetopsrc *op) {
    if (op->subject == NULL)
        return 0;

    if (op->type == OBJ_SET) {
        return setTypeSize(op->subject);
    } else if (op->type == OBJ_ZSET) {
        if (op->encoding == OBJ_ENCODING_HASHPACK) {
            return hashpackCount(op->subject->ptr);
        } else if (op->encoding == OBJ_ENCODING_LISTPACK) {
            return zzlLength(op->subject->ptr);
        } else if (op->encoding == OBJ_ENCODING_SKIPLIST) {
            zset *zs = op->subject->ptr;
            return zs->zsl->length;
        } else if (op->encoding == OBJ_ENCODING_BTREE) {
            return zbtreeLength(op->subject->ptr);
        } else {
            serverPanic("Unknown sorted set encoding");
        }
    } else {
        serverPanic("Unsupported type");
    }
}

/* Check if the current value is valid. If so, store it in the passed structure
 * and move to the next element. If not valid, this means we have reached the
 * end of the structure and can abort. */
int zuiNext(zsetopsrc *op, zsetopval *val) {
    if (op->subject == NULL)
        return 0;

    zuiDiscardDirtyValue(val);

    memset(val,0,sizeof(zsetopval));

    if (op->type == OBJ_SET) {
        iterset *it = &op->iter.set;
        if (op->encoding == OBJ_ENCODING_INTSET) {
            int64_t ell;

            if (!intsetGet(it->is.is,it->is.ii,&ell))
                return 0;
            val->ell = ell;
            val->score = 1.0;

            /* Move to next element. */
            it->is.ii++;
        } else if (op->encoding == OBJ_ENCODING_HT) {
            if (it->ht.de == NULL)
                return 0;
            val->ele = dictGetKey(it->ht.de);
            val->score = 1.0;

            /* Move to next element. */
            it->ht.de = dictNext(it->ht.di);
        } else if (op->encoding == OBJ_ENCODING_LISTPACK) {
            if (it->lp.p == NULL)
                return 0;
            unsigned int len = 0;
            val->estr = lpGetValue(it->lp.p, &len, &val->ell);
            val->elen = len;
            val->score = 1.0;

            /* Move to next element. */
            it->lp.p = lpNext(it->lp.lp, it->lp.p);
        } else if (op->encoding == OBJ_ENCODING_LISTPACK_EX) {
            if (it->lp.p == NULL)
                return 0;
            unsigned int len = 0;
            val->estr = lpGetValue(it->lp.p, &len, &val->ell);
            val->elen = len;
            val->score = 1.0;

            /* Move to next element, skipping its ttl. */
            it->lp.p = lpNext(it->lp.lp, lpNext(it->lp.lp, it->lp.p));
        } else {
            serverPanic("Unknown set encoding");
        }
    } else if (op->type == OBJ_ZSET) {
        iterzset *it = &op->iter.zset;
        if (op->encoding == OBJ_ENCODING_HASHPACK) {
            if (!it->zp.valid) return 0;
            unsigned int len = 0;
            zzpGetMember(it->zp.zp, &it->zp.pos, &val->estr, &len, &val->ell);
            val->elen = len;
            if (!op->noscore) val->score = hashpackScoreAt(it->zp.zp, it->zp.pos.idx);

            /* Move to next element (going backwards, see zuiInitIterator). */
            if (it->zp.pos.idx == 0)
                it->zp.valid = 0;
            else
                hashpackPosPrev(HASHPACK_ZSET, it->zp.zp, &it->zp.pos);
        } else if (op->encoding == OBJ_ENCODING_LISTPACK) {
            /* No need to check both, but better be explicit. */
            if (it->zl.eptr == NULL || it->zl.sptr == NULL)
                return 0;
            unsigned int len = 0;
            val->estr = lpGetValue(it->zl.eptr,&len,&val->ell);
            val->elen = len;
            val->score = zzlGetScore(it->zl.sptr);

            /* Move to next element (going backwards, see zuiInitIterator). */
            zzlPrev(it->zl.zl,&it->zl.eptr,&it->zl.sptr);
        } else if (op->encoding == OBJ_ENCODING_SKIPLIST) {
            if (it->sl.node == NULL)
                return 0;
            val->ele = zslGetNodeElement(it->sl.node);
            val->score = it->sl.node->score;

            /* Move to next element. (going backwards, see zuiInitIterator) */
            it->sl.node = it->sl.node->backward;
        } else if (op->encoding == OBJ_ENCODING_BTREE) {
            const unsigned char *ele;
            size_t len;
            if (!zbtreeIteratorNext(&it->bt.iter, 1, &ele, &len,
                                    op->noscore ? NULL : &val->score))
                return 0;
            val->estr = (unsigned char *)ele;
            val->elen = len;
        } else {
            serverPanic("Unknown sorted set encoding");
        }
    } else {
        serverPanic("Unsupported type");
    }
    return 1;
}

int zuiLongLongFromValue(zsetopval *val) {
    if (!(val->flags & OPVAL_DIRTY_LL)) {
        val->flags |= OPVAL_DIRTY_LL;

        if (val->ele != NULL) {
            if (string2ll(val->ele,sdslen(val->ele),&val->ell))
                val->flags |= OPVAL_VALID_LL;
        } else if (val->estr != NULL) {
            if (string2ll((char*)val->estr,val->elen,&val->ell))
                val->flags |= OPVAL_VALID_LL;
        } else {
            /* The long long was already set, flag as valid. */
            val->flags |= OPVAL_VALID_LL;
        }
    }
    return val->flags & OPVAL_VALID_LL;
}

sds zuiSdsFromValue(zsetopval *val) {
    if (val->ele == NULL) {
        if (val->estr != NULL) {
            val->ele = sdsnewlen((char*)val->estr,val->elen);
        } else {
            val->ele = sdsfromlonglong(val->ell);
        }
        val->flags |= OPVAL_DIRTY_SDS;
    }
    return val->ele;
}

/* This is different from zuiSdsFromValue since returns a new SDS string
 * which is up to the caller to free. */
sds zuiNewSdsFromValue(zsetopval *val) {
    if (val->flags & OPVAL_DIRTY_SDS) {
        /* We have already one to return! */
        sds ele = val->ele;
        val->flags &= ~OPVAL_DIRTY_SDS;
        val->ele = NULL;
        return ele;
    } else if (val->ele) {
        return sdsdup(val->ele);
    } else if (val->estr) {
        return sdsnewlen((char*)val->estr,val->elen);
    } else {
        return sdsfromlonglong(val->ell);
    }
}

static inline int zuiBufferFromValue(zsetopval *val) {
    if (val->estr == NULL) {
        if (val->ele != NULL) {
            val->elen = sdslen(val->ele);
            val->estr = (unsigned char*)val->ele;
        } else {
            val->elen = ll2string((char*)val->_buf,sizeof(val->_buf),val->ell);
            val->estr = val->_buf;
        }
    }
    return 1;
}

/* Return the member hash of the value, computing it on first use. */
static inline uint32_t zuiMemberHash(zsetopval *val) {
    if (!(val->flags & OPVAL_VALID_HASH)) {
        zuiBufferFromValue(val);
        val->hash = zbtreeMemberHash(val->estr, val->elen);
        val->flags |= OPVAL_VALID_HASH;
    }
    return val->hash;
}

/* Find value pointed to by val in the source pointer to by op. When found,
 * return 1 and store its score in *score, unless score is NULL. Return 0
 * otherwise. With 'reuse_hash', compute the member hash on first use and
 * cache it in 'val' for the other inputs. */
int zuiFind(zsetopsrc *op, zsetopval *val, double *score, int reuse_hash) {
    if (op->subject == NULL)
        return 0;

    if (op->type == OBJ_SET) {
        char *str = val->ele ? val->ele : (char *)val->estr;
        size_t len = val->ele ? sdslen(val->ele) : val->elen;
        if (setTypeIsMemberAux(op->subject, str, len, val->ell, val->ele != NULL)) {
            if (score) *score = 1.0;
            return 1;
        } else {
            return 0;
        }
    } else if (op->type == OBJ_ZSET) {
        if (op->encoding == OBJ_ENCODING_BTREE) {
            zuiBufferFromValue(val);
            if (reuse_hash) {
                uint32_t hash = zuiMemberHash(val);
                return zbtreeScoreRawWithHash(op->subject->ptr, hash,
                                              val->estr, val->elen, score);
            }
            return zbtreeScoreRaw(op->subject->ptr, val->estr, val->elen,
                                  score);
        }

        if (op->encoding == OBJ_ENCODING_HASHPACK) {
            /* A hashpack compares raw bytes, so there is no sds to build. */
            zuiBufferFromValue(val);
            return hashpackFindScore(op->subject->ptr, val->estr, val->elen, score) >= 0;
        }

        zuiSdsFromValue(val);

        if (op->encoding == OBJ_ENCODING_LISTPACK) {
            if (zzlFind(op->subject->ptr,val->ele,score) != NULL) {
                /* Score is already set by zzlFind. */
                return 1;
            } else {
                return 0;
            }
        } else if (op->encoding == OBJ_ENCODING_SKIPLIST) {
            zset *zs = op->subject->ptr;
            dictEntry *de;
            if ((de = dictFind(zs->dict,val->ele)) != NULL) {
                zskiplistNode *znode = dictGetKey(de);
                if (score) *score = znode->score;
                return 1;
            } else {
                return 0;
            }
        } else {
            serverPanic("Unknown sorted set encoding");
        }
    } else {
        serverPanic("Unsupported type");
    }
}

/* Add a member that is present in every input to the intersection. */
static inline void zinterAddResult(zset *dstzset, zsetopval *val, double score,
                                   size_t *totelelen, size_t *maxelelen)
{
    sds tmp = zuiNewSdsFromValue(val);
    zskiplistNode *znode = zslInsert(dstzset->zsl, score, tmp);
    dictAdd(dstzset->dict, znode, NULL);
    *totelelen += sdslen(tmp);
    if (sdslen(tmp) > *maxelelen) *maxelelen = sdslen(tmp);
    sdsfree(tmp); /* zslInsert copied it, we can free our copy */
}

/* Members looked up together when intersecting B+ tree inputs. */
#define ZINTER_BATCH 8
static_assert(ZINTER_BATCH <= ZBT_SCORE_BATCH_SIZE, "Batch too large");

/* Batch only when every input after the first is a B+ tree and not the input
 * being iterated. As in the member-by-member loop, the iterated sorted set is
 * never looked up, because a lookup can advance its index resize. */
static int zinterCanBatch(zsetopsrc *src, long setnum) {
    for (long j = 1; j < setnum; j++) {
        if (src[j].subject == NULL || src[j].type != OBJ_ZSET ||
            src[j].encoding != OBJ_ENCODING_BTREE ||
            src[j].subject == src[0].subject)
        {
            return 0;
        }
    }
    return setnum > 1;
}

int zuiCompareByCardinality(const void *s1, const void *s2) {
    unsigned long first = zuiLength((zsetopsrc*)s1);
    unsigned long second = zuiLength((zsetopsrc*)s2);
    if (first > second) return 1;
    if (first < second) return -1;
    return 0;
}

/* An unlinked zskiplistNode plus the member hash ZUNIONSTORE's UNION path
 * already computed for its dict lookup -- carried through to a direct-to-
 * B+tree bulk build so zbtreeInsertNewAppendWithHash() doesn't need to
 * recompute it. */
typedef struct {
    zskiplistNode *node;
    uint32_t hash;
} zsetUnionMember;

/* Orders zsetUnionMembers the same way zslInsert() and the B+tree both order
 * entries: by score, then by member (sdscmp, matching zbtCompareElements()
 * in zset_btree.c byte-for-byte). Used to bulk-sort ZUNIONSTORE's result
 * dict before a direct-to-B+tree build. */
static int zsetUnionMemberScoreCompare(const void *a, const void *b) {
    const zskiplistNode *na = ((const zsetUnionMember *)a)->node;
    const zskiplistNode *nb = ((const zsetUnionMember *)b)->node;
    if (na->score < nb->score) return -1;
    if (na->score > nb->score) return 1;
    return sdscmp(zslGetNodeElement(na), zslGetNodeElement(nb));
}

static int zuiCompareByRevCardinality(const void *s1, const void *s2) {
    return zuiCompareByCardinality(s1, s2) * -1;
}

#define REDIS_AGGR_SUM 1
#define REDIS_AGGR_MIN 2
#define REDIS_AGGR_MAX 3
#define REDIS_AGGR_COUNT 4

/* Return the weighted contribution of a single sorted set member.
 * For COUNT aggregation the actual score is irrelevant — each member
 * contributes its set's weight (i.e. "one occurrence worth <weight>").
 * For all other aggregation modes the contribution is weight * score. */
inline static double zuiWeightedScore(double score, double weight, int aggregate) {
    return (aggregate == REDIS_AGGR_COUNT) ? weight : weight * score;
}

inline static void zunionInterAggregate(double *target, double val, int aggregate) {
    if (aggregate == REDIS_AGGR_SUM) {
        *target = *target + val;
        /* The result of adding two doubles is NaN when one variable
         * is +inf and the other is -inf. When these numbers are added,
         * we maintain the convention of the result being 0.0. */
        if (isnan(*target)) *target = 0.0;
    } else if (aggregate == REDIS_AGGR_COUNT) {
        *target += val;
        /* The val is zuiWeightedScore(…) == weight, which can be +inf/-inf,
         * so the NaN guard applies here. */
        if (isnan(*target)) *target = 0.0;
    } else if (aggregate == REDIS_AGGR_MIN) {
        *target = val < *target ? val : *target;
    } else if (aggregate == REDIS_AGGR_MAX) {
        *target = val > *target ? val : *target;
    } else {
        /* safety net */
        serverPanic("Unknown ZUNION/INTER aggregate type");
    }
}

static size_t zsetDictGetMaxElementLength(dict *d, size_t *totallen) {
    dictIterator di;
    dictEntry *de;
    size_t maxelelen = 0;

    dictInitIterator(&di, d);

    while((de = dictNext(&di)) != NULL) {
        /* Extract sds from the node (key is zskiplistNode*) */
        zskiplistNode *znode = dictGetKey(de);
        sds ele = zslGetNodeElement(znode);
        if (sdslen(ele) > maxelelen) maxelelen = sdslen(ele);
        if (totallen)
            (*totallen) += sdslen(ele);
    }

    dictResetIterator(&di);

    return maxelelen;
}

static void zdiffAlgorithm1(zsetopsrc *src, long setnum, zset *dstzset, size_t *maxelelen, size_t *totelelen) {
    /* DIFF Algorithm 1:
     *
     * We perform the diff by iterating all the elements of the first set,
     * and only adding it to the target set if the element does not exist
     * into all the other sets.
     *
     * This way we perform at max N*M operations, where N is the size of
     * the first set, and M the number of sets.
     *
     * There is also a O(K*log(K)) cost for adding the resulting elements
     * to the target set, where K is the final size of the target set.
     *
     * The final complexity of this algorithm is O(N*M + K*log(K)). */
    int j;
    zsetopval zval;
    zskiplistNode *znode;
    sds tmp;

    /* With algorithm 1 it is better to order the sets to subtract
     * by decreasing size, so that we are more likely to find
     * duplicated elements ASAP. */
    qsort(src+1,setnum-1,sizeof(zsetopsrc),zuiCompareByRevCardinality);

    memset(&zval, 0, sizeof(zval));
    zuiInitIterator(&src[0]);
    while (zuiNext(&src[0],&zval)) {
        double value;
        int exists = 0;

        for (j = 1; j < setnum; j++) {
            /* It is not safe to access the zset we are
             * iterating, so explicitly check for equal object.
             * This check isn't really needed anymore since we already
             * check for a duplicate set in the zsetChooseDiffAlgorithm
             * function, but we're leaving it for future-proofing. */
            if (src[j].subject == src[0].subject ||
                zuiFind(&src[j],&zval,&value,0)) {
                exists = 1;
                break;
            }
        }

        if (!exists) {
            tmp = zuiNewSdsFromValue(&zval);
            znode = zslInsert(dstzset->zsl,zval.score,tmp);
            dictAdd(dstzset->dict, znode, NULL);
            if (sdslen(tmp) > *maxelelen) *maxelelen = sdslen(tmp);
            (*totelelen) += sdslen(tmp);
            sdsfree(tmp); /* zslInsert copied it, we can free our copy */
        }
    }
    zuiClearIterator(&src[0]);
}


static void zdiffAlgorithm2(zsetopsrc *src, long setnum, zset *dstzset, size_t *maxelelen, size_t *totelelen) {
    /* DIFF Algorithm 2:
     *
     * Add all the elements of the first set to the auxiliary set.
     * Then remove all the elements of all the next sets from it.
     *

     * This is O(L + (N-K)log(N)) where L is the sum of all the elements in every
     * set, N is the size of the first set, and K is the size of the result set.
     *
     * Note that from the (L-N) dict searches, (N-K) got to the zsetRemoveFromSkiplist
     * which costs log(N)
     *
     * There is also a O(K) cost at the end for finding the largest element
     * size, but this doesn't change the algorithm complexity since K < L, and
     * O(2L) is the same as O(L). */
    int j;
    int cardinality = 0;
    zsetopval zval;
    zskiplistNode *znode;
    sds tmp;

    for (j = 0; j < setnum; j++) {
        if (zuiLength(&src[j]) == 0) continue;

        memset(&zval, 0, sizeof(zval));
        zuiInitIterator(&src[j]);
        while (zuiNext(&src[j],&zval)) {
            if (j == 0) {
                tmp = zuiNewSdsFromValue(&zval);
                znode = zslInsert(dstzset->zsl,zval.score,tmp);
                dictAdd(dstzset->dict, znode, NULL);
                cardinality++;
                sdsfree(tmp); /* zslInsert copied it, we can free our copy */
            } else {
                dictPauseAutoResize(dstzset->dict);
                tmp = zuiSdsFromValue(&zval);
                if (zsetRemoveFromSkiplist(dstzset, tmp)) {
                    cardinality--;
                }
                dictResumeAutoResize(dstzset->dict);
            }

            /* Exit if result set is empty as any additional removal
                * of elements will have no effect. */
            if (cardinality == 0) {
                zuiDiscardDirtyValue(&zval);
                break;
            }
        }
        zuiClearIterator(&src[j]);

        if (cardinality == 0) break;
    }

    /* Resize dict if needed after removing multiple elements */
    dictShrinkIfNeeded(dstzset->dict);

    /* Using this algorithm, we can't calculate the max element as we go,
     * we have to iterate through all elements to find the max one after. */
    *maxelelen = zsetDictGetMaxElementLength(dstzset->dict, totelelen);
}

static int zsetChooseDiffAlgorithm(zsetopsrc *src, long setnum) {
    int j;

    /* Select what DIFF algorithm to use.
     *
     * Algorithm 1 is O(N*M + K*log(K)) where N is the size of the
     * first set, M the total number of sets, and K is the size of the
     * result set.
     *
     * Algorithm 2 is O(L + (N-K)log(N)) where L is the total number of elements
     * in all the sets, N is the size of the first set, and K is the size of the
     * result set.
     *
     * We compute what is the best bet with the current input here. */
    long long algo_one_work = 0;
    long long algo_two_work = 0;

    for (j = 0; j < setnum; j++) {
        /* If any other set is equal to the first set, there is nothing to be
         * done, since we would remove all elements anyway. */
        if (j > 0 && src[0].subject == src[j].subject) {
            return 0;
        }

        algo_one_work += zuiLength(&src[0]);
        algo_two_work += zuiLength(&src[j]);
    }

    /* Algorithm 1 has better constant times and performs less operations
     * if there are elements in common. Give it some advantage. */
    algo_one_work /= 2;
    return (algo_one_work <= algo_two_work) ? 1 : 2;
}

static void zdiff(zsetopsrc *src, long setnum, zset *dstzset, size_t *maxelelen, size_t *totelelen) {
    /* Skip everything if the smallest input is empty. */
    if (zuiLength(&src[0]) > 0) {
        int diff_algo = zsetChooseDiffAlgorithm(src, setnum);
        if (diff_algo == 1) {
            zdiffAlgorithm1(src, setnum, dstzset, maxelelen, totelelen);
        } else if (diff_algo == 2) {
            zdiffAlgorithm2(src, setnum, dstzset, maxelelen, totelelen);
        } else if (diff_algo != 0) {
            serverPanic("Unknown algorithm");
        }
    }
}

/* The zunionInterDiffGenericCommand() function is called in order to implement the
 * following commands: ZUNION, ZINTER, ZDIFF, ZUNIONSTORE, ZINTERSTORE, ZDIFFSTORE,
 * ZINTERCARD.
 *
 * 'numkeysIndex' parameter position of key number. for ZUNION/ZINTER/ZDIFF command,
 * this value is 1, for ZUNIONSTORE/ZINTERSTORE/ZDIFFSTORE command, this value is 2.
 *
 * 'op' SET_OP_INTER, SET_OP_UNION or SET_OP_DIFF.
 *
 * 'cardinality_only' is currently only applicable when 'op' is SET_OP_INTER.
 * Work for SINTERCARD, only return the cardinality with minimum processing and memory overheads.
 */
void zunionInterDiffGenericCommand(client *c, robj *dstkey, int numkeysIndex, int op,
                                   int cardinality_only) {
    int i, j;
    long setnum;
    int aggregate = REDIS_AGGR_SUM;
    zsetopsrc *src;
    zsetopval zval;
    sds tmp;
    size_t maxelelen = 0, totelelen = 0;
    robj *dstobj = NULL;
    zset *dstzset = NULL;
    zskiplistNode *znode;
    int withscores = 0;
    unsigned long cardinality = 0;
    long limit = 0; /* Stop searching after reaching the limit. 0 means unlimited. */
    int union_built_as_btree = 0; /* SET_OP_UNION only: result already converted
                                    * to OBJ_ENCODING_BTREE in-line, skip the
                                    * generic post-build conversion below. */

    /* expect setnum input keys to be given */
    if ((getLongFromObjectOrReply(c, c->argv[numkeysIndex], &setnum, NULL) != C_OK))
        return;

    if (setnum < 1) {
        addReplyErrorFormat(c,
            "at least 1 input key is needed for '%s' command", c->cmd->fullname);
        return;
    }

    /* test if the expected number of keys would overflow */
    if (setnum > (c->argc-(numkeysIndex+1))) {
        addReplyErrorObject(c,shared.syntaxerr);
        return;
    }

    /* Try to allocate the src table, and abort on insufficient memory. */
    src = ztrycalloc(sizeof(zsetopsrc) * setnum);
    if (src == NULL) {
        addReplyError(c, "Insufficient memory, failed allocating transient memory, too many args.");
        return;
    }

    /* read keys to be used for input */
    for (i = 0, j = numkeysIndex+1; i < setnum; i++, j++) {
        kvobj *obj = lookupKeyRead(c->db, c->argv[j]);
        if (obj != NULL) {
            if (obj->type != OBJ_ZSET && obj->type != OBJ_SET) {
                zfree(src);
                addReplyErrorObject(c,shared.wrongtypeerr);
                return;
            }
            /* The members of a set can have an expiration, which a sorted set
             * has no way to keep, so the set cannot be an input. */
            if (obj->type == OBJ_SET && setTypeGetMinExpire(obj, 1) != EB_EXPIRE_TIME_INVALID) {
                zfree(src);
                addReplyError(c,"operation not supported on a set with member expirations");
                return;
            }

            src[i].subject = obj;
            src[i].type = obj->type;
            src[i].encoding = obj->encoding;
            if (server.memory_tracking_enabled)
                src[i].oldsize = kvobjAllocSize(obj);
        } else {
            src[i].subject = NULL;
        }

        /* Default all weights to 1. */
        src[i].weight = 1.0;
    }

    /* parse optional extra arguments */
    if (j < c->argc) {
        int remaining = c->argc - j;

        while (remaining) {
            if (op != SET_OP_DIFF && !cardinality_only &&
                remaining >= (setnum + 1) &&
                !strcasecmp(c->argv[j]->ptr,"weights"))
            {
                j++; remaining--;
                for (i = 0; i < setnum; i++, j++, remaining--) {
                    if (getDoubleFromObjectOrReply(c,c->argv[j],&src[i].weight,
                            "weight value is not a float") != C_OK)
                    {
                        zfree(src);
                        return;
                    }
                }
            } else if (op != SET_OP_DIFF && !cardinality_only &&
                       remaining >= 2 &&
                       !strcasecmp(c->argv[j]->ptr,"aggregate"))
            {
                j++; remaining--;
                if (!strcasecmp(c->argv[j]->ptr,"sum")) {
                    aggregate = REDIS_AGGR_SUM;
                } else if (!strcasecmp(c->argv[j]->ptr,"min")) {
                    aggregate = REDIS_AGGR_MIN;
                } else if (!strcasecmp(c->argv[j]->ptr,"max")) {
                    aggregate = REDIS_AGGR_MAX;
                } else if (!strcasecmp(c->argv[j]->ptr,"count")) {
                    aggregate = REDIS_AGGR_COUNT;
                } else {
                    zfree(src);
                    addReplyErrorObject(c,shared.syntaxerr);
                    return;
                }
                j++; remaining--;
            } else if (remaining >= 1 &&
                       !dstkey && !cardinality_only &&
                       !strcasecmp(c->argv[j]->ptr,"withscores"))
            {
                j++; remaining--;
                withscores = 1;
            } else if (cardinality_only && remaining >= 2 &&
                       !strcasecmp(c->argv[j]->ptr, "limit"))
            {
                j++; remaining--;
                if (getPositiveLongFromObjectOrReply(c, c->argv[j], &limit,
                                                     "LIMIT can't be negative") != C_OK)
                {
                    zfree(src);
                    return;
                }
                j++; remaining--;
            } else {
                zfree(src);
                addReplyErrorObject(c,shared.syntaxerr);
                return;
            }
        }
    }

    if (op != SET_OP_DIFF) {
        /* sort sets from the smallest to largest, this will improve our
        * algorithm's performance */
        qsort(src,setnum,sizeof(zsetopsrc),zuiCompareByCardinality);
    }

    /* We need a temp zset object to store our union/inter/diff. If the dstkey
     * is not NULL (that is, we are inside an ZUNIONSTORE/ZINTERSTORE/ZDIFFSTORE operation) then
     * this zset object will be the resulting object to zset into the target key.
     * In SINTERCARD case, we don't need the temp obj, so we can avoid creating it. */
    if (!cardinality_only) {
        dstobj = createZsetObject();
        dstzset = dstobj->ptr;
    }

    if (op == SET_OP_INTER) {
        /* Counting with a single distinct input: no need to iterate. */
        int single_input = cardinality_only;
        for (j = 1; j < setnum && single_input; j++)
            single_input = src[j].subject == src[0].subject;

        if (single_input) {
            cardinality = zuiLength(&src[0]);
            if (limit && cardinality > (unsigned long)limit)
                cardinality = (unsigned long)limit;
        } else if (zuiLength(&src[0]) > 0 &&
                   zinterCanBatch(src, setnum)) {
            /* Look up a batch of members in one input at a time, so that the
             * independent lookups can overlap. Members absent from an input
             * are dropped from the batch before the next input, like the
             * loop below does for a single member. */
            zsetopval batch[ZINTER_BATCH];
            uint32_t hashes[ZINTER_BATCH];
            const unsigned char *ptrs[ZINTER_BATCH];
            size_t lens[ZINTER_BATCH];
            double scores[ZINTER_BATCH] = {0}, values[ZINTER_BATCH] = {0};
            src[0].noscore = cardinality_only;
            zuiInitIterator(&src[0]);
            memset(batch, 0, sizeof(batch));
            int done = 0;
            while (!done) {
                /* With LIMIT never fetch more members than can still count. */
                unsigned int room = ZINTER_BATCH, n = 0;
                if (limit && (unsigned long)limit - cardinality < room)
                    room = (unsigned long)limit - cardinality;
                while (n < room && zuiNext(&src[0], &batch[n])) {
                    hashes[n] = zuiMemberHash(&batch[n]);
                    ptrs[n] = batch[n].estr;
                    lens[n] = batch[n].elen;
                    if (!cardinality_only) {
                        scores[n] = zuiWeightedScore(batch[n].score,
                                                     src[0].weight, aggregate);
                        if (isnan(scores[n])) scores[n] = 0;
                    }
                    n++;
                }
                if (n < room) done = 1;
                unsigned int alive = n ? (1U << n) - 1 : 0;
                for (j = 1; j < setnum && alive; j++) {
                    if (alive & (alive - 1)) {
                        alive = zbtreeScoresRawWithHash(src[j].subject->ptr,
                                    hashes, ptrs, lens, n, alive,
                                    cardinality_only ? NULL : values);
                    } else {
                        /* A single member is left and has no other lookup
                         * to overlap with: use the normal lookup. */
                        unsigned int k = __builtin_ctz(alive);
                        if (!zbtreeScoreRawWithHash(src[j].subject->ptr,
                                hashes[k], ptrs[k], lens[k],
                                cardinality_only ? NULL : &values[k]))
                            alive = 0;
                    }
                    if (cardinality_only) continue;
                    for (unsigned int k = 0; k < n; k++) {
                        if (!(alive & (1U << k))) continue;
                        double value = zuiWeightedScore(values[k],
                                           src[j].weight, aggregate);
                        zunionInterAggregate(&scores[k], value, aggregate);
                    }
                }
                if (cardinality_only) {
                    cardinality += __builtin_popcount(alive);
                    if (limit && cardinality >= (unsigned long)limit) done = 1;
                } else {
                    for (unsigned int k = 0; k < n; k++) {
                        if (!(alive & (1U << k))) continue;
                        zinterAddResult(dstzset, &batch[k], scores[k],
                                        &totelelen, &maxelelen);
                    }
                }
            }
            for (int k = 0; k < ZINTER_BATCH; k++)
                zuiDiscardDirtyValue(&batch[k]);
            zuiClearIterator(&src[0]);
        } else if (zuiLength(&src[0]) > 0) {
            /* Skip everything if the smallest input is empty. Precondition:
             * as src[0] is non-empty and the inputs are ordered by size, all
             * src[i > 0] are non-empty too. */
            src[0].noscore = cardinality_only;
            /* Cache the hash when there may be multiple B+ tree probes. */
            int reuse_hash = setnum > 2;
            zuiInitIterator(&src[0]);
            memset(&zval, 0, sizeof(zval));
            while (zuiNext(&src[0], &zval)) {
                double score, value;

                score = zuiWeightedScore(zval.score, src[0].weight, aggregate);
                if (isnan(score)) score = 0;

                for (j = 1; j < setnum; j++) {
                    /* It is not safe to access the zset we are
                     * iterating, so explicitly check for equal object. */
                    if (src[j].subject == src[0].subject) {
                        value = zuiWeightedScore(zval.score, src[j].weight, aggregate);
                        zunionInterAggregate(&score,value,aggregate);
                        continue;
                    }
                    /* ZINTERCARD needs membership only. */
                    double *target = cardinality_only ? NULL : &value;
                    int found = zuiFind(&src[j], &zval, target, reuse_hash);
                    if (!found) break;
                    if (!cardinality_only) {
                        value = zuiWeightedScore(value, src[j].weight, aggregate);
                        zunionInterAggregate(&score,value,aggregate);
                    }
                }

                /* Only continue when present in every input. */
                if (j == setnum && cardinality_only) {
                    cardinality++;

                    /* Stop searching after reaching the limit. */
                    if (limit && cardinality >= (unsigned long)limit) break;
                } else if (j == setnum) {
                    zinterAddResult(dstzset, &zval, score, &totelelen,
                                    &maxelelen);
                }
            }
            zuiDiscardDirtyValue(&zval);
            zuiClearIterator(&src[0]);
        }
    } else if (op == SET_OP_UNION) {
        dictIterator di;
        dictEntry *de;
        double score;

        memset(&zval, 0, sizeof(zval));

        if (setnum) {
            /* Our union is at least as large as the largest set.
             * Resize the dictionary ASAP to avoid useless rehashing. */
            dictExpand(dstzset->dict,zuiLength(&src[setnum-1]));
        }

        /* Only STORE needs the node/hash array for the B+tree bulk build.
         * Grow it with distinct members: repeated or overlapping inputs must
         * not allocate space proportional to the sum of their lengths. */
        zsetUnionMember *members = NULL;
        size_t nmembers = 0, memberscap = 0;

        /* Step 1: Iterate all sorted sets and aggregate scores.
         * For each element, either insert into skiplist (new) or update score (existing). */
        for (i = 0; i < setnum; i++) {
            if (zuiLength(&src[i]) == 0) continue;

            zuiInitIterator(&src[i]);
            while (zuiNext(&src[i],&zval)) {
                /* Initialize value */
                score = zuiWeightedScore(zval.score, src[i].weight, aggregate);
                if (isnan(score)) score = 0;

                /* Search for this element in the dict (which stores node pointers). */
                sds elesds = zuiSdsFromValue(&zval);
                uint64_t hash = dictGetHash(dstzset->dict, elesds);
                dictEntryLink bucket, link;
                link = dictFindLinkWithHash(dstzset->dict, elesds, hash, &bucket);

                if (link == NULL) {  /* if not exists */
                    /* New element: create node and insert into dict */
                    tmp = zuiNewSdsFromValue(&zval);
                    /* Remember the longest single element encountered,
                     * to understand if it's possible to convert to listpack
                     * at the end. */
                     totelelen += sdslen(tmp);
                     if (sdslen(tmp) > maxelelen) maxelelen = sdslen(tmp);

                    /* Create node with embedded sds and score */
                    znode = zslCreateNode(dstzset->zsl, zslRandomLevel(), score, tmp);
                    /* Add node pointer to dict using the bucket we already found */
                    dictSetKeyAtLink(dstzset->dict, znode, &bucket, 1);
                    if (dstkey) {
                        if (nmembers == memberscap) {
                            serverAssert(memberscap <= SIZE_MAX / sizeof(*members) / 2);
                            memberscap = memberscap ? memberscap * 2 : 16;
                            members = zrealloc(members, memberscap * sizeof(*members));
                        }
                        members[nmembers].node = znode;
                        members[nmembers].hash = (uint32_t)hash;
                        nmembers++;
                    }
                    sdsfree(tmp); /* zslCreateNode copied it, we can free our copy */
                } else {
                    /* Existing element: aggregate score */
                    de = *link;
                    znode = dictGetKey(de);
                    double newscore = znode->score;
                    zunionInterAggregate(&newscore, score, aggregate);
                    znode->score = newscore;
                }
            }
            zuiClearIterator(&src[i]);
        }

        /* Step 2: dict is fully filled and scores are final, so length,
         * maxelelen and totelelen already reflect the final result -- decide
         * the encoding now, before paying for a skiplist link pass.
         *
         * If the result won't fit a listpack, it is going to end up
         * BTREE-encoded either way (zsetConvertAfterBulkInsert() always
         * converts a non-listpack-eligible SKIPLIST result to BTREE). The
         * normal route gets there via zslInsertNode() here (a real
         * search-and-link skiplist build, one O(log n) descent per node in
         * dict hash order) followed by zsetConvertAndExpand()'s SKIPLIST->
         * BTREE branch re-walking that skiplist to bulk-append it into a
         * B+tree, then tearing the skiplist down again. Skip both passes:
         * sort the members captured above once (matches zslInsert()'s own
         * order -- score, then sdscmp(member)), and bulk-append directly
         * into a fresh B+tree, reusing each member's already-known hash.
         *
         * Only safe when dstkey is set (ZUNIONSTORE): the STORE-less ZUNION
         * variant reuses this exact accumulation code but replies straight
         * off dstzset->zsl's linked list a few lines below, so it must keep
         * getting a real, linked skiplist. */
        unsigned long unioncount = dictSize(dstzset->dict);
        if (dstkey && !(unioncount <= server.zset_max_listpack_entries &&
              maxelelen <= server.zset_max_listpack_value &&
              lpSafeToAdd(NULL, totelelen)))
        {
            qsort(members, unioncount, sizeof(zsetUnionMember), zsetUnionMemberScoreCompare);

            zbtreeSet *bt = zbtreeCreate();
            zbtreeReserve(bt, unioncount);
            zbtreeAppendBatch *batch = zbtreeAppendBatchCreate(bt);
            for (unsigned long n = 0; n < unioncount; n++) {
                zskiplistNode *node = members[n].node;
                sds ele = zslGetNodeElement(node);
                zbtreeAppendBatchAddWithHash(batch, node->score,
                                             (unsigned char *)ele, sdslen(ele),
                                             members[n].hash);
                zslFreeNode(dstzset->zsl, node);
            }
            zbtreeAppendBatchFinish(batch);
            dictRelease(dstzset->dict);
            zfree(dstzset->zsl->header);
            zfree(dstzset->zsl);
            zfree(dstzset);
            dstzset = NULL;
            dstobj->ptr = bt;
            dstobj->encoding = OBJ_ENCODING_BTREE;
            union_built_as_btree = 1;
        } else {
            /* Small result: still listpack-eligible, keep the normal
             * skiplist-link path -- zsetConvertAfterBulkInsert() below will
             * convert it to the small encoding, never touching the B+tree
             * side. */
            dictInitIterator(&di, dstzset->dict);
            while((de = dictNext(&di)) != NULL) {
                zskiplistNode *znode = dictGetKey(de);
                zslInsertNode(dstzset->zsl, znode);
            }
            dictResetIterator(&di);
        }
        zfree(members);
    } else if (op == SET_OP_DIFF) {
        zdiff(src, setnum, dstzset, &maxelelen, &totelelen);
    } else {
        serverPanic("Unknown operator");
    }
    if (server.memory_tracking_enabled) {
        for (i = 0; i < setnum; i++) {
            robj *obj = src[i].subject;
            if (obj == NULL) continue;
            updateSlotAllocSize(c->db, getKeySlot(kvobjGetKey(obj)), obj,
                                src[i].oldsize, kvobjAllocSize(obj));
        }
    }

    if (dstkey) {
        if (zsetLength(dstobj)) {
            /* Already BTREE-encoded via the ZUNIONSTORE fast path above --
             * dstzset (and its zsl) were freed there, nothing left to
             * convert. */
            if (!union_built_as_btree)
                zsetConvertAfterBulkInsert(dstobj, maxelelen, totelelen);
            setKey(c, c->db, dstkey, &dstobj, 0);
            addReplyLongLong(c, zsetLength(dstobj));
            notifyKeyspaceEvent(NOTIFY_ZSET,
                                (op == SET_OP_UNION) ? "zunionstore" :
                                    (op == SET_OP_INTER ? "zinterstore" : "zdiffstore"),
                                dstkey, c->db->id);
            server.dirty++;
        } else {
            addReply(c, shared.czero);
            if (dbDelete(c->db, dstkey)) {
                keyModified(c, c->db, dstkey, NULL, 1);
                notifyKeyspaceEvent(NOTIFY_GENERIC, "del", dstkey, c->db->id);
                server.dirty++;
            }
            decrRefCount(dstobj);
        }
    } else if (cardinality_only) {
        addReplyLongLong(c, cardinality);
    } else {
        unsigned long length = dstzset->zsl->length;
        zskiplist *zsl = dstzset->zsl;
        zskiplistNode *zn = zsl->header->level[0].forward;
        /* In case of WITHSCORES, respond with a single array in RESP2, and
         * nested arrays in RESP3. We can't use a map response type since the
         * client library needs to know to respect the order. */
        if (withscores && c->resp == 2)
            addReplyArrayLen(c, length*2);
        else
            addReplyArrayLen(c, length);

        while (zn != NULL) {
            if (withscores && c->resp > 2) addReplyArrayLen(c,2);
            sds ele = zslGetNodeElement(zn); addReplyBulkCBuffer(c,ele,sdslen(ele));
            if (withscores) addReplyDouble(c,zn->score);
            zn = zn->level[0].forward;
        }
        server.lazyfree_lazy_server_del ? freeObjAsync(NULL, dstobj, -1) :
                                          decrRefCount(dstobj);
    }
    zfree(src);
}

/* ZUNIONSTORE destination numkeys key [key ...] [WEIGHTS weight] [AGGREGATE SUM|MIN|MAX] */
void zunionstoreCommand(client *c) {
    zunionInterDiffGenericCommand(c, c->argv[1], 2, SET_OP_UNION, 0);
}

/* ZINTERSTORE destination numkeys key [key ...] [WEIGHTS weight] [AGGREGATE SUM|MIN|MAX] */
void zinterstoreCommand(client *c) {
    zunionInterDiffGenericCommand(c, c->argv[1], 2, SET_OP_INTER, 0);
}

/* ZDIFFSTORE destination numkeys key [key ...] */
void zdiffstoreCommand(client *c) {
    zunionInterDiffGenericCommand(c, c->argv[1], 2, SET_OP_DIFF, 0);
}

/* ZUNION numkeys key [key ...] [WEIGHTS weight] [AGGREGATE SUM|MIN|MAX] [WITHSCORES] */
void zunionCommand(client *c) {
    zunionInterDiffGenericCommand(c, NULL, 1, SET_OP_UNION, 0);
}

/* ZINTER numkeys key [key ...] [WEIGHTS weight] [AGGREGATE SUM|MIN|MAX] [WITHSCORES] */
void zinterCommand(client *c) {
    zunionInterDiffGenericCommand(c, NULL, 1, SET_OP_INTER, 0);
}

/* ZINTERCARD numkeys key [key ...] [LIMIT limit] */
void zinterCardCommand(client *c) {
    zunionInterDiffGenericCommand(c, NULL, 1, SET_OP_INTER, 1);
}

/* ZDIFF numkeys key [key ...] [WITHSCORES] */
void zdiffCommand(client *c) {
    zunionInterDiffGenericCommand(c, NULL, 1, SET_OP_DIFF, 0);
}

typedef enum {
    ZRANGE_DIRECTION_AUTO = 0,
    ZRANGE_DIRECTION_FORWARD,
    ZRANGE_DIRECTION_REVERSE
} zrange_direction;

typedef enum {
    ZRANGE_CONSUMER_TYPE_CLIENT = 0,
    ZRANGE_CONSUMER_TYPE_INTERNAL
} zrange_consumer_type;

typedef struct zrange_result_handler zrange_result_handler;

typedef void (*zrangeResultBeginFunction)(zrange_result_handler *c, long length);
typedef void (*zrangeResultFinalizeFunction)(
    zrange_result_handler *c, size_t result_count);
typedef void (*zrangeResultEmitCBufferFunction)(
    zrange_result_handler *c, const void *p, size_t len, double score);
typedef void (*zrangeResultEmitLongLongFunction)(
    zrange_result_handler *c, long long ll, double score);

void zrangeGenericCommand (zrange_result_handler *handler, int argc_start, int store,
                           zrange_type rangetype, zrange_direction direction);

/* Interface struct for ZRANGE/ZRANGESTORE generic implementation.
 * There is one implementation of this interface that sends a RESP reply to clients.
 * and one implementation that stores the range result into a zset object. */
struct zrange_result_handler {
    zrange_consumer_type                 type;
    client                              *client;
    robj                                *dstkey;
    robj                                *dstobj;
    void                                *userdata;
    int                                  withscores;
    int                                  reverse;
    int                                  source_encoding;
    int                                  should_emit_array_length;
    zbtreeAppendBatch                   *append_batch;
    const unsigned char                 *score_text;     /* hashpack text of the next score, or NULL */
    size_t                               score_text_len;
    zrangeResultBeginFunction            beginResultEmission;
    zrangeResultFinalizeFunction         finalizeResultEmission;
    zrangeResultEmitCBufferFunction      emitResultFromCBuffer;
    zrangeResultEmitLongLongFunction     emitResultFromLongLong;
};

/* Result handler methods for responding the ZRANGE to clients.
 * length can be used to provide the result length in advance (avoids deferred reply overhead).
 * length can be set to -1 if the result length is not know in advance.
 */
static void zrangeResultBeginClient(zrange_result_handler *handler, long length) {
    if (length > 0) {
        /* In case of WITHSCORES, respond with a single array in RESP2, and
        * nested arrays in RESP3. We can't use a map response type since the
        * client library needs to know to respect the order. */
        if (handler->withscores && (handler->client->resp == 2)) {
            length *= 2;
        }
        addReplyArrayLen(handler->client, length);
        handler->userdata = NULL;
        return;
    }
    handler->userdata = addReplyDeferredLen(handler->client);
}

static void zrangeResultEmitCBufferToClient(zrange_result_handler *handler,
    const void *value, size_t value_length_in_bytes, double score)
{
    if (handler->should_emit_array_length) {
        addReplyArrayLen(handler->client, 2);
    }

    addReplyBulkCBuffer(handler->client, value, value_length_in_bytes);

    if (handler->withscores) {
        if (handler->score_text)
            addReplyDoubleText(handler->client, (const char *)handler->score_text,
                               handler->score_text_len);
        else
            addReplyDouble(handler->client, score);
    }
}

static void zrangeResultEmitLongLongToClient(zrange_result_handler *handler,
    long long value, double score)
{
    if (handler->should_emit_array_length) {
        addReplyArrayLen(handler->client, 2);
    }

    addReplyBulkLongLong(handler->client, value);

    if (handler->withscores) {
        if (handler->score_text)
            addReplyDoubleText(handler->client, (const char *)handler->score_text,
                               handler->score_text_len);
        else
            addReplyDouble(handler->client, score);
    }
}

static void zrangeResultFinalizeClient(zrange_result_handler *handler,
    size_t result_count)
{
    /* If the reply size was know at start there's nothing left to do */
    if (!handler->userdata)
        return;
    /* In case of WITHSCORES, respond with a single array in RESP2, and
     * nested arrays in RESP3. We can't use a map response type since the
     * client library needs to know to respect the order. */
    if (handler->withscores && (handler->client->resp == 2)) {
        result_count *= 2;
    }

    setDeferredArrayLen(handler->client, handler->userdata, result_count);
}

/* Result handler methods for storing the ZRANGESTORE to a zset. */
static void zrangeResultBeginStore(zrange_result_handler *handler, long length)
{
    handler->dstobj = zsetTypeCreate(length >= 0 ? length : 0, 0);
    /* The plain-rank ZRANGESTORE path (genericZrangebyrankCommand) computes
     * an exact result count here; BYSCORE/BYLEX pass length<0 and this is a
     * no-op, same as before this reserve existed. This length is
     * server-computed, satisfying the trust requirement documented on
     * zbtreeReserve() itself. */
    if (length > 0 && handler->dstobj->encoding == OBJ_ENCODING_BTREE)
        zbtreeReserve(handler->dstobj->ptr, (unsigned long)length);
}

static void zrangeResultEmitCBufferForStore(zrange_result_handler *handler,
    const void *value, size_t value_length_in_bytes, double score)
{
    /* ZRANGESTORE (forward direction only, see zrangeResultHandlerDirectionSet())
     * emits a contiguous slice of the SOURCE zset's own sorted order into a
     * destination that starts empty -- every element is provably greater
     * than the last one stored and provably distinct (a zset can't hold a
     * duplicate member). Once the destination is BTREE-encoded, that's
     * exactly zbtreeAppendBatch's precondition (same as the
     * zbtreeInsertNewAppend() it batches), so skip zsetAdd()'s generic
     * zbtreeFindForAdd() existence/position search (which can only ever
     * report "not found") entirely. Small zset (still LISTPACK) and
     * reverse-order emission both keep the original, always-correct path.
     * The batch is created lazily on the first fast-path emit (the
     * destination may start as LISTPACK and convert mid-stream) and flushed
     * once in zrangeResultFinalizeStore().
     *
     * Only a btree or hashpack source is sorted by construction (a listpack
     * becomes a hashpack only through hashpackFromListpack(), and a loaded hashpack is
     * checked by hashpackValidateIntegrity(), both refusing unsorted
     * members and repeats). A listpack source may be
     * a restored payload that validation accepted unsorted or, without deep
     * sanitization, with a repeated member. It takes the checked path, which
     * places each element by (score, member) and asserts that each one was
     * new. That costs nothing in practice: a listpack source feeds a btree
     * destination only when the limits were lowered after it was built. */
    if (!handler->reverse && (handler->source_encoding == OBJ_ENCODING_BTREE ||
                              handler->source_encoding == OBJ_ENCODING_HASHPACK) &&
        handler->dstobj->encoding == OBJ_ENCODING_BTREE)
    {
        if (!handler->append_batch)
            handler->append_batch = zbtreeAppendBatchCreate(handler->dstobj->ptr);
        zbtreeAppendBatchAdd(handler->append_batch, score, value, value_length_in_bytes);
        return;
    }
    double newscore;
    int retflags = 0;
    sds ele = sdsnewlen(value, value_length_in_bytes);
    int retval = zsetAdd(handler->dstobj, score, ele, ZADD_IN_NONE, &retflags, &newscore);
    sdsfree(ele);
    serverAssert(retval && (retflags & ZADD_OUT_ADDED));
}

static void zrangeResultEmitLongLongForStore(zrange_result_handler *handler,
    long long value, double score)
{
    /* Same fast path as zrangeResultEmitCBufferForStore() above, formatting
     * the integer member directly into a stack buffer instead of an sds --
     * zbtreeAppendBatchAdd() copies the bytes out synchronously, so the
     * stack buffer doesn't need to outlive this call. */
    if (!handler->reverse && (handler->source_encoding == OBJ_ENCODING_BTREE ||
                              handler->source_encoding == OBJ_ENCODING_HASHPACK) &&
        handler->dstobj->encoding == OBJ_ENCODING_BTREE)
    {
        char buf[LONG_STR_SIZE];
        size_t len = ll2string(buf, sizeof(buf), value);
        if (!handler->append_batch)
            handler->append_batch = zbtreeAppendBatchCreate(handler->dstobj->ptr);
        zbtreeAppendBatchAdd(handler->append_batch, score, (unsigned char *)buf, len);
        return;
    }
    double newscore;
    int retflags = 0;
    sds ele = sdsfromlonglong(value);
    int retval = zsetAdd(handler->dstobj, score, ele, ZADD_IN_NONE, &retflags, &newscore);
    sdsfree(ele);
    serverAssert(retval && (retflags & ZADD_OUT_ADDED));
}

static void zrangeResultFinalizeStore(zrange_result_handler *handler, size_t result_count)
{
    if (handler->append_batch) {
        zbtreeAppendBatchFinish(handler->append_batch);
        handler->append_batch = NULL;
    }
    if (result_count) {
        setKey(handler->client, handler->client->db, handler->dstkey, &handler->dstobj, 0);
        addReplyLongLong(handler->client, result_count);
        notifyKeyspaceEvent(NOTIFY_ZSET, "zrangestore", handler->dstkey, handler->client->db->id);
        server.dirty++;
    } else {
        addReply(handler->client, shared.czero);
        if (dbDelete(handler->client->db, handler->dstkey)) {
            keyModified(handler->client, handler->client->db, handler->dstkey, NULL, 1);
            notifyKeyspaceEvent(NOTIFY_GENERIC, "del", handler->dstkey, handler->client->db->id);
            server.dirty++;
        }
        decrRefCount(handler->dstobj);
    }
}

/* Initialize the consumer interface type with the requested type. */
static void zrangeResultHandlerInit(zrange_result_handler *handler,
    client *client, zrange_consumer_type type)
{
    memset(handler, 0, sizeof(*handler));

    handler->client = client;

    switch (type) {
    case ZRANGE_CONSUMER_TYPE_CLIENT:
        handler->beginResultEmission = zrangeResultBeginClient;
        handler->finalizeResultEmission = zrangeResultFinalizeClient;
        handler->emitResultFromCBuffer = zrangeResultEmitCBufferToClient;
        handler->emitResultFromLongLong = zrangeResultEmitLongLongToClient;
        break;

    case ZRANGE_CONSUMER_TYPE_INTERNAL:
        handler->beginResultEmission = zrangeResultBeginStore;
        handler->finalizeResultEmission = zrangeResultFinalizeStore;
        handler->emitResultFromCBuffer = zrangeResultEmitCBufferForStore;
        handler->emitResultFromLongLong = zrangeResultEmitLongLongForStore;
        break;
    }
}

/* The score of hashpack member i for the next emit. A client reply of a set with
 * text scores takes the stored text and needs no parse; a store needs the
 * double. */
static inline double zrangeHashpackScore(zrange_result_handler *handler, unsigned char *zp, unsigned int i) {
    handler->score_text = NULL;
    if (!handler->withscores) return 0;
    if (handler->emitResultFromCBuffer == zrangeResultEmitCBufferToClient &&
        (handler->score_text = hashpackScoreText(zp, i, &handler->score_text_len)) != NULL)
        return 0;
    return hashpackScoreAt(zp, i);
}

/* Emit hashpack member 'pos' and its score to the result handler. */
static inline void zzpEmit(zrange_result_handler *handler, unsigned char *zp, hashpackPos *pos) {
    unsigned char *vstr;
    unsigned int vlen = 0;
    long long vlong = 0;
    double score = zrangeHashpackScore(handler, zp, pos->idx);
    zzpGetMember(zp, pos, &vstr, &vlen, &vlong);
    if (vstr == NULL)
        handler->emitResultFromLongLong(handler, vlong, score);
    else
        handler->emitResultFromCBuffer(handler, vstr, vlen, score);
}

static void zrangeResultHandlerScoreEmissionEnable(zrange_result_handler *handler) {
    handler->withscores = 1;
    handler->should_emit_array_length = (handler->client->resp > 2);
}

static void zrangeResultHandlerDestinationKeySet (zrange_result_handler *handler,
    robj *dstkey)
{
    handler->dstkey = dstkey;
}

/* Records the emission direction so the STORE handler methods know whether
 * results arrive in ascending (score, member) order -- the only direction
 * the descent-free B+tree append fast path is valid for. Harmless (and
 * unused) for the CLIENT-reply handler. */
static void zrangeResultHandlerDirectionSet(zrange_result_handler *handler, int reverse) {
    handler->reverse = reverse;
}

/* This command implements ZRANGE, ZREVRANGE. */
void genericZrangebyrankCommand(zrange_result_handler *handler,
    robj *zobj, long start, long end, int withscores, int reverse) {

    client *c = handler->client;
    long llen;
    long rangelen;
    size_t result_cardinality;

    /* Sanitize indexes. */
    llen = zsetLength(zobj);
    if (start < 0) start = llen+start;
    if (end < 0) end = llen+end;
    if (start < 0) start = 0;


    /* Invariant: start >= 0, so this test will be true when end < 0.
     * The range is empty when start > end or start >= length. */
    if (start > end || start >= llen) {
        handler->beginResultEmission(handler, 0);
        handler->finalizeResultEmission(handler, 0);
        return;
    }
    if (end >= llen) end = llen-1;
    rangelen = (end-start)+1;
    result_cardinality = rangelen;

    /* A REV range holds the same elements as the mirrored forward range.
     * ZRANGESTORE walks it forward when the destination will start as a
     * B+ tree (zrangeResultBeginStore() calls zsetTypeCreate() with this
     * length and no value length hint), so it is filled through the append
     * path. A listpack destination has no append path. */
    if (reverse && handler->dstkey &&
        (size_t)rangelen > server.zset_max_listpack_entries)
    {
        long tmp = start;
        start = llen-1-end;
        end = llen-1-tmp;
        reverse = 0;
        zrangeResultHandlerDirectionSet(handler, 0);
    }

    handler->beginResultEmission(handler, rangelen);
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = zobj->ptr;
        hashpackPos pos;

        hashpackPosSeek(HASHPACK_ZSET, zp, reverse ? llen - 1 - start : start, &pos);
        while (rangelen--) {
            zzpEmit(handler, zp, &pos);
            if (rangelen) zzpStep(zp, &pos, reverse);
        }
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = zobj->ptr;
        unsigned char *eptr, *sptr;
        unsigned char *vstr;
        unsigned int vlen;
        long long vlong;
        double score = 0.0;

        if (reverse)
            eptr = lpSeek(zl,-2-(2*start));
        else
            eptr = lpSeek(zl,2*start);

        serverAssertWithInfo(c,zobj,eptr != NULL);
        sptr = lpNext(zl,eptr);

        while (rangelen--) {
            serverAssertWithInfo(c,zobj,eptr != NULL && sptr != NULL);
            vstr = lpGetValue(eptr,&vlen,&vlong);

            if (withscores) /* don't bother to extract the score if it's gonna be ignored. */
                score = zzlGetScore(sptr);

            if (vstr == NULL) {
                handler->emitResultFromLongLong(handler, vlong, score);
            } else {
                handler->emitResultFromCBuffer(handler, vstr, vlen, score);
            }

            if (reverse)
                zzlPrev(zl,&eptr,&sptr);
            else
                zzlNext(zl,&eptr,&sptr);
        }

    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        zskiplist *zsl = zs->zsl;
        zskiplistNode *ln;

        /* Check if starting point is trivial, before doing log(N) lookup. */
        if (reverse) {
            ln = zsl->tail;
            if (start > 0)
                ln = zslGetElementByRank(zsl,llen-start);
        } else {
            ln = zsl->header->level[0].forward;
            if (start > 0)
                ln = zslGetElementByRank(zsl,start+1);
        }

        while(rangelen--) {
            serverAssertWithInfo(c,zobj,ln != NULL);
            sds ele = zslGetNodeElement(ln);
            handler->emitResultFromCBuffer(handler, ele, sdslen(ele), ln->score);
            ln = reverse ? ln->backward : ln->level[0].forward;
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeIterator iter;
        const unsigned char *ele;
        size_t len;
        double score;
        unsigned long rank = reverse ? llen - start - 1 : start;
        serverAssert(zbtreeIteratorSeekRank(zobj->ptr, rank, &iter));
        while (rangelen--) {
            serverAssert(zbtreeIteratorNext(&iter, reverse, &ele, &len, &score));
            handler->emitResultFromCBuffer(handler, ele, len, score);
        }
    } else {
        serverPanic("Unknown sorted set encoding");
    }

    handler->finalizeResultEmission(handler, result_cardinality);
}

/* ZRANGESTORE <dst> <src> <min> <max> [BYSCORE | BYLEX] [REV] [LIMIT offset count] */
void zrangestoreCommand (client *c) {
    robj *dstkey = c->argv[1];
    zrange_result_handler handler;
    zrangeResultHandlerInit(&handler, c, ZRANGE_CONSUMER_TYPE_INTERNAL);
    zrangeResultHandlerDestinationKeySet(&handler, dstkey);
    zrangeGenericCommand(&handler, 2, 1, ZRANGE_AUTO, ZRANGE_DIRECTION_AUTO);
}

/* ZRANGE <key> <min> <max> [BYSCORE | BYLEX] [REV] [WITHSCORES] [LIMIT offset count] */
void zrangeCommand(client *c) {
    zrange_result_handler handler;
    zrangeResultHandlerInit(&handler, c, ZRANGE_CONSUMER_TYPE_CLIENT);
    zrangeGenericCommand(&handler, 1, 0, ZRANGE_AUTO, ZRANGE_DIRECTION_AUTO);
}

/* ZREVRANGE <key> <start> <stop> [WITHSCORES] */
void zrevrangeCommand(client *c) {
    zrange_result_handler handler;
    zrangeResultHandlerInit(&handler, c, ZRANGE_CONSUMER_TYPE_CLIENT);
    zrangeGenericCommand(&handler, 1, 0, ZRANGE_RANK, ZRANGE_DIRECTION_REVERSE);
}

/* This command implements ZRANGEBYSCORE, ZREVRANGEBYSCORE. */
void genericZrangebyscoreCommand(zrange_result_handler *handler,
    zrangespec *range, robj *zobj, long offset, long limit, 
    int reverse) {
    unsigned long rangelen = 0;

    handler->beginResultEmission(handler, -1);

    /* For invalid offset, return directly. */
    if (offset < 0 || (offset > 0 && offset >= (long)zsetLength(zobj))) {
        handler->finalizeResultEmission(handler, 0);
        return;
    }

    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = zobj->ptr;
        long i = reverse ? zzpLastInRange(zp, range) : zzpFirstInRange(zp, range);

        /* Skip 'offset' members: an index jump, no walk. */
        i = zzpSkip(zp, i, offset, reverse);
        if (i >= 0) {
            /* The far end of the range, found once by binary search: with
             * text scores, checking each member would parse every score. */
            long end = reverse ? (long)hashpackScoreLowerBound(zp, range->min, range->minex)
                               : (long)hashpackScoreUpperBound(zp, range->max, range->maxex) - 1;
            hashpackPos pos;
            hashpackPosSeek(HASHPACK_ZSET, zp, i, &pos);
            while (limit--) {
                if (reverse ? (long)pos.idx < end : (long)pos.idx > end) break;
                zzpEmit(handler, zp, &pos);
                rangelen++;
                if (!zzpStep(zp, &pos, reverse)) break;
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = zobj->ptr;
        unsigned char *eptr, *sptr;
        unsigned char *vstr;
        unsigned int vlen;
        long long vlong;

        /* If reversed, get the last node in range as starting point. */
        if (reverse) {
            eptr = zzlLastInRange(zl,range);
        } else {
            eptr = zzlFirstInRange(zl,range);
        }

        /* Get score pointer for the first element. */
        if (eptr)
            sptr = lpNext(zl,eptr);

        /* If there is an offset, just traverse the number of elements without
         * checking the score because that is done in the next loop. */
        while (eptr && offset--) {
            if (reverse) {
                zzlPrev(zl,&eptr,&sptr);
            } else {
                zzlNext(zl,&eptr,&sptr);
            }
        }

        while (eptr && limit--) {
            double score = zzlGetScore(sptr);

            /* Abort when the node is no longer in range. */
            if (reverse) {
                if (!zslValueGteMin(score,range)) break;
            } else {
                if (!zslValueLteMax(score,range)) break;
            }

            vstr = lpGetValue(eptr,&vlen,&vlong);
            rangelen++;
            if (vstr == NULL) {
                handler->emitResultFromLongLong(handler, vlong, score);
            } else {
                handler->emitResultFromCBuffer(handler, vstr, vlen, score);
            }

            /* Move to next node */
            if (reverse) {
                zzlPrev(zl,&eptr,&sptr);
            } else {
                zzlNext(zl,&eptr,&sptr);
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        zskiplist *zsl = zs->zsl;
        zskiplistNode *ln;

        /* If reversed, get the last node in range as starting point. */
        if (reverse) {
            ln = zslNthInRange(zsl, range, -offset-1, NULL);
        } else {
            ln = zslNthInRange(zsl, range, offset, NULL);
        }

        while (ln && limit--) {
            /* Abort when the node is no longer in range. */
            if (reverse) {
                if (!zslValueGteMin(ln->score,range)) break;
            } else {
                if (!zslValueLteMax(ln->score,range)) break;
            }

            rangelen++;
            sds ele = zslGetNodeElement(ln);
			handler->emitResultFromCBuffer(handler, ele, sdslen(ele), ln->score);

            /* Move to next node */
            if (reverse) {
                ln = ln->backward;
            } else {
                ln = ln->level[0].forward;
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeIterator iter;
        const unsigned char *ele;
        size_t len;
        double score;
        unsigned long rank;
        int found = reverse ?
            zbtreeIteratorSeekScore(zobj->ptr, range->max, range->maxex, 1, &iter, &rank) :
            zbtreeIteratorSeekScore(zobj->ptr, range->min, range->minex, 0, &iter, &rank);

        if (found && offset) {
            if ((!reverse && rank + offset >= zsetLength(zobj)) ||
                (reverse && (unsigned long)offset > rank))
            {
                found = 0;
            } else {
                rank = reverse ? rank - offset : rank + offset;
                found = zbtreeIteratorSeekRank(zobj->ptr, rank, &iter);
            }
        }

        while (found && limit-- &&
               zbtreeIteratorNext(&iter, reverse, &ele, &len, &score))
        {
            if (reverse) {
                if (!zslValueGteMin(score, range)) break;
            } else {
                if (!zslValueLteMax(score, range)) break;
            }
            rangelen++;
            handler->emitResultFromCBuffer(handler, ele, len, score);
        }
    } else {
        serverPanic("Unknown sorted set encoding");
    }

    handler->finalizeResultEmission(handler, rangelen);
}

/* ZRANGEBYSCORE <key> <min> <max> [WITHSCORES] [LIMIT offset count] */
void zrangebyscoreCommand(client *c) {
    zrange_result_handler handler;
    zrangeResultHandlerInit(&handler, c, ZRANGE_CONSUMER_TYPE_CLIENT);
    zrangeGenericCommand(&handler, 1, 0, ZRANGE_SCORE, ZRANGE_DIRECTION_FORWARD);
}

/* ZREVRANGEBYSCORE <key> <max> <min> [WITHSCORES] [LIMIT offset count] */
void zrevrangebyscoreCommand(client *c) {
    zrange_result_handler handler;
    zrangeResultHandlerInit(&handler, c, ZRANGE_CONSUMER_TYPE_CLIENT);
    zrangeGenericCommand(&handler, 1, 0, ZRANGE_SCORE, ZRANGE_DIRECTION_REVERSE);
}

void zcountCommand(client *c) {
    robj *key = c->argv[1];
    kvobj *zobj;
    zrangespec range;
    unsigned long count = 0;

    /* Parse the range arguments */
    if (zslParseRange(c->argv[2],c->argv[3],&range) != C_OK) {
        addReplyError(c,"min or max is not a float");
        return;
    }

    /* Lookup the sorted set */
    if ((zobj = lookupKeyReadOrReply(c, key, shared.czero)) == NULL ||
        checkType(c, zobj, OBJ_ZSET)) return;

    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned int first;
        count = zzpScoreRangeCount(zobj->ptr, &range, &first);
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = zobj->ptr;
        unsigned char *eptr, *sptr;
        double score;

        /* Use the first element in range as the starting point */
        eptr = zzlFirstInRange(zl,&range);

        /* No "first" element */
        if (eptr == NULL) {
            addReply(c, shared.czero);
            return;
        }

        /* First element is in range */
        sptr = lpNext(zl,eptr);
        score = zzlGetScore(sptr);
        serverAssertWithInfo(c,zobj,zslValueLteMax(score,&range));

        /* Iterate over elements in range */
        while (eptr) {
            score = zzlGetScore(sptr);

            /* Abort when the node is no longer in range. */
            if (!zslValueLteMax(score,&range)) {
                break;
            } else {
                count++;
                zzlNext(zl,&eptr,&sptr);
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        zskiplist *zsl = zs->zsl;
        zskiplistNode *zn;
        unsigned long rank;

        /* Find first element in range and get its rank */
        zn = zslNthInRange(zsl, &range, 0, &rank);

        /* Use rank of first element, if any, to determine preliminary count */
        if (zn != NULL) {
            count = (zsl->length - (rank - 1));

            /* Find last element in range and get its rank */
            zn = zslNthInRange(zsl, &range, -1, &rank);

            /* Use rank of last element, if any, to determine the actual count */
            if (zn != NULL) {
                count -= (zsl->length - rank);
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        count = zbtreeCountByScore(zobj->ptr, range.min, range.minex, range.max, range.maxex);
    } else {
        serverPanic("Unknown sorted set encoding");
    }

    addReplyLongLong(c, count);
}

void zlexcountCommand(client *c) {
    robj *key = c->argv[1];
    kvobj *zobj;
    zlexrangespec range;
    unsigned long count = 0;

    /* Parse the range arguments */
    if (zslParseLexRange(c->argv[2],c->argv[3],&range) != C_OK) {
        addReplyError(c,"min or max not valid string range item");
        return;
    }

    /* Lookup the sorted set */
    if ((zobj = lookupKeyReadOrReply(c, key, shared.czero)) == NULL ||
        checkType(c, zobj, OBJ_ZSET))
    {
        zslFreeLexRange(&range);
        return;
    }

    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        long first = zzpFirstInLexRange(zobj->ptr, &range);
        if (first >= 0) count = zzpLexRunLength(zobj->ptr, first, &range);
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = zobj->ptr;
        unsigned char *eptr, *sptr;

        /* Use the first element in range as the starting point */
        eptr = zzlFirstInLexRange(zl,&range);

        /* No "first" element */
        if (eptr == NULL) {
            zslFreeLexRange(&range);
            addReply(c, shared.czero);
            return;
        }

        /* First element is in range */
        sptr = lpNext(zl,eptr);
        serverAssertWithInfo(c,zobj,zzlLexValueLteMax(eptr,&range));

        /* Iterate over elements in range */
        while (eptr) {
            /* Abort when the node is no longer in range. */
            if (!zzlLexValueLteMax(eptr,&range)) {
                break;
            } else {
                count++;
                zzlNext(zl,&eptr,&sptr);
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        zskiplist *zsl = zs->zsl;
        zskiplistNode *zn;
        unsigned long rank;

        /* Find first element in range and get its rank */
        zn = zslNthInLexRange(zsl, &range, 0, &rank);

        /* Use rank of first element, if any, to determine preliminary count */
        if (zn != NULL) {
            count = (zsl->length - (rank - 1));

            /* Find last element in range and get its rank */
            zn = zslNthInLexRange(zsl, &range, -1, &rank);

            /* Use rank of last element, if any, to determine the actual count */
            if (zn != NULL) {
                count -= (zsl->length - rank);
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeIterator first_iter, last_iter;
        unsigned long first, last;
        if (zbtreeIteratorSeekLex(zobj->ptr, range.min, range.minex,
                                  0, &first_iter, &first) &&
            zbtreeIteratorSeekLex(zobj->ptr, range.max, range.maxex,
                                  1, &last_iter, &last) &&
            last >= first)
        {
            count = last - first + 1;
        }
    } else {
        serverPanic("Unknown sorted set encoding");
    }

    zslFreeLexRange(&range);
    addReplyLongLong(c, count);
}

/* This command implements ZRANGEBYLEX, ZREVRANGEBYLEX. */
void genericZrangebylexCommand(zrange_result_handler *handler,
    zlexrangespec *range, robj *zobj, int withscores, long offset, long limit,
    int reverse)
{
    unsigned long rangelen = 0;

    handler->beginResultEmission(handler, -1);

    /* For invalid offset, return directly. */
    if (offset < 0 || (offset > 0 && offset >= (long)zsetLength(zobj))) {
        handler->finalizeResultEmission(handler, 0);
        return;
    }

    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = zobj->ptr;
        long i = reverse ? zzpLastInLexRange(zp, range) : zzpFirstInLexRange(zp, range);

        i = zzpSkip(zp, i, offset, reverse);
        if (i >= 0) {
            hashpackPos pos;
            hashpackPosSeek(HASHPACK_ZSET, zp, i, &pos);
            while (limit--) {
                /* Abort when the node is no longer in range. */
                if (reverse) {
                    if (!zzpLexValueGteMin(zp, pos.idx, pos.off, range)) break;
                } else {
                    if (!zzpLexValueLteMax(zp, pos.idx, pos.off, range)) break;
                }
                zzpEmit(handler, zp, &pos);
                rangelen++;
                if (!zzpStep(zp, &pos, reverse)) break;
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = zobj->ptr;
        unsigned char *eptr, *sptr;
        unsigned char *vstr;
        unsigned int vlen;
        long long vlong;

        /* If reversed, get the last node in range as starting point. */
        if (reverse) {
            eptr = zzlLastInLexRange(zl,range);
        } else {
            eptr = zzlFirstInLexRange(zl,range);
        }

        /* Get score pointer for the first element. */
        if (eptr)
            sptr = lpNext(zl,eptr);

        /* If there is an offset, just traverse the number of elements without
         * checking the score because that is done in the next loop. */
        while (eptr && offset--) {
            if (reverse) {
                zzlPrev(zl,&eptr,&sptr);
            } else {
                zzlNext(zl,&eptr,&sptr);
            }
        }

        while (eptr && limit--) {
            double score = 0;
            if (withscores) /* don't bother to extract the score if it's gonna be ignored. */
                score = zzlGetScore(sptr);

            /* Abort when the node is no longer in range. */
            if (reverse) {
                if (!zzlLexValueGteMin(eptr,range)) break;
            } else {
                if (!zzlLexValueLteMax(eptr,range)) break;
            }

            vstr = lpGetValue(eptr,&vlen,&vlong);
            rangelen++;
            if (vstr == NULL) {
                handler->emitResultFromLongLong(handler, vlong, score);
            } else {
                handler->emitResultFromCBuffer(handler, vstr, vlen, score);
            }

            /* Move to next node */
            if (reverse) {
                zzlPrev(zl,&eptr,&sptr);
            } else {
                zzlNext(zl,&eptr,&sptr);
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_SKIPLIST) {
        zset *zs = zobj->ptr;
        zskiplist *zsl = zs->zsl;
        zskiplistNode *ln;

        /* If reversed, get the last node in range as starting point. */
        if (reverse) {
            ln = zslNthInLexRange(zsl,range,-offset-1,NULL);
        } else {
            ln = zslNthInLexRange(zsl,range,offset,NULL);
        }

        while (ln && limit--) {
            /* Abort when the node is no longer in range. */
            if (reverse) {
                if (!zslLexValueGteMin(zslGetNodeElement(ln),range)) break;
            } else {
                if (!zslLexValueLteMax(zslGetNodeElement(ln),range)) break;
            }

            rangelen++;
            sds ele = zslGetNodeElement(ln);
			handler->emitResultFromCBuffer(handler, ele, sdslen(ele), ln->score);

            /* Move to next node */
            if (reverse) {
                ln = ln->backward;
            } else {
                ln = ln->level[0].forward;
            }
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeIterator iter;
        const unsigned char *ele;
        size_t len;
        double score;
        unsigned long rank;
        int found = reverse ?
            zbtreeIteratorSeekLex(zobj->ptr, range->max, range->maxex, 1, &iter, &rank) :
            zbtreeIteratorSeekLex(zobj->ptr, range->min, range->minex, 0, &iter, &rank);

        if (found && offset) {
            if ((!reverse && rank + offset >= zsetLength(zobj)) ||
                (reverse && (unsigned long)offset > rank))
            {
                found = 0;
            } else {
                rank = reverse ? rank - offset : rank + offset;
                found = zbtreeIteratorSeekRank(zobj->ptr, rank, &iter);
            }
        }

        while (found && limit && zbtreeIteratorNext(&iter, reverse, &ele, &len, &score)) {
            /* The seek already placed the iterator inside the near bound, so
             * only the bound we are moving towards has to be rechecked. */
            if (reverse ? !zsetLexValueGteMin(ele, len, range) :
                          !zsetLexValueLteMax(ele, len, range))
                break;
            limit--;
            rangelen++;
            handler->emitResultFromCBuffer(handler, ele, len, score);
        }
    } else {
        serverPanic("Unknown sorted set encoding");
    }

    handler->finalizeResultEmission(handler, rangelen);
}

/* ZRANGEBYLEX <key> <min> <max> [LIMIT offset count] */
void zrangebylexCommand(client *c) {
    zrange_result_handler handler;
    zrangeResultHandlerInit(&handler, c, ZRANGE_CONSUMER_TYPE_CLIENT);
    zrangeGenericCommand(&handler, 1, 0, ZRANGE_LEX, ZRANGE_DIRECTION_FORWARD);
}

/* ZREVRANGEBYLEX <key> <max> <min> [LIMIT offset count] */
void zrevrangebylexCommand(client *c) {
    zrange_result_handler handler;
    zrangeResultHandlerInit(&handler, c, ZRANGE_CONSUMER_TYPE_CLIENT);
    zrangeGenericCommand(&handler, 1, 0, ZRANGE_LEX, ZRANGE_DIRECTION_REVERSE);
}

/**
 * This function handles ZRANGE and ZRANGESTORE, and also the deprecated
 * Z[REV]RANGE[BYSCORE|BYLEX] commands.
 *
 * The simple ZRANGE and ZRANGESTORE can take _AUTO in rangetype and direction,
 * other command pass explicit value.
 *
 * The argc_start points to the src key argument, so following syntax is like:
 * <src> <min> <max> [BYSCORE | BYLEX] [REV] [WITHSCORES] [LIMIT offset count]
 */
void zrangeGenericCommand(zrange_result_handler *handler, int argc_start, int store,
                          zrange_type rangetype, zrange_direction direction)
{
    client *c = handler->client;
    robj *key = c->argv[argc_start];
    zrangespec range;
    zlexrangespec lexrange;
    int minidx = argc_start + 1;
    int maxidx = argc_start + 2;

    /* Options common to all */
    long opt_start = 0;
    long opt_end = 0;
    int opt_withscores = 0;
    long opt_offset = 0;
    long opt_limit = -1;

    /* Step 1: Skip the <src> <min> <max> args and parse remaining optional arguments. */
    for (int j=argc_start + 3; j < c->argc; j++) {
        int leftargs = c->argc-j-1;
        if (!store && !strcasecmp(c->argv[j]->ptr,"withscores")) {
            opt_withscores = 1;
        } else if (!strcasecmp(c->argv[j]->ptr,"limit") && leftargs >= 2) {
            if ((getLongFromObjectOrReply(c, c->argv[j+1], &opt_offset, NULL) != C_OK) ||
                (getLongFromObjectOrReply(c, c->argv[j+2], &opt_limit, NULL) != C_OK))
            {
                return;
            }
            j += 2;
        } else if (direction == ZRANGE_DIRECTION_AUTO &&
                   !strcasecmp(c->argv[j]->ptr,"rev"))
        {
            direction = ZRANGE_DIRECTION_REVERSE;
        } else if (rangetype == ZRANGE_AUTO &&
                   !strcasecmp(c->argv[j]->ptr,"bylex"))
        {
            rangetype = ZRANGE_LEX;
        } else if (rangetype == ZRANGE_AUTO &&
                   !strcasecmp(c->argv[j]->ptr,"byscore"))
        {
            rangetype = ZRANGE_SCORE;
        } else {
            addReplyErrorObject(c,shared.syntaxerr);
            return;
        }
    }

    /* Use defaults if not overridden by arguments. */
    if (direction == ZRANGE_DIRECTION_AUTO)
        direction = ZRANGE_DIRECTION_FORWARD;
    if (rangetype == ZRANGE_AUTO)
        rangetype = ZRANGE_RANK;

    /* Check for conflicting arguments. */
    if (opt_limit != -1 && rangetype == ZRANGE_RANK) {
        addReplyError(c,"syntax error, LIMIT is only supported in combination with either BYSCORE or BYLEX");
        return;
    }
    if (opt_withscores && rangetype == ZRANGE_LEX) {
        addReplyError(c,"syntax error, WITHSCORES not supported in combination with BYLEX");
        return;
    }

    if (direction == ZRANGE_DIRECTION_REVERSE &&
        ((ZRANGE_SCORE == rangetype) || (ZRANGE_LEX == rangetype)))
    {
        /* Range is given as [max,min] */
        int tmp = maxidx;
        maxidx = minidx;
        minidx = tmp;
    }

    /* Step 2: Parse the range. */
    switch (rangetype) {
    case ZRANGE_AUTO:
    case ZRANGE_RANK:
        /* Z[REV]RANGE, ZRANGESTORE [REV]RANGE */
        if ((getLongFromObjectOrReply(c, c->argv[minidx], &opt_start,NULL) != C_OK) ||
            (getLongFromObjectOrReply(c, c->argv[maxidx], &opt_end,NULL) != C_OK))
        {
            return;
        }
        break;

    case ZRANGE_SCORE:
        /* Z[REV]RANGEBYSCORE, ZRANGESTORE [REV]RANGEBYSCORE */
        if (zslParseRange(c->argv[minidx], c->argv[maxidx], &range) != C_OK) {
            addReplyError(c, "min or max is not a float");
            return;
        }
        break;

    case ZRANGE_LEX:
        /* Z[REV]RANGEBYLEX, ZRANGESTORE [REV]RANGEBYLEX */
        if (zslParseLexRange(c->argv[minidx], c->argv[maxidx], &lexrange) != C_OK) {
            addReplyError(c, "min or max not valid string range item");
            return;
        }
        break;
    }

    if (opt_withscores || store) {
        zrangeResultHandlerScoreEmissionEnable(handler);
    }
    zrangeResultHandlerDirectionSet(handler, direction == ZRANGE_DIRECTION_REVERSE);

    /* Step 3: Lookup the key and get the range. */
    kvobj *zobj = lookupKeyRead(c->db, key);
    if (zobj == NULL) {
        if (store) {
            handler->beginResultEmission(handler, -1);
            handler->finalizeResultEmission(handler, 0);
        } else {
            addReply(c, shared.emptyarray);
        }
        goto cleanup;
    }

    if (checkType(c,zobj,OBJ_ZSET)) goto cleanup;

    /* The STORE fast path trusts the order of a btree source only.
     * See zrangeResultEmitCBufferForStore(). */
    handler->source_encoding = zobj->encoding;

    /* Step 4: Pass this to the command-specific handler. The listpack and
     * B+tree range readers never resize zobj (no member index lookup or rehash
     * step), so there is no alloc size to update; a handler that does must
     * sample it around the call. Don't use zobj after the switch: in store
     * mode it may be the destination, which setKey()/dbDelete() replace/free. */
    switch (rangetype) {
    case ZRANGE_AUTO:
    case ZRANGE_RANK:
        genericZrangebyrankCommand(handler, zobj, opt_start, opt_end,
            opt_withscores || store, direction == ZRANGE_DIRECTION_REVERSE);
        break;

    case ZRANGE_SCORE:
        genericZrangebyscoreCommand(handler, &range, zobj, opt_offset,
            opt_limit, direction == ZRANGE_DIRECTION_REVERSE);
        break;

    case ZRANGE_LEX:
        genericZrangebylexCommand(handler, &lexrange, zobj, opt_withscores || store,
            opt_offset, opt_limit, direction == ZRANGE_DIRECTION_REVERSE);
        break;
    }

    /* Instead of returning here, we'll just fall-through the clean-up. */

cleanup:

    if (rangetype == ZRANGE_LEX) {
        zslFreeLexRange(&lexrange);
    }
}

void zcardCommand(client *c) {
    robj *key = c->argv[1];
    kvobj *zobj;

    if ((zobj = lookupKeyReadOrReply(c,key,shared.czero)) == NULL ||
        checkType(c,zobj,OBJ_ZSET)) return;

    addReplyLongLong(c,zsetLength(zobj));
}

void zscoreCommand(client *c) {
    robj *key = c->argv[1];
    kvobj *zobj;
    double score;
    size_t oldsize = 0;

    if ((zobj = lookupKeyReadOrReply(c,key,shared.null[c->resp])) == NULL ||
        checkType(c,zobj,OBJ_ZSET)) return;

    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(zobj);
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        sds ele = c->argv[2]->ptr;
        long i = hashpackFind(HASHPACK_ZSET, zobj->ptr, (unsigned char *)ele, sdslen(ele), NULL);
        if (i < 0) addReplyNull(c);
        else zzpAddReplyScore(c, zobj->ptr, (unsigned int)i);
    } else if (zsetScore(zobj,c->argv[2]->ptr,&score) == C_ERR) {
        addReplyNull(c);
    } else {
        addReplyDouble(c,score);
    }
    if (server.memory_tracking_enabled)
        updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
}

void zmscoreCommand(client *c) {
    robj *key = c->argv[1];
    double score;
    size_t oldsize = 0;
    kvobj *zobj = lookupKeyRead(c->db, key);
    if (checkType(c,zobj,OBJ_ZSET)) return;

    if (server.memory_tracking_enabled && zobj != NULL)
        oldsize = kvobjAllocSize(zobj);
    addReplyArrayLen(c,c->argc - 2);
    if (zobj && zobj->encoding == OBJ_ENCODING_BTREE) {
        for (int j = 2; j < c->argc;) {
            sds members[ZBT_SCORE_BATCH_SIZE];
            double scores[ZBT_SCORE_BATCH_SIZE];
            unsigned int count = c->argc - j;
            if (count > ZBT_SCORE_BATCH_SIZE) count = ZBT_SCORE_BATCH_SIZE;
            for (unsigned int i = 0; i < count; i++) members[i] = c->argv[j+i]->ptr;
            unsigned int found = zbtreeScores(zobj->ptr, members, count, scores);
            for (unsigned int i = 0; i < count; i++) {
                if (found & (1U << i)) addReplyDouble(c, scores[i]);
                else addReplyNull(c);
            }
            j += count;
        }
    } else if (zobj && zobj->encoding == OBJ_ENCODING_HASHPACK) {
        for (int j = 2; j < c->argc; j++) {
            sds ele = c->argv[j]->ptr;
            long i = hashpackFind(HASHPACK_ZSET, zobj->ptr, (unsigned char *)ele, sdslen(ele), NULL);
            if (i < 0) addReplyNull(c);
            else zzpAddReplyScore(c, zobj->ptr, (unsigned int)i);
        }
    } else {
        for (int j = 2; j < c->argc; j++) {
            /* Treat a missing set the same way as an empty set */
            if (zobj == NULL || zsetScore(zobj,c->argv[j]->ptr,&score) == C_ERR) {
                addReplyNull(c);
            } else {
                addReplyDouble(c,score);
            }
        }
    }
    if (server.memory_tracking_enabled && zobj != NULL)
        updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
}

void zrankGenericCommand(client *c, int reverse) {
    robj *key = c->argv[1];
    robj *ele = c->argv[2];
    kvobj *zobj;
    robj* reply;
    long rank;
    int opt_withscore = 0;
    double score;
    size_t oldsize = 0;

    if (c->argc > 4) {
        addReplyErrorArity(c);
        return;
    }
    if (c->argc > 3) {
        if (!strcasecmp(c->argv[3]->ptr, "withscore")) {
            opt_withscore = 1;
        } else {
            addReplyErrorObject(c, shared.syntaxerr);
            return;
        }
    }
    reply = opt_withscore ? shared.nullarray[c->resp] : shared.null[c->resp];
    if ((zobj = lookupKeyReadOrReply(c, key, reply)) == NULL || checkType(c, zobj, OBJ_ZSET)) {
        return;
    }
    /* A module may read a zset emptied by ZPOP from its notification,
     * before the key is deleted. Reply as if the member is missing. */
    if (zsetLength(zobj) == 0) {
        addReply(c, reply);
        return;
    }
    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(zobj);
    serverAssertWithInfo(c, ele, sdsEncodedObject(ele));
    int zpk = zobj->encoding == OBJ_ENCODING_HASHPACK;
    rank = zsetRank(zobj, ele->ptr, reverse, (opt_withscore && !zpk) ? &score : NULL);
    if (server.memory_tracking_enabled)
        updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));
    if (rank >= 0) {
        if (opt_withscore) {
            addReplyArrayLen(c, 2);
        }
        addReplyLongLong(c, rank);
        if (opt_withscore) {
            if (zpk)
                zzpAddReplyScore(c, zobj->ptr,
                                 reverse ? hashpackCount(zobj->ptr) - 1 - (unsigned int)rank : (unsigned int)rank);
            else
                addReplyDouble(c, score);
        }
    } else {
        if (opt_withscore) {
            addReplyNullArray(c);
        } else {
            addReplyNull(c);
        }
    }
}

void zrankCommand(client *c) {
    zrankGenericCommand(c, 0);
}

void zrevrankCommand(client *c) {
    zrankGenericCommand(c, 1);
}

void zscanCommand(client *c) {
    kvobj *o;
    unsigned long long cursor;
    size_t oldsize = 0;

    if (parseScanCursorOrReply(c,c->argv[2],&cursor) == C_ERR) return;
    if ((o = lookupKeyReadOrReply(c,c->argv[1],shared.emptyscan)) == NULL ||
        checkType(c,o,OBJ_ZSET)) return;
    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(o);
    scanGenericCommand(c,o,cursor);
    if (server.memory_tracking_enabled)
        updateSlotAllocSize(c->db, getKeySlot(c->argv[1]->ptr), o, oldsize, kvobjAllocSize(o));
}

/* Reply with the 'count' lowest (ZSET_MIN) or highest (ZSET_MAX) ranked
 * members and their scores, in pop order, without removing them. Each reply
 * is a copy, so the members can be deleted afterwards. */
static void zsetReplyEdge(client *c, robj *zobj, int where, long count, int use_nested_array) {
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = zobj->ptr;
        unsigned int n = hashpackCount(zp);
        serverAssertWithInfo(c,zobj,n > 0);
        hashpackPos pos;
        hashpackPosSeek(HASHPACK_ZSET, zp, where == ZSET_MAX ? n - 1 : 0, &pos);
        for (long i = 0; i < count; i++) {
            zzpAddReplyMember(c, zp, &pos, use_nested_array, 1);
            if (i + 1 < count) zzpStep(zp, &pos, where == ZSET_MAX);
        }
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *lp = zobj->ptr;
        unsigned char *eptr = lpSeek(lp,where == ZSET_MAX ? -2 : 0);
        serverAssertWithInfo(c,zobj,eptr != NULL);
        unsigned char *sptr = lpNext(lp,eptr);
        serverAssertWithInfo(c,zobj,sptr != NULL);
        for (long i = 0; i < count; i++) {
            zzlAddReply(c,eptr,sptr,use_nested_array);
            if (i == count - 1) break;
            if (where == ZSET_MAX)
                zzlPrev(lp,&eptr,&sptr);
            else
                zzlNext(lp,&eptr,&sptr);
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeIterator iter;
        serverAssert(zbtreeIteratorStart(zobj->ptr, where == ZSET_MAX, &iter));
        for (long i = 0; i < count; i++) {
            const unsigned char *raw;
            size_t len;
            double score;
            serverAssert(zbtreeIteratorNext(&iter, where == ZSET_MAX, &raw, &len, &score));
            if (use_nested_array) addReplyArrayLen(c, 2);
            addReplyBulkCBuffer(c, raw, len);
            addReplyDouble(c, score);
        }
    } else {
        serverPanic("Unknown sorted set encoding");
    }
}

/* Delete the 'count' lowest (ZSET_MIN) or highest (ZSET_MAX) ranked members,
 * editing the hashpack, the listpack, or each B+tree leaf, once for the whole
 * range. */
static void zsetDeleteEdge(robj *zobj, int where, long count) {
    unsigned long len = zsetLength(zobj);
    serverAssert(count > 0 && (unsigned long)count <= len);

    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        /* Hashpack indexes are 0-based. */
        unsigned int first = where == ZSET_MAX ? len - count : 0;
        zobj->ptr = hashpackDeleteRange(HASHPACK_ZSET, zobj->ptr, first, count);
        zzpDebugVerify(zobj->ptr);
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        /* Listpack ranks are 1-based. */
        unsigned int start = where == ZSET_MAX ? len - count + 1 : 1;
        zobj->ptr = zzlDeleteRangeByRank(zobj->ptr,start,start+count-1,NULL);
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        if (count == 1) {
            /* Reach the first or last leaf directly, without a rank lookup. */
            zbtreeDeleteEdge(zobj->ptr, where == ZSET_MAX);
        } else {
            /* B+tree ranks are 0-based. */
            unsigned long start = where == ZSET_MAX ? len - count : 0;
            serverAssert(zbtreeDeleteRangeByRank(zobj->ptr, start,
                start + count - 1) == (unsigned long)count);
        }
    } else {
        serverPanic("Unknown sorted set encoding");
    }
}

/* This command implements the generic zpop operation, used by:
 * ZPOPMIN, ZPOPMAX, BZPOPMIN, BZPOPMAX and ZMPOP. This function is also used
 * inside blocked.c in the unblocking stage of BZPOPMIN, BZPOPMAX and BZMPOP.
 *
 * If 'emitkey' is true also the key name is emitted, useful for the blocking
 * behavior of BZPOP[MIN|MAX], since we can block into multiple keys.
 * Or in ZMPOP/BZMPOP, because we also can take multiple keys.
 *
 * 'count' is the number of elements requested to pop, or -1 for plain single pop.
 *
 * 'use_nested_array' when false it generates a flat array (with or without key name).
 * When true, it generates a nested 2 level array of field + score pairs, or 3 level when emitkey is set.
 *
 * 'reply_nil_when_empty' when true we reply a NIL if we are not able to pop up any elements.
 * Like in ZMPOP/BZMPOP we reply with a structured nested array containing key name
 * and member + score pairs. In these commands, we reply with null when we have no result.
 * Otherwise in ZPOPMIN/ZPOPMAX we reply an empty array by default.
 *
 * 'deleted' is an optional output argument to get an indication
 * if the key got deleted by this function.
 * */
void genericZpopCommand(client *c, robj **keyv, int keyc, int where, int emitkey,
                        long count, int use_nested_array, int reply_nil_when_empty, int *deleted) {
    int idx;
    robj *key = NULL;
    robj *zobj = NULL;
    size_t oldsize = 0;

    if (deleted) *deleted = 0;

    /* Check type and break on the first error, otherwise identify candidate. */
    idx = 0;
    while (idx < keyc) {
        key = keyv[idx++];
        zobj = lookupKeyWrite(c->db,key);
        if (!zobj) continue;
        if (checkType(c,zobj,OBJ_ZSET)) return;
        break;
    }

    /* No candidate for zpopping, return empty. */
    if (!zobj) {
        if (reply_nil_when_empty) {
            addReplyNullArray(c);
        } else {
            addReply(c,shared.emptyarray);
        }
        return;
    }

    if (count == 0) {
        /* ZPOPMIN/ZPOPMAX with count 0. */
        addReply(c, shared.emptyarray);
        return;
    }

    /* When count is -1, we need to correct it to 1 for plain single pop. */
    if (count == -1) count = 1;

    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(zobj);
    long llen = zsetLength(zobj);
    long rangelen = (count > llen) ? llen : count;

    if (!use_nested_array && !emitkey) {
        /* ZPOPMIN/ZPOPMAX with or without COUNT option in RESP2. */
        addReplyArrayLen(c, rangelen * 2);
    } else if (use_nested_array && !emitkey) {
        /* ZPOPMIN/ZPOPMAX with COUNT option in RESP3. */
        addReplyArrayLen(c, rangelen);
    } else if (!use_nested_array && emitkey) {
        /* BZPOPMIN/BZPOPMAX in RESP2 and RESP3. */
        addReplyArrayLen(c, rangelen * 2 + 1);
        addReplyBulk(c, key);
    } else if (use_nested_array && emitkey) {
        /* ZMPOP/BZMPOP in RESP2 and RESP3. */
        addReplyArrayLen(c, 2);
        addReplyBulk(c, key);
        addReplyArrayLen(c, rangelen);
    }

    /* Reply with all the popped members first, then delete them. The first
     * one is deleted on its own, so the keyspace event fires after one member
     * is gone, as it always has, and the rest as one rank range. Keyspace
     * zsets are only HASHPACK, LISTPACK or BTREE, SKIPLIST is a temporary
     * encoding. */
    zsetReplyEdge(c,zobj,where,rangelen,use_nested_array);
    zsetDeleteEdge(zobj,where,1);
    server.dirty++;

    char *events[2] = {"zpopmin","zpopmax"};
    notifyKeyspaceEvent(NOTIFY_ZSET,events[where],key,c->db->id);

    if (rangelen > 1) {
        zsetDeleteEdge(zobj,where,rangelen-1);
        server.dirty += rangelen-1;
    }

    if (server.memory_tracking_enabled)
        updateSlotAllocSize(c->db, getKeySlot(key->ptr), zobj, oldsize, kvobjAllocSize(zobj));

    int64_t oldlen = llen, newlen = llen - rangelen;

    /* Remove the key, if indeed needed. */
    if (zsetLength(zobj) == 0) {
        if (deleted) *deleted = 1;

        dbDeleteSkipKeysizesUpdate(c->db, key);
        notifyKeyspaceEvent(NOTIFY_GENERIC,"del",key,c->db->id);

        newlen = -1; 
    }
    updateKeysizesHist(c->db, OBJ_ZSET, oldlen, newlen);
    keyModified(c, c->db, key, (newlen > 0) ? zobj : NULL, 1);

    if (c->cmd->proc == zmpopCommand) {
        /* Always replicate it as ZPOP[MIN|MAX] with COUNT option instead of ZMPOP. */
        robj *count_obj = createStringObjectFromLongLong((count > llen) ? llen : count);
        rewriteClientCommandVector(c, 3,
                                   (where == ZSET_MAX) ? shared.zpopmax : shared.zpopmin,
                                   key, count_obj);
        decrRefCount(count_obj);
    }
}

/* ZPOPMIN/ZPOPMAX key [<count>] */
void zpopMinMaxCommand(client *c, int where) {
    if (c->argc > 3) {
        addReplyErrorObject(c,shared.syntaxerr);
        return;
    }

    long count = -1; /* -1 for plain single pop. */
    if (c->argc == 3 && getPositiveLongFromObjectOrReply(c, c->argv[2], &count, NULL) != C_OK)
        return;

    /* Respond with a single (flat) array in RESP2 or if count is -1
     * (returning a single element). In RESP3, when count > 0 use nested array. */
    int use_nested_array = (c->resp > 2 && count != -1);

    genericZpopCommand(c, &c->argv[1], 1, where, 0, count, use_nested_array, 0, NULL);
}

/* ZPOPMIN key [<count>] */
void zpopminCommand(client *c) {
    zpopMinMaxCommand(c, ZSET_MIN);
}

/* ZPOPMAX key [<count>] */
void zpopmaxCommand(client *c) {
    zpopMinMaxCommand(c, ZSET_MAX);
}

/* BZPOPMIN, BZPOPMAX, BZMPOP actual implementation.
 *
 * 'numkeys' is the number of keys.
 *
 * 'timeout_idx' parameter position of block timeout.
 *
 * 'where' ZSET_MIN or ZSET_MAX.
 *
 * 'count' is the number of elements requested to pop, or -1 for plain single pop.
 *
 * 'use_nested_array' when false it generates a flat array (with or without key name).
 * When true, it generates a nested 3 level array of keyname, field + score pairs.
 * */
void blockingGenericZpopCommand(client *c, robj **keys, int numkeys, int where,
                                int timeout_idx, long count, int use_nested_array, int reply_nil_when_empty) {
    robj *o;
    robj *key;
    uint64_t timeout;
    int j;

    if (getMonotonicTimeoutFromObjectOrReply(c, c->argv[timeout_idx], &timeout, UNIT_SECONDS) != C_OK)
        return;

    for (j = 0; j < numkeys; j++) {
        key = keys[j];
        o = lookupKeyWrite(c->db,key);
        /* Non-existing key, move to next key. */
        if (o == NULL) continue;

        if (checkType(c,o,OBJ_ZSET)) return;

        long llen = zsetLength(o);
        /* Empty zset, move to next key. */
        if (llen == 0) continue;

        /* Non empty zset, this is like a normal ZPOP[MIN|MAX]. */
        genericZpopCommand(c, &key, 1, where, 1, count, use_nested_array, reply_nil_when_empty, NULL);

        if (count == -1) {
            /* Replicate it as ZPOP[MIN|MAX] instead of BZPOP[MIN|MAX]. */
            rewriteClientCommandVector(c,2,
                                       (where == ZSET_MAX) ? shared.zpopmax : shared.zpopmin,
                                       key);
        } else {
            /* Replicate it as ZPOP[MIN|MAX] with COUNT option. */
            robj *count_obj = createStringObjectFromLongLong((count > llen) ? llen : count);
            rewriteClientCommandVector(c, 3,
                                       (where == ZSET_MAX) ? shared.zpopmax : shared.zpopmin,
                                       key, count_obj);
            decrRefCount(count_obj);
        }

        return;
    }

    /* If we are not allowed to block the client and the zset is empty the only thing
     * we can do is treating it as a timeout (even with timeout 0). */
    if (c->flags & CLIENT_DENY_BLOCKING) {
        addReplyNullArray(c);
        return;
    }

    /* If the keys do not exist we must block */
    blockForKeys(c,BLOCKED_ZSET,keys,numkeys,timeout,0);
}

// BZPOPMIN key [key ...] timeout
void bzpopminCommand(client *c) {
    blockingGenericZpopCommand(c, c->argv+1, c->argc-2, ZSET_MIN, c->argc-1, -1, 0, 0);
}

// BZPOPMAX key [key ...] timeout
void bzpopmaxCommand(client *c) {
    blockingGenericZpopCommand(c, c->argv+1, c->argc-2, ZSET_MAX, c->argc-1, -1, 0, 0);
}

static void zrandmemberReplyWithListpack(client *c, unsigned int count, listpackEntry *keys, listpackEntry *vals) {
    for (unsigned long i = 0; i < count; i++) {
        if (vals && c->resp > 2)
            addReplyArrayLen(c,2);
        if (keys[i].sval)
            addReplyBulkCBuffer(c, keys[i].sval, keys[i].slen);
        else
            addReplyBulkLongLong(c, keys[i].lval);
        if (vals) {
            if (vals[i].sval) {
                addReplyDouble(c, zzlStrtod(vals[i].sval,vals[i].slen));
            } else
                addReplyDouble(c, vals[i].lval);
        }
    }
}

/* How many times bigger should be the zset compared to the requested size
 * for us to not use the "walk the whole zset" strategy? Read later in the
 * implementation for more info. */
#define ZRANDMEMBER_SUB_STRATEGY_MUL 3

/* If client is trying to ask for a very large number of random elements,
 * queuing may consume an unlimited amount of memory, so we want to limit
 * the number of randoms per time. */
#define ZRANDMEMBER_RANDOM_SAMPLE_LIMIT 1000

/* Return a uniform random integer in [0, n). Unlike randomULong() % n it
 * draws 64 bits on every build (where long is 32 bits, randomULong() is the
 * 31-bit random()) and rejects the last, partial multiple of n, so there is
 * no modulo bias. */
static unsigned long zrandmemberRandBelow(unsigned long n) {
    uint64_t r, x;
    debugServerAssert(n > 0);
    do {
        r = genrand64_int64();
        x = r % n;
    } while (r - x > UINT64_MAX - (n - 1));
    return (unsigned long)x;
}

void zrandmemberWithCountCommand(client *c, long l, int withscores) {
    unsigned long count, size;
    int uniq = 1;
    kvobj *zsetobj;
    size_t oldsize = 0;

    if ((zsetobj = lookupKeyReadOrReply(c, c->argv[1], shared.emptyarray))
        == NULL || checkType(c, zsetobj, OBJ_ZSET)) return;
    size = zsetLength(zsetobj);

    if(l >= 0) {
        count = (unsigned long) l;
    } else {
        count = -l;
        uniq = 0;
    }

    /* If count is zero, serve it ASAP to avoid special cases later. The set
     * can also be empty when a module reads it from the notification of a
     * pop that removed its last member, before the key is deleted. */
    if (count == 0 || size == 0) {
        addReply(c,shared.emptyarray);
        return;
    }

    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(zsetobj);

    /* CASE 1: The count was negative, so the extraction method is just:
     * "return N random elements" sampling the whole set every time.
     * This case is trivial and can be served without auxiliary data
     * structures. This case is the only one that also needs to return the
     * elements in random order. */
    if (!uniq || count == 1) {
        if (withscores && c->resp == 2)
            addReplyArrayLen(c, count*2);
        else
            addReplyArrayLen(c, count);
        if (zsetobj->encoding == OBJ_ENCODING_SKIPLIST) {
            zset *zs = zsetobj->ptr;
            while (count--) {
                dictEntry *de = dictGetFairRandomKey(zs->dict);
                zskiplistNode *znode = dictGetKey(de);
                sds key = zslGetNodeElement(znode);
                if (withscores && c->resp > 2)
                    addReplyArrayLen(c,2);
                addReplyBulkCBuffer(c, key, sdslen(key));
                if (withscores) {
                    addReplyDouble(c, znode->score);
                }
                if (c->flags & CLIENT_CLOSE_ASAP)
                    break;
            }
        } else if (zsetobj->encoding == OBJ_ENCODING_HASHPACK) {
            unsigned char *zp = zsetobj->ptr;
            while (count--) {
                hashpackPos pos;
                hashpackPosSeek(HASHPACK_ZSET, zp, zrandmemberRandBelow(size), &pos);
                zzpAddReplyMember(c, zp, &pos, withscores && c->resp > 2, withscores);
                if (c->flags & CLIENT_CLOSE_ASAP)
                    break;
            }
        } else if (zsetobj->encoding == OBJ_ENCODING_LISTPACK) {
            listpackEntry *keys, *vals = NULL;
            unsigned long limit, sample_count;
            limit = count > ZRANDMEMBER_RANDOM_SAMPLE_LIMIT ? ZRANDMEMBER_RANDOM_SAMPLE_LIMIT : count;
            keys = zmalloc(sizeof(listpackEntry)*limit);
            if (withscores)
                vals = zmalloc(sizeof(listpackEntry)*limit);
            while (count) {
                sample_count = count > limit ? limit : count;
                count -= sample_count;
                lpRandomPairs(zsetobj->ptr, sample_count, keys, vals, 2);
                zrandmemberReplyWithListpack(c, sample_count, keys, vals);
                if (c->flags & CLIENT_CLOSE_ASAP)
                    break;
            }
            zfree(keys);
            zfree(vals);
        } else if (zsetobj->encoding == OBJ_ENCODING_BTREE) {
            while (count--) {
                listpackEntry key;
                double score;
                zsetTypeRandomElement(zsetobj, size, &key, withscores ? &score : NULL);
                if (withscores && c->resp > 2)
                    addReplyArrayLen(c,2);
                addReplyBulkCBuffer(c, key.sval, key.slen);
                if (withscores)
                    addReplyDouble(c, score);
                if (c->flags & CLIENT_CLOSE_ASAP)
                    break;
            }
        }
        goto out;
    }

    /* Zero the fields this caller does not set, such as 'noscore'. */
    zsetopsrc src = {0};
    zsetopval zval;
    src.subject = zsetobj;
    src.type = zsetobj->type;
    src.encoding = zsetobj->encoding;
    zuiInitIterator(&src);
    memset(&zval, 0, sizeof(zval));

    /* Initiate reply count, RESP3 responds with nested array, RESP2 with flat one. */
    long reply_size = count < size ? count : size;
    if (withscores && c->resp == 2)
        addReplyArrayLen(c, reply_size*2);
    else
        addReplyArrayLen(c, reply_size);

    /* CASE 2:
    * The number of requested elements is greater than the number of
    * elements inside the zset: simply return the whole zset. */
    if (count >= size) {
        while (zuiNext(&src, &zval)) {
            if (withscores && c->resp > 2)
                addReplyArrayLen(c,2);
            zuiBufferFromValue(&zval);
            addReplyBulkCBuffer(c, zval.estr, zval.elen);
            if (withscores)
                addReplyDouble(c, zval.score);
        }
        zuiClearIterator(&src);
        goto out;
    }

    /* CASE 2.5 listpack only. Sampling unique elements, in non-random order.
     * Listpack encoded zsets are meant to be relatively small, so
     * ZRANDMEMBER_SUB_STRATEGY_MUL isn't necessary and we rather not make
     * copies of the entries. Instead, we emit them directly to the output
     * buffer.
     *
     * And it is inefficient to repeatedly pick one random element from a
     * listpack in CASE 4. So we use this instead. */
    if (zsetobj->encoding == OBJ_ENCODING_HASHPACK) {
        /* Selection sampling over the indexes: one forward walk that emits
         * each member with probability needed/remaining, a uniform sample
         * of distinct members in set order, like the listpack's. */
        unsigned char *zp = zsetobj->ptr;
        unsigned long needed = count, remaining = size;
        hashpackPos pos = {0, 0};
        while (needed) {
            if (zrandmemberRandBelow(remaining) < needed) {
                zzpAddReplyMember(c, zp, &pos, withscores && c->resp > 2, withscores);
                needed--;
            }
            remaining--;
            if (needed) hashpackPosNext(HASHPACK_ZSET, zp, &pos);
        }
        zuiClearIterator(&src);
        goto out;
    }

    if (zsetobj->encoding == OBJ_ENCODING_LISTPACK) {
        listpackEntry *keys, *vals = NULL;
        keys = zmalloc(sizeof(listpackEntry)*count);
        if (withscores)
            vals = zmalloc(sizeof(listpackEntry)*count);
        serverAssert(lpRandomPairsUnique(zsetobj->ptr, count, keys, vals, 2) == count);
        zrandmemberReplyWithListpack(c, count, keys, vals);
        zfree(keys);
        zfree(vals);
        zuiClearIterator(&src);
        goto out;
    }

    /* CASE 3:
     * The number of elements inside the zset is not greater than
     * ZRANDMEMBER_SUB_STRATEGY_MUL times the number of requested elements.
     * In this case we walk the B+ tree once in descending score order, like
     * CASE 2, and emit each member with probability needed/remaining
     * (selection sampling). The result is a uniform sample, with no
     * temporary dict and no member copies.
     *
     * This is done because if the number of requested elements is just
     * a bit less than the number of elements in the set, the natural approach
     * used into CASE 4 is highly inefficient. Listpack is served by CASE 2.5;
     * other encodings fall through to CASE 4. */
    if (zsetobj->encoding == OBJ_ENCODING_BTREE &&
        count*ZRANDMEMBER_SUB_STRATEGY_MUL > size)
    {
        unsigned long needed = count, remaining = size;
        zbtreeIterator iter;
        const unsigned char *ele;
        size_t len;
        double score;
        int aborted = 0;
        /* A separate iterator, not src's: zuiNext() decodes every member,
         * and this walk skips the ones it does not select. */
        int started = zbtreeIteratorStart(zsetobj->ptr, 1, &iter);
        serverAssert(started);
        while (needed) {
            if (zrandmemberRandBelow(remaining) >= needed) {
                /* Not selected: step over it without decoding it. */
                if (!zbtreeIteratorNext(&iter, 1, NULL, NULL, NULL)) break;
            } else {
                if (!zbtreeIteratorNext(&iter, 1, &ele, &len,
                                        withscores ? &score : NULL)) break;
                if (withscores && c->resp > 2)
                    addReplyArrayLen(c,2);
                addReplyBulkCBuffer(c, ele, len);
                if (withscores)
                    addReplyDouble(c, score);
                needed--;
                if (c->flags & CLIENT_CLOSE_ASAP) {
                    aborted = 1;
                    break;
                }
            }
            remaining--;
        }
        /* The reply length was already sent, so a short walk would corrupt
         * the protocol. Stopping for a client being closed is the only
         * allowed early exit. */
        serverAssert(needed == 0 || aborted);
    }

    /* CASE 4: We have a big zset compared to the requested number of elements.
     * In this case we can simply get random elements from the zset and add
     * to the temporary set, trying to eventually get enough unique elements
     * to reach the specified count. */
    else {
        /* Hashtable encoding (generic implementation) */
        unsigned long added = 0;
        dict *d = dictCreate(&hashDictType);
        dictExpand(d, count);

        while (added < count) {
            listpackEntry key;
            double score;
            zsetTypeRandomElement(zsetobj, size, &key, withscores ? &score: NULL);

            /* Try to add the object to the dictionary. If it already exists
            * free it, otherwise increment the number of objects we have
            * in the result dictionary. */
            sds skey = zsetSdsFromListpackEntry(&key);
            if (dictAdd(d,skey,NULL) != DICT_OK) {
                sdsfree(skey);
                continue;
            }
            added++;

            if (withscores && c->resp > 2)
                addReplyArrayLen(c,2);
            zsetReplyFromListpackEntry(c, &key);
            if (withscores)
                addReplyDouble(c, score);
        }

        /* Release memory */
        dictRelease(d);
    }
    zuiClearIterator(&src);
out:
    if (server.memory_tracking_enabled)
        updateSlotAllocSize(c->db, getKeySlot(c->argv[1]->ptr), zsetobj, oldsize, kvobjAllocSize(zsetobj));
}

/* ZRANDMEMBER key [<count> [WITHSCORES]] */
void zrandmemberCommand(client *c) {
    long l;
    int withscores = 0;
    kvobj *zset;
    listpackEntry ele;
    size_t oldsize = 0;

    if (c->argc >= 3) {
        if (getRangeLongFromObjectOrReply(c,c->argv[2],-LONG_MAX,LONG_MAX,&l,NULL) != C_OK) return;
        if (c->argc > 4 || (c->argc == 4 && strcasecmp(c->argv[3]->ptr,"withscores"))) {
            addReplyErrorObject(c,shared.syntaxerr);
            return;
        } else if (c->argc == 4) {
            withscores = 1;
            if (l < -LONG_MAX/2 || l > LONG_MAX/2) {
                addReplyError(c,"value is out of range");
                return;
            }
        }
        zrandmemberWithCountCommand(c, l, withscores);
        return;
    }

    /* Handle variant without <count> argument. Reply with simple bulk string */
    if ((zset = lookupKeyReadOrReply(c,c->argv[1],shared.null[c->resp]))== NULL ||
        checkType(c,zset,OBJ_ZSET)) {
        return;
    }

    /* See zrandmemberWithCountCommand(). */
    if (zsetLength(zset) == 0) {
        addReplyNull(c);
        return;
    }

    if (server.memory_tracking_enabled)
        oldsize = kvobjAllocSize(zset);
    zsetTypeRandomElement(zset, zsetLength(zset), &ele,NULL);
    zsetReplyFromListpackEntry(c,&ele);
    if (server.memory_tracking_enabled)
        updateSlotAllocSize(c->db, getKeySlot(c->argv[1]->ptr), zset, oldsize, kvobjAllocSize(zset));
}

/* ZMPOP/BZMPOP
 *
 * 'numkeys_idx' parameter position of key number.
 * 'is_block' this indicates whether it is a blocking variant. */
void zmpopGenericCommand(client *c, int numkeys_idx, int is_block) {
    long j;
    long numkeys = 0;      /* Number of keys. */
    int where = 0;         /* ZSET_MIN or ZSET_MAX. */
    long count = -1;       /* Reply will consist of up to count elements, depending on the zset's length. */

    /* Parse the numkeys. */
    if (getRangeLongFromObjectOrReply(c, c->argv[numkeys_idx], 1, LONG_MAX,
                                      &numkeys, "numkeys should be greater than 0") != C_OK)
        return;

    /* Parse the where. where_idx: the index of where in the c->argv. */
    long where_idx = numkeys_idx + numkeys + 1;
    if (where_idx >= c->argc) {
        addReplyErrorObject(c, shared.syntaxerr);
        return;
    }
    if (zsetGetPositionOrReply(c, c->argv[where_idx], &where) != C_OK)
        return;

    /* Parse the optional arguments. */
    for (j = where_idx + 1; j < c->argc; j++) {
        char *opt = c->argv[j]->ptr;
        int moreargs = (c->argc - 1) - j;

        if (count == -1 && !strcasecmp(opt, "COUNT") && moreargs) {
            j++;
            if (getRangeLongFromObjectOrReply(c, c->argv[j], 1, LONG_MAX,
                                              &count,"count should be greater than 0") != C_OK)
                return;
        } else {
            addReplyErrorObject(c, shared.syntaxerr);
            return;
        }
    }

    if (count == -1) count = 1;

    if (is_block) {
        /* BLOCK. We will handle CLIENT_DENY_BLOCKING flag in blockingGenericZpopCommand. */
        blockingGenericZpopCommand(c, c->argv+numkeys_idx+1, numkeys, where, 1, count, 1, 1);
    } else {
        /* NON-BLOCK */
        genericZpopCommand(c, c->argv+numkeys_idx+1, numkeys, where, 1, count, 1, 1, NULL);
    }
}

/* ZMPOP numkeys key [<key> ...] MIN|MAX [COUNT count] */
void zmpopCommand(client *c) {
    zmpopGenericCommand(c, 1, 0);
}

/* BZMPOP timeout numkeys key [<key> ...] MIN|MAX [COUNT count] */
void bzmpopCommand(client *c) {
    zmpopGenericCommand(c, 2, 1);
}

/*-----------------------------------------------------------------------------
 * ZMOVE, BZMOVE and ZMOVEMEMBER
 *
 * All three take members out of the source sorted set and put them, with
 * their scores, into the destination. They only differ in how the members
 * are selected, so they share the state below and three steps: zmoveBegin()
 * validates both keys, zmoveAdd() handles the destination side of one member
 * and replies with it, zmoveEnd() settles both keys. Removing the members
 * from the source is left to each selection method.
 *----------------------------------------------------------------------------*/

typedef struct {
    client *c;
    robj *srckey, *dstkey;
    kvobj *src, *dst;                /* 'dst' is NULL until the first add creates it. */
    unsigned long srclen, dstlen;    /* Lengths before the move. */
    size_t src_oldsize, dst_oldsize; /* Allocation sizes before the move. */

    /* Reply. */
    unsigned long hint;              /* Upper bound on the members to move. */
    int exact;                       /* 'hint' is exact: it's also the reply length. */
    void *deferred;                  /* Reply length to set at the end, if not exact. */

    /* A new destination fed ascending members from a B+tree source can append
     * them without searching. It may start as a listpack, so the batch is only
     * created once it's a B+tree. */
    int append;                      /* The append path applies. */
    zbtreeAppendBatch *batch;        /* Created lazily, finished by zmoveEnd(). */

    /* Counters. */
    unsigned long moved;             /* Members moved so far. */
    unsigned long added;             /* Moved members new to the destination. */
    unsigned long updated;           /* Moved members that overwrote a destination score. */
} zmoveCtx;

/* Look up and validate the 'srckey' and 'dstkey' sorted sets. Returns 1 if
 * members can be moved. Otherwise the client was replied to and 0 is returned:
 * nothing can be moved out of a missing source, nor from a sorted set to itself. */
static int zmoveBegin(client *c, zmoveCtx *ctx, robj *srckey, robj *dstkey) {
    memset(ctx, 0, sizeof(*ctx));
    ctx->c = c;
    ctx->srckey = srckey;
    ctx->dstkey = dstkey;

    /* A missing source has nothing to move: reply nil without even looking
     * at the destination. */
    ctx->src = lookupKeyWriteOrReply(c, ctx->srckey, shared.nullarray[c->resp]);
    if (ctx->src == NULL || checkType(c, ctx->src, OBJ_ZSET)) return 0;

    /* The destination may be missing, it's created by the first add. */
    ctx->dst = lookupKeyWrite(c->db, ctx->dstkey);
    if (checkType(c, ctx->dst, OBJ_ZSET)) return 0;

    /* Moving members of a sorted set into itself changes nothing. */
    if (ctx->src == ctx->dst || zsetLength(ctx->src) == 0) {
        addReplyNullArray(c);
        return 0;
    }

    /* Lengths before the move, for the keysizes histogram. Sizes are taken
     * before any member lookup, which can finish a B+tree rehash. */
    ctx->srclen = zsetLength(ctx->src);
    if (ctx->dst) ctx->dstlen = zsetLength(ctx->dst);
    if (server.memory_tracking_enabled) {
        ctx->src_oldsize = kvobjAllocSize(ctx->src);
        if (ctx->dst) ctx->dst_oldsize = kvobjAllocSize(ctx->dst);
    }
    return 1;
}

/* Put a source member into the destination, which is created if needed, and
 * reply with it. 'flags' may hold ZADD_IN_NX or ZADD_IN_XX: 0 is returned if
 * that left the member out, so it must stay in the source. Otherwise returns 1,
 * and a member the destination already had now has the source score. */
static int zmoveAdd(zmoveCtx *ctx, sds ele, double score, int flags) {
    client *c = ctx->c;

    if (ctx->dst == NULL) {
        /* XX can't match without a destination, so don't create one. */
        if (flags & ZADD_IN_XX) return 0;
        robj *o = zsetTypeCreate(ctx->hint, sdslen(ele));
        ctx->dst = dbAdd(c->db, ctx->dstkey, &o);
        if (server.memory_tracking_enabled)
            ctx->dst_oldsize = kvobjAllocSize(ctx->dst);
    }

    if (ctx->append && ctx->dst->encoding == OBJ_ENCODING_BTREE) {
        /* Each member is new to the destination and sorts after all it has,
         * so there's no need to search the B+tree for it. */
        serverAssert(ctx->dstlen == 0);
        if (!ctx->batch) ctx->batch = zbtreeAppendBatchCreate(ctx->dst->ptr);
        zbtreeAppendBatchAdd(ctx->batch, score, (unsigned char *)ele, sdslen(ele));
        ctx->added++;
    } else {
        /* Scores of existing members are never NaN, so this can't fail. */
        int out = 0;
        serverAssert(zsetAdd(ctx->dst, score, ele, flags, &out, NULL));
        if (out & ZADD_OUT_NOP) return 0;
        if (out & ZADD_OUT_ADDED) ctx->added++;
        if (out & ZADD_OUT_UPDATED) ctx->updated++;
    }

    /* The array header goes out with the first moved member, since moving
     * none replies nil instead. A known length is written directly: a deferred
     * one costs an extra reply node, which shows on single-member moves. */
    if (ctx->moved++ == 0) {
        if (ctx->exact)
            addReplyArrayLen(c, ctx->hint);
        else
            ctx->deferred = addReplyDeferredLen(c);
    }
    addReplyArrayLen(c, 2);
    addReplyBulkCBuffer(c, ele, sdslen(ele));
    addReplyDouble(c, score);
    return 1;
}

/* Complete the reply and settle both keys once the moved members are gone
 * from the source. 'event' is the keyspace event for the source. */
static void zmoveEnd(zmoveCtx *ctx, const char *event) {
    client *c = ctx->c;
    redisDb *db = c->db;

    /* An exact reply length was already sent, so every add must have moved. */
    serverAssert(!ctx->exact || ctx->moved == ctx->hint);
    if (ctx->batch) zbtreeAppendBatchFinish(ctx->batch);

    /* Even if nothing moved, member lookups may have advanced the rehashing
     * of a B+tree member index. */
    if (server.memory_tracking_enabled) {
        updateSlotAllocSize(db, getKeySlot(ctx->srckey->ptr), ctx->src,
                            ctx->src_oldsize, kvobjAllocSize(ctx->src));
        if (ctx->dst)
            updateSlotAllocSize(db, getKeySlot(ctx->dstkey->ptr), ctx->dst,
                                ctx->dst_oldsize, kvobjAllocSize(ctx->dst));
    }

    /* Nothing moved: neither key changed, so just reply nil. */
    if (ctx->moved == 0) {
        addReplyNullArray(c);
        return;
    }

    /* Fill in the reply length if it wasn't known upfront. */
    if (ctx->deferred) setDeferredArrayLen(c, ctx->deferred, ctx->moved);

    /* Settle the source, deleting it once emptied. */
    int64_t newlen = ctx->srclen - ctx->moved;
    notifyKeyspaceEvent(NOTIFY_ZSET, event, ctx->srckey, db->id);
    if (newlen == 0) {
        dbDeleteSkipKeysizesUpdate(db, ctx->srckey);
        notifyKeyspaceEvent(NOTIFY_GENERIC, "del", ctx->srckey, db->id);
        newlen = -1; /* Means the key got deleted. */
    }
    updateKeysizesHist(db, OBJ_ZSET, ctx->srclen, newlen);
    keyModified(c, db, ctx->srckey, newlen > 0 ? ctx->src : NULL, 1);
    server.dirty += ctx->moved;

    /* The destination is untouched if it had every moved member already,
     * with the same score. */
    if (ctx->added)
        updateKeysizesHist(db, OBJ_ZSET, ctx->dstlen, ctx->dstlen + ctx->added);
    if (ctx->added || ctx->updated) {
        keyModified(c, db, ctx->dstkey, ctx->dst, 1);
        notifyKeyspaceEvent(NOTIFY_ZSET, "zadd", ctx->dstkey, db->id);
        server.dirty += ctx->added + ctx->updated;
    }
}

/* Resolve a score range into a rank range of 'zobj': returns the number of
 * members in 'range', and stores the 0-based rank of the first in '*start'. */
static unsigned long zsetScoreRangeToRank(robj *zobj, zrangespec *range, unsigned long *start) {
    unsigned long n = 0;

    *start = 0;
    if (zobj->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned int first;
        n = zzpScoreRangeCount(zobj->ptr, range, &first);
        *start = first;
    } else if (zobj->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = zobj->ptr, *eptr = lpSeek(zl, 0), *sptr;

        while (eptr != NULL) {
            sptr = lpNext(zl, eptr);
            serverAssert(sptr != NULL);
            double score = zzlGetScore(sptr);
            if (!zslValueGteMin(score, range))
                (*start)++;
            else if (zslValueLteMax(score, range))
                n++;
            else
                break;
            eptr = lpNext(zl, sptr);
        }
    } else if (zobj->encoding == OBJ_ENCODING_BTREE) {
        zbtreeIterator iter;

        n = zbtreeCountByScore(zobj->ptr, range->min, range->minex, range->max, range->maxex);
        if (n) serverAssert(zbtreeIteratorSeekScore(zobj->ptr, range->min, range->minex,
                                                    0, &iter, start));
    } else {
        serverPanic("Unknown sorted set encoding");
    }
    return n;
}

/* Move the 'n' source members found from the 0-based rank 'start' on, going
 * down the ranks if 'reverse'. A rank range is read in place, and then deleted
 * as a whole, as the source can't change in between: there's no need to copy
 * the members, nor to look each of them up again in order to delete it. */
static void zmoveRankRange(zmoveCtx *ctx, unsigned long start, unsigned long n, int reverse) {
    robj *src = ctx->src;
    unsigned long first = reverse ? start + 1 - n : start; /* Lowest rank. */
    sds ele = sdsempty();

    ctx->hint = n;
    ctx->exact = 1;
    /* Only a B+tree or hashpack source is sorted and free of repeats by construction; a
     * restored listpack may be neither, so its members take the checked add. */
    ctx->append = !reverse && ctx->dst == NULL &&
                  (src->encoding == OBJ_ENCODING_BTREE || src->encoding == OBJ_ENCODING_HASHPACK);
    if (src->encoding == OBJ_ENCODING_HASHPACK) {
        unsigned char *zp = src->ptr;
        hashpackPos pos;
        hashpackPosSeek(HASHPACK_ZSET, zp, start, &pos);
        for (unsigned long i = 0; i < n; i++) {
            unsigned char buf[HASHPACK_ENTRY_BUF];
            size_t len;
            const unsigned char *raw = hashpackKeyString(HASHPACK_ZSET, zp, pos.idx, pos.off, buf, &len);
            ele = sdscpylen(ele, (const char *)raw, len);
            zmoveAdd(ctx, ele, hashpackScoreAt(zp, pos.idx), ZADD_IN_NONE);
            if (i + 1 < n) zzpStep(zp, &pos, reverse);
        }
        src->ptr = hashpackDeleteRange(HASHPACK_ZSET, zp, first, n);
        zzpDebugVerify(src->ptr);
    } else if (src->encoding == OBJ_ENCODING_LISTPACK) {
        unsigned char *zl = src->ptr, *eptr, *sptr;
        char buf[LONG_STR_SIZE];
        size_t len;

        eptr = lpSeek(zl, 2 * start);
        serverAssert(eptr != NULL);
        sptr = lpNext(zl, eptr);
        for (unsigned long i = 0; i < n; i++) {
            const unsigned char *raw = zzlDecodeElement(eptr, buf, sizeof(buf), &len);
            ele = sdscpylen(ele, (const char *)raw, len);
            zmoveAdd(ctx, ele, zzlGetScore(sptr), ZADD_IN_NONE);
            if (reverse)
                zzlPrev(zl, &eptr, &sptr);
            else
                zzlNext(zl, &eptr, &sptr);
        }
        src->ptr = zzlDeleteRangeByRank(zl, first + 1, first + n, NULL);
    } else if (src->encoding == OBJ_ENCODING_BTREE) {
        zbtreeIterator iter;
        const unsigned char *raw;
        size_t len;
        double score;

        serverAssert(zbtreeIteratorSeekRank(src->ptr, start, &iter));
        for (unsigned long i = 0; i < n; i++) {
            serverAssert(zbtreeIteratorNext(&iter, reverse, &raw, &len, &score));
            ele = sdscpylen(ele, (const char *)raw, len);
            zmoveAdd(ctx, ele, score, ZADD_IN_NONE);
        }
        serverAssert(zbtreeDeleteRangeByRank(src->ptr, first, first + n - 1) == n);
    } else {
        serverPanic("Unknown sorted set encoding");
    }
    sdsfree(ele);
}

/* ZMOVE and BZMOVE implementation: move up to 'count' members from the 'where'
 * end of the source or, if 'range' is not NULL, the lowest ones having a score
 * in that range. Either way the members are a range of consecutive ranks.
 * Returns the number of members moved. */
static unsigned long zmoveGenericCommand(client *c, robj *srckey, robj *dstkey, int where,
                                         zrangespec *range, long count)
{
    zmoveCtx ctx;
    unsigned long start = 0, n;
    const char *event;

    if (!zmoveBegin(c, &ctx, srckey, dstkey)) return 0;

    if (range) {
        n = zsetScoreRangeToRank(ctx.src, range, &start);
        event = "zrem";
    } else {
        n = ctx.srclen;
        if (where == ZSET_MAX) start = ctx.srclen - 1;
        event = where == ZSET_MAX ? "zpopmax" : "zpopmin";
    }
    n = min(n, (unsigned long)count);
    if (n) zmoveRankRange(&ctx, start, n, where == ZSET_MAX);
    zmoveEnd(&ctx, event);
    return ctx.moved;
}

/* ZMOVEMEMBER source destination [NX | XX] MEMBERS num-members member [member ...]
 *
 * The counted MEMBERS block keeps options unambiguous even when a member is
 * literally named NX or XX, and lets options appear before or after it.
 * Conditions refer to the destination; members that fail a condition remain
 * in the source. */
void zmovememberCommand(client *c) {
    int condition = ZADD_IN_NONE, first = 0;
    long num = 0;

    for (int j = 3; j < c->argc; j++) {
        char *opt = c->argv[j]->ptr;
        if (!strcasecmp(opt, "NX") && !(condition & ZADD_IN_NX)) {
            condition |= ZADD_IN_NX;
        } else if (!strcasecmp(opt, "XX") && !(condition & ZADD_IN_XX)) {
            condition |= ZADD_IN_XX;
        } else if (!strcasecmp(opt, "MEMBERS") && !first && j + 1 < c->argc) {
            if (getRangeLongFromObjectOrReply(c, c->argv[j + 1], 1, LONG_MAX, &num,
                    "Number of members must be a positive integer") != C_OK)
                return;
            first = j + 2;
            if (num > c->argc - first) {
                addReplyError(c, "The `num-members` parameter must match the number of arguments");
                return;
            }
            j += num + 1; /* Skip the count and the members. */
        } else {
            addReplyErrorObject(c, shared.syntaxerr);
            return;
        }
    }
    if (!first) {
        addReplyError(c, "Mandatory argument MEMBERS is missing");
        return;
    }
    if ((condition & ZADD_IN_NX) && (condition & ZADD_IN_XX)) {
        addReplyError(c, "XX and NX options at the same time are not compatible");
        return;
    }

    zmoveCtx ctx;
    if (!zmoveBegin(c, &ctx, c->argv[1], c->argv[2])) return;

    ctx.hint = min((unsigned long)num, ctx.srclen);
    for (int j = first; j < first + num && ctx.moved < ctx.srclen; j++) {
        sds ele = c->argv[j]->ptr;
        double score;

        /* Skip members not in the source, including repeats of a moved one. */
        if (zsetScore(ctx.src, ele, &score) == C_ERR) continue;

        /* zsetAdd() applies NX | XX; a member failing it stays in the source. */
        if (zmoveAdd(&ctx, ele, score, condition))
            serverAssertWithInfo(c, ctx.src, zsetDel(ctx.src, ele));
    }
    zmoveEnd(&ctx, "zrem");
}

/* Parse the "[COUNT count]" tail of ZMOVE and BZMOVE, expected at argv[idx].
 * '*count' is left untouched if there's none. */
static int zmoveParseCountOrReply(client *c, int idx, long *count) {
    if (idx == c->argc) return C_OK;
    if (idx + 2 != c->argc || strcasecmp(c->argv[idx]->ptr, "COUNT")) {
        addReplyErrorObject(c, shared.syntaxerr);
        return C_ERR;
    }
    return getRangeLongFromObjectOrReply(c, c->argv[idx + 1], 1, LONG_MAX, count,
                                         "count should be greater than 0");
}

/* ZMOVE source destination <MIN | MAX | BYSCORE score-min score-max> [COUNT count] */
void zmoveCommand(client *c) {
    zrangespec range;
    int byscore = !strcasecmp(c->argv[3]->ptr, "BYSCORE");
    int where = ZSET_MIN;
    long count;

    if (byscore) {
        if (c->argc < 6) {
            addReplyErrorArity(c);
            return;
        }
        if (zslParseRange(c->argv[4], c->argv[5], &range) != C_OK) {
            addReplyError(c, "min or max is not a float");
            return;
        }
        count = LONG_MAX; /* The whole range, unless COUNT is given. */
    } else {
        if (zsetGetPositionOrReply(c, c->argv[3], &where) != C_OK) return;
        count = 1;
    }

    if (zmoveParseCountOrReply(c, byscore ? 6 : 4, &count) != C_OK) return;
    zmoveGenericCommand(c, c->argv[1], c->argv[2], where, byscore ? &range : NULL, count);
}

/* BZMOVE source destination <MIN | MAX> timeout [COUNT count] */
void bzmoveCommand(client *c) {
    uint64_t timeout;
    int where;
    long count = 1;
    if (zsetGetPositionOrReply(c, c->argv[3], &where) != C_OK) return;
    if (getMonotonicTimeoutFromObjectOrReply(c, c->argv[4], &timeout, UNIT_SECONDS) != C_OK) return;
    if (zmoveParseCountOrReply(c, 5, &count) != C_OK) return;

    kvobj *sobj = lookupKeyWrite(c->db, c->argv[1]);
    if (checkType(c, sobj, OBJ_ZSET)) return;

    /* A non-empty source takes the non-blocking path, which also replies nil
     * for equal keys and checks the destination type. */
    if (sobj && zsetLength(sobj) > 0) {
        if (zmoveGenericCommand(c, c->argv[1], c->argv[2], where, NULL, count) == 0) return;

        /* Propagate the non-blocking operation, retaining its explicit batch cap. */
        if (c->argc == 7)
            rewriteClientCommandVector(c, 6, shared.zmove, c->argv[1], c->argv[2],
                                       c->argv[3], c->argv[5], c->argv[6]);
        else
            rewriteClientCommandVector(c, 4, shared.zmove, c->argv[1], c->argv[2], c->argv[3]);
        return;
    }

    /* Nothing can ever move from a key to itself, so never block on it. */
    if (c->flags & CLIENT_DENY_BLOCKING || equalStringObjects(c->argv[1], c->argv[2])) {
        addReplyNullArray(c);
        return;
    }

    /* Wait for at least one member, then move up to COUNT. The destination
     * type is checked on re-execution, before any source mutation. */
    blockForKeys(c, BLOCKED_ZSET, c->argv + 1, 1, timeout, 0);
}

#ifdef REDIS_TEST
#include <assert.h>
#include "testhelp.h"

/* Verify the entire skiplist structure for debugging purposes:
 * - Header node has correct structure
 * - Level is correct (highest non-NULL level)
 * - Forward and backward pointers are correct
 * - Scores are in sorted order (with lexicographic tie-breaking)
 * - Node levels stored in level[0].span are correct
 * - Span values across all levels sum to zsl->length
 * - Length matches actual node count
 * - Tail pointer is correct
 *
 * Panics with detailed error message if any invariant is violated. */
static void zslDebugVerifyStruct(zskiplist *zsl) {
    zskiplistNode *x;
    unsigned long length = 0;
    int i;

    /* Verify header node */
    serverAssert(zsl->header != NULL);
    serverAssert(zslGetNodeInfo(zsl->header)->sdsoffset == ZSL_OFFSET_NO_ELE);
    serverAssert(zsl->header->backward == NULL);

    /* Verify level is in valid range */
    serverAssert(zsl->level >= 1 && zsl->level <= ZSKIPLIST_MAXLEVEL);

    /* Verify that all levels >= zsl->level in header are NULL */
    for (i = zsl->level; i < ZSKIPLIST_MAXLEVEL; i++) {
        serverAssert(zsl->header->level[i].forward == NULL);
        serverAssert(zsl->header->level[i].span == 0);
    }

    /* Verify that level zsl->level-1 has at least one node (if list is not empty) */
    if (zsl->length > 0) {
        serverAssert(zsl->header->level[zsl->level-1].forward != NULL);
    }

    /* Single pass: verify forward/backward pointers, scores, node levels, and accumulate spans */
    x = zsl->header->level[0].forward;
    zskiplistNode *prev = NULL;

    while (x) {
        length++;

        /* Verify backward pointer */
        serverAssert(x->backward == prev);

        /* Verify node has valid element */
        serverAssert(zslGetNodeInfo(x)->sdsoffset != ZSL_OFFSET_NO_ELE);

        /* Verify node level is in valid range */
        unsigned long node_level = zslGetNodeInfo(x)->levels;
        serverAssert(node_level >= 1 && node_level <= ZSKIPLIST_MAXLEVEL);

        /* Verify score ordering */
        if (x->level[0].forward) {
            zskiplistNode *next = x->level[0].forward;
            serverAssert(next->score > x->score ||
                       (next->score == x->score && sdscmp(zslGetNodeElement(next), zslGetNodeElement(x)) > 0));
        }

        /* Verify spans are correct for all levels this node participates in.
         * Note: level 0 doesn't store span (it stores node level), so start from level 1.
         *
         * Span semantics:
         * - If forward != NULL: span represents distance to next node at this level (must be > 0)
         * - If forward == NULL: span represents number of nodes after this node at level 0
         *   (needed for zslGetRankByNode optimization) */
        for (i = 1; i < (int)node_level; i++) {
            if (x->level[i].forward) {
                /* Verify span is positive when there's a next node */
                serverAssert(x->level[i].span > 0);
            } else {
                /* When forward is NULL, span should equal the number of nodes after this node.
                 * We can verify this by counting remaining nodes at level 0. */
                unsigned long nodes_after = 0;
                zskiplistNode *temp = x->level[0].forward;
                while (temp) {
                    nodes_after++;
                    temp = temp->level[0].forward;
                }
                serverAssert(x->level[i].span == nodes_after);
            }
        }

        prev = x;
        x = x->level[0].forward;
    }

    /* Verify length matches actual count */
    serverAssert(length == zsl->length);

    /* Verify tail pointer */
    if (zsl->length == 0) {
        serverAssert(zsl->tail == NULL);
    } else {
        serverAssert(zsl->tail == prev);
        serverAssert(zsl->tail->level[0].forward == NULL);
    }

    /* Verify that the sum of spans at each level is consistent.
     * At each level, we traverse from header following forward pointers and sum all spans.
     * The sum should equal the rank of the last node at that level.
     * If the last node at a level is the tail, the sum should equal zsl->length. */
    for (i = 1; i < zsl->level; i++) {
        unsigned long span_sum = 0;
        zskiplistNode *last_at_level = zsl->header;
        x = zsl->header;
        while (x->level[i].forward) {
            span_sum += x->level[i].span;
            x = x->level[i].forward;
            last_at_level = x;
        }
        /* If the last node at this level is the tail, span sum should equal length */
        if (last_at_level == zsl->tail) {
            serverAssert(span_sum == zsl->length);
        } else {
            /* Otherwise, span sum should be less than length */
            serverAssert(span_sum < zsl->length);
        }
    }
}

int zsetTest(int argc, char **argv, int flags) {
    UNUSED(argc);
    UNUSED(argv);
    UNUSED(flags);

    printf("Testing skiplist operations with structure verification\n");

    const int N = 1000;
    zskiplist *zsl = zslCreate();

    /* Store inserted elements for later deletion */
    typedef struct {
        double score;
        sds ele;
        zskiplistNode *node;
    } InsertedElement;

    InsertedElement *elements = zmalloc(sizeof(InsertedElement) * N);

    /* Seed random number generator for reproducible tests */
    srand(12345);

    printf("Inserting %d elements with scores 0-100 (with duplicates)...\n", N);

    /* Insert N elements with random scores between 0 and 100 */
    for (int i = 0; i < N; i++) {
        double score = (double)(rand() % 101); /* 0 to 100 */
        char buf[32];
        snprintf(buf, sizeof(buf), "elem%d", i);
        sds ele = sdsnew(buf);

        zskiplistNode *node = zslInsert(zsl, score, ele);

        /* Store for later deletion - keep a copy of the element name */
        elements[i].score = score;
        elements[i].ele = ele;
        elements[i].node = node;

        /* Verify structure after each insertion */
        zslDebugVerifyStruct(zsl);

        /* Query the inserted element */
        unsigned long rank = zslGetRank(zsl, score, ele);
        assert(rank != 0);

        /* Verify we can get the element by rank */
        zskiplistNode *found = zslGetElementByRank(zsl, rank);
        assert(found != NULL && found == node);

        /* Verify rank by node */
        unsigned long node_rank = zslGetRankByNode(zsl, node);
        assert(node_rank == rank);
    }

    test_cond("Insert N elements with verification",
        zsl->length == (unsigned long)N);

    printf("Deleting %d elements...\n", N);

    /* Delete all elements in reverse order */
    for (int i = N - 1; i >= 0; i--) {
        double score = elements[i].score;
        sds ele = elements[i].ele;

        /* Verify element exists before deletion with valid rank */
        unsigned long rank = zslGetRank(zsl, score, ele);
        assert(rank >= 1 && rank <= (unsigned long)(i + 1));

        /* Delete the element - zslDelete frees the node's SDS string */
        zslDelete(zsl, elements[i].node);

        /* Verify structure after each deletion */
        zslDebugVerifyStruct(zsl);
        sdsfree(elements[i].ele);
    }

    test_cond("Delete N elements with verification",
        zsl->length == 0 && zsl->tail == NULL);

    zfree(elements);
    zslFree(zsl);

    printf("Testing LISTPACK->BTREE conversion\n");
    {
        /* Member strings are named by (49 - i), the OPPOSITE of insertion/
         * score order, so score order and member-lexicographic order are
         * inversely correlated throughout -- a conversion that silently
         * ordered by member instead of score would get caught, instead of
         * accidentally agreeing because the two happened to correlate. */
        unsigned char *zl = lpNew(0);
        char namebuf[32];
        for (int i = 0; i < 50; i++) {
            snprintf(namebuf, sizeof(namebuf), "member:%04d", 49 - i);
            sds ele = sdsnew(namebuf);
            zl = zzlInsert(zl, ele, (double)i);
            sdsfree(ele);
        }

        /* Swap the last two entries' relative order by appending them in
         * reverse (zzlInsertAt(..., NULL, ...) always appends, ignoring
         * sort order) onto an otherwise-sorted prefix -- no duplicates, just
         * misordered. */
        unsigned char *zl2 = lpNew(0);
        for (int i = 0; i < 48; i++) {
            snprintf(namebuf, sizeof(namebuf), "member:%04d", 49 - i);
            sds ele = sdsnew(namebuf);
            zl2 = zzlInsertAt(zl2, NULL, ele, (double)i);
            sdsfree(ele);
        }
        sds elehigh = sdsnew("member:0000"); /* i=49 */
        sds elelow = sdsnew("member:0001");  /* i=48 */
        zl2 = zzlInsertAt(zl2, NULL, elehigh, 49.0);
        zl2 = zzlInsertAt(zl2, NULL, elelow, 48.0);
        sdsfree(elehigh);
        sdsfree(elelow);

        /* Each member is positioned by its own B+tree descent, so a sorted
         * and a misordered (but duplicate-free) source must both produce a
         * correct, fully sorted B+tree. */
        robj sortedobj = {.encoding = OBJ_ENCODING_LISTPACK, .ptr = zl, .type = OBJ_ZSET};
        zsetConvertAndExpand(&sortedobj, OBJ_ENCODING_BTREE, 50);
        robj unsortedobj = {.encoding = OBJ_ENCODING_LISTPACK, .ptr = zl2, .type = OBJ_ZSET};
        zsetConvertAndExpand(&unsortedobj, OBJ_ENCODING_BTREE, 50);

        int sorted_ok = 1, unsorted_ok = 1;
        int sorted_len = 0, unsorted_len = 0;
        double prevscore;
        zbtreeIterator iter;
        const unsigned char *ele;
        size_t elelen;
        double score;

        zbtreeIteratorStart(sortedobj.ptr, 0, &iter);
        prevscore = -1;
        while (zbtreeIteratorNext(&iter, 0, &ele, &elelen, &score)) {
            if (score < prevscore) sorted_ok = 0;
            prevscore = score;
            sorted_len++;
        }
        zbtreeIteratorStart(unsortedobj.ptr, 0, &iter);
        prevscore = -1;
        while (zbtreeIteratorNext(&iter, 0, &ele, &elelen, &score)) {
            if (score < prevscore) unsorted_ok = 0;
            prevscore = score;
            unsorted_len++;
        }
        test_cond("Sorted source conversion yields a correctly sorted, complete B+tree",
            sorted_ok && sorted_len == 50);
        test_cond("Misordered source conversion also yields a correctly sorted, complete B+tree",
            unsorted_ok && unsorted_len == 50);

        zbtreeFree(sortedobj.ptr);
        zbtreeFree(unsortedobj.ptr);
    }

    printf("Testing HASHPACK conversions\n");
    {
        /* Same shape as above: members ordered against their scores, plus
         * integer members and a tie on score 7 ordered by member. */
        unsigned char *zl = lpNew(0);
        char namebuf[32];
        for (int i = 0; i < 50; i++) {
            if (i % 5 == 0)
                snprintf(namebuf, sizeof(namebuf), "%d", -1000 * i);
            else
                snprintf(namebuf, sizeof(namebuf), "member:%04d", 49 - i);
            sds ele = sdsnew(namebuf);
            zl = zzlInsert(zl, ele, i == 8 ? 7.0 : i + 0.25 * (i % 3));
            sdsfree(ele);
        }
        unsigned char *zp = hashpackFromListpack(HASHPACK_ZSET, lpDup(zl));
        test_cond("A sorted listpack converts to a hashpack", zp != NULL && hashpackCount(zp) == 50);
        hashpackVerify(HASHPACK_ZSET, zp);

        /* The self-check says what is wrong: a tag, a tier wider than the
         * scores need, or what deep sanitization rejects. */
        const char *err = NULL;
        unsigned char *corrupt = hashpackDup(zp);
        hashpackTags(HASHPACK_ZSET, corrupt)[3] ^= 1;
        test_cond("hashpackValidate() catches a wrong tag",
            !hashpackValidate(HASHPACK_ZSET, corrupt, &err) && !strcmp(err, "tag mismatch"));
        hashpackFree(corrupt);
        corrupt = hashpackWiden(hashpackDup(zp), HASHPACK_TIER_TEXT | (HASHPACK_TEXT_MAX + 1));
        test_cond("hashpackValidate() catches a tier wider than the scores need",
            !hashpackValidate(HASHPACK_ZSET, corrupt, &err) && !strcmp(err, "tier wider than the scores need"));
        hashpackFree(corrupt);
        corrupt = hashpackDup(zp);
        hashpackLens(HASHPACK_ZSET, corrupt)[0] ^= 0x7f;
        test_cond("hashpackValidate() catches a broken layout",
            !hashpackValidate(HASHPACK_ZSET, corrupt, &err) && !strcmp(err, "fails deep sanitization"));
        hashpackFree(corrupt);

        unsigned char *back = hashpackToListpack(HASHPACK_ZSET, zp);
        test_cond("hashpackToListpack() gives back the same listpack bytes",
            lpBytes(back) == lpBytes(zl) && memcmp(back, zl, lpBytes(zl)) == 0);
        lpFree(back);

        /* A misordered listpack and one repeating a member are refused. */
        unsigned char *bad = lpNew(0);
        sds a = sdsnew("a"), b = sdsnew("b");
        bad = zzlInsertAt(bad, NULL, b, 1);
        bad = zzlInsertAt(bad, NULL, a, 1);
        test_cond("An unordered listpack stays a listpack", hashpackFromListpack(HASHPACK_ZSET, bad) == NULL);
        lpFree(bad);
        bad = lpNew(0);
        bad = zzlInsertAt(bad, NULL, a, 1);
        bad = zzlInsertAt(bad, NULL, b, 2);
        bad = zzlInsertAt(bad, NULL, a, 3);
        test_cond("A listpack repeating a member stays a listpack", hashpackFromListpack(HASHPACK_ZSET, bad) == NULL);
        lpFree(bad);
        sdsfree(a);
        sdsfree(b);

        /* hashpack -> btree -> hashpack keeps the order and every member. */
        robj obj = {.encoding = OBJ_ENCODING_HASHPACK, .ptr = zp, .type = OBJ_ZSET};
        zsetConvertAndExpand(&obj, OBJ_ENCODING_BTREE, 50);
        test_cond("A hashpack converts to a complete B+tree",
            obj.encoding == OBJ_ENCODING_BTREE && zbtreeLength(obj.ptr) == 50);
        zsetConvertAndExpand(&obj, OBJ_ENCODING_HASHPACK, 50);
        hashpackVerify(HASHPACK_ZSET, obj.ptr);
        back = hashpackToListpack(HASHPACK_ZSET, obj.ptr);
        test_cond("And the B+tree converts back to the same hashpack contents",
            obj.encoding == OBJ_ENCODING_HASHPACK &&
            lpBytes(back) == lpBytes(zl) && memcmp(back, zl, lpBytes(zl)) == 0);
        lpFree(back);
        hashpackFree(obj.ptr);
        lpFree(zl);
    }

    return 0;
}
#endif
