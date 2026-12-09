/* tracking.c - Client side caching: keys tracking and invalidation
 *
 * Copyright (c) 2019-Present, Redis Ltd.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#include "server.h"

/* The tracking table is constituted by a radix tree of keys, each pointing
 * to a radix tree of client IDs, used to track the clients that may have
 * certain keys in their local, client side, cache.
 *
 * When a client enables tracking with "CLIENT TRACKING on", each key served to
 * the client is remembered in the table mapping the keys to the client IDs.
 * Later, when a key is modified, all the clients that may have local copy
 * of such key will receive an invalidation message.
 *
 * Clients will normally take frequently requested objects in memory, removing
 * them when invalidation messages are received. */
rax *TrackingTable = NULL;
rax *PrefixTable = NULL;
uint64_t TrackingTableTotalItems = 0; /* Total number of IDs stored across
                                         the whole tracking table. This gives
                                         an hint about the total memory we
                                         are using server side for CSC. */
robj *TrackingChannelName;

/* This is the structure that we have as value of the PrefixTable, and
 * represents the list of keys modified, and the list of clients that need
 * to be notified, for a given prefix. */
typedef struct bcastState {
    rax *keys;      /* Keys modified in the current event loop cycle. */
    rax *clients;   /* Clients subscribed to the notification events for this
                       prefix. */
} bcastState;

/* Remove the tracking state from the client 'c'. Note that there is not much
 * to do for us here, if not to decrement the counter of the clients in
 * tracking mode, because we just store the ID of the client in the tracking
 * table, so we'll remove the ID reference in a lazy way. Otherwise when a
 * client with many entries in the table is removed, it would cost a lot of
 * time to do the cleanup. */
void disableTracking(client *c) {
    /* If this client is in broadcasting mode, we need to unsubscribe it
     * from all the prefixes it is registered to. */
    if (c->flags & CLIENT_TRACKING_BCAST) {
        raxIterator ri;
        raxStart(&ri,c->client_tracking_prefixes);
        raxSeek(&ri,"^",NULL,0);
        while(raxNext(&ri)) {
            void *result;
            int found = raxFind(PrefixTable,ri.key,ri.key_len,&result);
            serverAssert(found);
            bcastState *bs = result;
            raxRemove(bs->clients,(unsigned char*)&c,sizeof(c),NULL);
            /* Was it the last client? Remove the prefix from the
             * table. */
            if (raxSize(bs->clients) == 0) {
                raxFree(bs->clients);
                raxFree(bs->keys);
                zfree(bs);
                raxRemove(PrefixTable,ri.key,ri.key_len,NULL);
            }
        }
        raxStop(&ri);
        raxFree(c->client_tracking_prefixes);
        c->client_tracking_prefixes = NULL;
    }

    /* Clear flags and adjust the count. */
    if (c->flags & CLIENT_TRACKING) {
        server.tracking_clients--;
        c->flags &= ~(CLIENT_TRACKING|CLIENT_TRACKING_BROKEN_REDIR|
                      CLIENT_TRACKING_BCAST|CLIENT_TRACKING_OPTIN|
                      CLIENT_TRACKING_OPTOUT|CLIENT_TRACKING_CACHING|
                      CLIENT_TRACKING_NOLOOP);
    }
}

/* A prefix of the BCAST prefixes list, together with its position in the
 * command arguments. Used to sort the prefixes without losing track of the
 * order in which the user provided them. */
typedef struct {
    robj *prefix;
    size_t idx;
} bcastPrefixEntry;

/* Return 1 if the first 'len' bytes of 's1' and 's2' are equal, where
 * 'len' is the length of the shorter string, i.e. one of the strings is a
 * prefix of the other (or they are equal). Otherwise return 0. */
static int stringCheckPrefix(unsigned char *s1, size_t s1_len, unsigned char *s2, size_t s2_len) {
    size_t min_length = s1_len < s2_len ? s1_len : s2_len;
    return memcmp(s1,s2,min_length) == 0;
}

/* Lexicographic order, a shorter string sorts before a longer string that
 * it is a prefix of. */
static int bcastPrefixEntryCompare(const void *a, const void *b) {
    const bcastPrefixEntry *ea = a, *eb = b;
    sds sa = ea->prefix->ptr, sb = eb->prefix->ptr;
    size_t la = sdslen(sa), lb = sdslen(sb);
    int cmp = memcmp(sa,sb,la < lb ? la : lb);
    if (cmp != 0) return cmp;
    if (la != lb) return la < lb ? -1 : 1;
    return ea->idx < eb->idx ? -1 : (ea->idx > eb->idx);
}

/* Check if 'prefix' collides with one of the prefixes stored in 'prefixes'
 * (a rax whose keys are prefixes that are known not to collide with one
 * another). If so, return 1 and set '*collision' to a new sds with the
 * colliding prefix, otherwise return 0.
 *
 * Since the keys of 'prefixes' do not collide with each other, a collision can
 * only be caused by the smallest key that is >= 'prefix' (if 'prefix' is a
 * prefix of it) or by the biggest key that is <= 'prefix' (if it is a prefix
 * of 'prefix'). Any key sorted between a key K and a string starting with K
 * also starts with K, so no other key can be the one colliding.
 * This takes O(log(N)) rather than a scan of all the keys.
 *
 * The only exception to the keys not colliding is the empty prefix, which
 * enableTracking() registers implicitly when BCAST is enabled without any
 * PREFIX, even if the client already has other prefixes. The empty prefix
 * matches every key, so it collides with every prefix and is checked first. */
static int prefixCollidesWithRax(rax *prefixes, unsigned char *prefix, size_t len, sds *collision) {
    int found = 0;
    void *unused;
    raxIterator ri;
    if (raxFind(prefixes,(unsigned char*)"",0,&unused)) {
        *collision = sdsempty();
        return 1;
    }
    raxStart(&ri,prefixes);
    if (raxSeek(&ri,">=",prefix,len) && raxNext(&ri) &&
        stringCheckPrefix(ri.key,ri.key_len,prefix,len))
    {
        found = 1;
    } else if (raxSeek(&ri,"<=",prefix,len) && raxPrev(&ri) &&
               stringCheckPrefix(ri.key,ri.key_len,prefix,len))
    {
        found = 1;
    }
    if (found) *collision = sdsnewlen(ri.key,ri.key_len);
    raxStop(&ri);
    return found;
}

/* Check if any of the provided prefixes collide with one another or
 * with an existing prefix for the client. A collision is defined as two 
 * prefixes that will emit an invalidation for the same key. If no prefix 
 * collision is found, 1 is return, otherwise 0 is returned and the client 
 * has an error emitted describing the error.
 *
 * The check takes O(N*log(N) + N*log(M)) for N new prefixes and M existing
 * prefixes. This matters since N is controlled by the user. */
int checkPrefixCollisionsOrReply(client *c, robj **prefixes, size_t numprefix) {
    /* Check input list has no overlap with existing prefixes. */
    if (c->client_tracking_prefixes) {
        for (size_t i = 0; i < numprefix; i++) {
            sds collision;
            if (prefixCollidesWithRax(c->client_tracking_prefixes,
                    (unsigned char *)prefixes[i]->ptr,
                    sdslen(prefixes[i]->ptr),&collision))
            {
                addReplyErrorFormat(c,
                    "Prefix '%s' overlaps with an existing prefix '%s'. "
                    "Prefixes for a single client must not overlap.",
                    (unsigned char *)prefixes[i]->ptr,
                    (unsigned char *)collision);
                sdsfree(collision);
                return 0;
            }
        }
    }

    /* Check input has no overlap with itself. After sorting, if a prefix
     * collides with any other one it also collides with its neighbor, since
     * everything sorted between a string and a string starting with it also
     * starts with it. So only adjacent entries need to be compared. */
    if (numprefix < 2) return 1;
    bcastPrefixEntry *sorted = zmalloc(sizeof(*sorted) * numprefix);
    for (size_t i = 0; i < numprefix; i++) {
        sorted[i].prefix = prefixes[i];
        sorted[i].idx = i;
    }
    qsort(sorted,numprefix,sizeof(*sorted),bcastPrefixEntryCompare);
    for (size_t i = 0; i + 1 < numprefix; i++) {
        robj *a = sorted[i].prefix, *b = sorted[i+1].prefix;
        if (stringCheckPrefix(a->ptr,sdslen(a->ptr),b->ptr,sdslen(b->ptr))) {
            /* Report the pair in the order the user provided it. */
            if (sorted[i].idx > sorted[i+1].idx) { robj *t = a; a = b; b = t; }
            addReplyErrorFormat(c,
                "Prefix '%s' overlaps with another provided prefix '%s'. "
                "Prefixes for a single client must not overlap.",
                (unsigned char *)a->ptr,
                (unsigned char *)b->ptr);
            zfree(sorted);
            return 0;
        }
    }
    zfree(sorted);
    return 1;
}

/* Set the client 'c' to track the prefix 'prefix'. If the client 'c' is
 * already registered for the specified prefix, no operation is performed. */
void enableBcastTrackingForPrefix(client *c, char *prefix, size_t plen) {
    void *result;
    bcastState *bs;
    /* If this is the first client subscribing to such prefix, create
     * the prefix in the table. */
    raxNodeLink link;
    if (!raxFindLink(PrefixTable,(unsigned char*)prefix,plen,&result,&link)) {
        bs = zmalloc(sizeof(*bs));
        bs->keys = raxNew();
        bs->clients = raxNewEx(0, NULL, sizeof(client *));
        raxInsertAt(PrefixTable,(unsigned char*)prefix,plen,bs,NULL,&link);
    } else {
        bs = result;
    }
    if (raxTryInsert(bs->clients,(unsigned char*)&c,sizeof(c),NULL,NULL)) {
        if (c->client_tracking_prefixes == NULL)
            c->client_tracking_prefixes = raxNew();
        raxInsert(c->client_tracking_prefixes,
                  (unsigned char*)prefix,plen,NULL,NULL);
    }
}

/* Enable the tracking state for the client 'c', and as a side effect allocates
 * the tracking table if needed. If the 'redirect_to' argument is non zero, the
 * invalidation messages for this client will be sent to the client ID
 * specified by the 'redirect_to' argument. Note that if such client will
 * eventually get freed, we'll send a message to the original client to
 * inform it of the condition. Multiple clients can redirect the invalidation
 * messages to the same client ID. */
void enableTracking(client *c, uint64_t redirect_to, uint64_t options, robj **prefix, size_t numprefix) {
    if (!(c->flags & CLIENT_TRACKING)) server.tracking_clients++;
    c->flags |= CLIENT_TRACKING;
    c->flags &= ~(CLIENT_TRACKING_BROKEN_REDIR|CLIENT_TRACKING_BCAST|
                  CLIENT_TRACKING_OPTIN|CLIENT_TRACKING_OPTOUT|
                  CLIENT_TRACKING_NOLOOP);
    c->client_tracking_redirection = redirect_to;

    /* This may be the first client we ever enable. Create the tracking
     * table if it does not exist. */
    if (TrackingTable == NULL) {
        TrackingTable = raxNew();
        PrefixTable = raxNew();
        TrackingChannelName = createStringObject("__redis__:invalidate",20);
    }

    /* For broadcasting, set the list of prefixes in the client. */
    if (options & CLIENT_TRACKING_BCAST) {
        c->flags |= CLIENT_TRACKING_BCAST;
        if (numprefix == 0) enableBcastTrackingForPrefix(c,"",0);
        for (size_t j = 0; j < numprefix; j++) {
            sds sdsprefix = prefix[j]->ptr;
            enableBcastTrackingForPrefix(c,sdsprefix,sdslen(sdsprefix));
        }
    }

    /* Set the remaining flags that don't need any special handling. */
    c->flags |= options & (CLIENT_TRACKING_OPTIN|CLIENT_TRACKING_OPTOUT|
                           CLIENT_TRACKING_NOLOOP);
}

/* This function is called after the execution of a readonly command in the
 * case the client 'c' has keys tracking enabled and the tracking is not
 * in BCAST mode. It will populate the tracking invalidation table according
 * to the keys the user fetched, so that Redis will know what are the clients
 * that should receive an invalidation message with certain groups of keys
 * are modified. */
void trackingRememberKeys(client *tracking, client *executing) {
    /* Shard channels are treated as special keys for client
     * library to rely on `COMMAND` command to discover the node
     * to connect to. These channels don't need to be tracked. */
    if (executing->cmd->flags & CMD_PUBSUB) {
        return;
    }

    /* Return if we are in optin/out mode and the right CACHING command
     * was/wasn't given in order to modify the default behavior. */
    uint64_t optin = tracking->flags & CLIENT_TRACKING_OPTIN;
    uint64_t optout = tracking->flags & CLIENT_TRACKING_OPTOUT;
    uint64_t caching_given = tracking->flags & CLIENT_TRACKING_CACHING;
    if ((optin && !caching_given) || (optout && caching_given)) return;

    getKeysResult result = GETKEYS_RESULT_INIT;
    int numkeys = getKeysFromCommand(executing->cmd,executing->argv,executing->argc,&result);
    if (!numkeys) {
        getKeysFreeResult(&result);
        return;
    }

    keyReference *keys = result.keys;

    for(int j = 0; j < numkeys; j++) {
        int idx = keys[j].pos;
        sds sdskey = executing->argv[idx]->ptr;
        void *result;
        rax *ids;
        raxNodeLink link;
        if (!raxFindLink(TrackingTable,(unsigned char*)sdskey,sdslen(sdskey),&result,&link)) {
            ids = raxNew();
            int inserted = raxInsertAt(TrackingTable,(unsigned char*)sdskey,
                                       sdslen(sdskey),ids,NULL,&link);
            serverAssert(inserted == 1);
        } else {
            ids = result;
        }
        if (raxTryInsert(ids,(unsigned char*)&tracking->id,sizeof(tracking->id),NULL,NULL))
            TrackingTableTotalItems++;
    }
    getKeysFreeResult(&result);
}

/* Given a key name, this function sends an invalidation message in the
 * proper channel (depending on RESP version: PubSub or Push message) and
 * to the proper client (in case of redirection), in the context of the
 * client 'c' with tracking enabled.
 *
 * In case the 'proto' argument is non zero, the function will assume that
 * 'keyname' points to a buffer of 'keylen' bytes already expressed in the
 * form of Redis RESP protocol. This is used for:
 * - In BCAST mode, to send an array of invalidated keys to all
 *   applicable clients
 * - Following a flush command, to send a single RESP NULL to indicate
 *   that all keys are now invalid. */
void sendTrackingMessage(client *c, char *keyname, size_t keylen, int proto) {
    int paused = 0;
    uint64_t old_flags = c->flags;
    c->flags |= CLIENT_PUSHING;

    int using_redirection = 0;
    if (c->client_tracking_redirection) {
        client *redir = lookupClientByID(c->client_tracking_redirection);
        if (!redir) {
            c->flags |= CLIENT_TRACKING_BROKEN_REDIR;
            /* We need to signal to the original connection that we
             * are unable to send invalidation messages to the redirected
             * connection, because the client no longer exist. */
            if (c->resp > 2) {
                addReplyPushLen(c,2);
                addReplyBulkCBuffer(c,"tracking-redir-broken",21);
                addReplyLongLong(c,c->client_tracking_redirection);
            }
            if (!(old_flags & CLIENT_PUSHING)) c->flags &= ~CLIENT_PUSHING;
            return;
        }
        if (!(old_flags & CLIENT_PUSHING)) c->flags &= ~CLIENT_PUSHING;
        c = redir;
        using_redirection = 1;
        /* Start to touch another client data. */
        if (c->running_tid != IOTHREAD_MAIN_THREAD_ID) {
            pauseIOThread(c->running_tid);
            paused = 1;
        }
        old_flags = c->flags;
        c->flags |= CLIENT_PUSHING;
    }

    /* Only send such info for clients in RESP version 3 or more. However
     * if redirection is active, and the connection we redirect to is
     * in Pub/Sub mode, we can support the feature with RESP 2 as well,
     * by sending Pub/Sub messages in the __redis__:invalidate channel. */
    if (c->resp > 2) {
        addReplyPushLen(c,2);
        addReplyBulkCBuffer(c,"invalidate",10);
    } else if (using_redirection && c->flags & CLIENT_PUBSUB) {
        /* We use a static object to speedup things, however we assume
         * that addReplyPubsubMessage() will not take a reference. */
        addReplyPubsubMessage(c,TrackingChannelName,NULL,shared.messagebulk);
    } else {
        /* If are here, the client is not using RESP3, nor is
         * redirecting to another client. We can't send anything to
         * it since RESP2 does not support push messages in the same
         * connection. */
        if (!(old_flags & CLIENT_PUSHING)) c->flags &= ~CLIENT_PUSHING;
        goto done;
    }

    /* Send the "value" part, which is the array of keys. */
    if (proto) {
        addReplyProto(c,keyname,keylen);
    } else {
        addReplyArrayLen(c,1);
        addReplyBulkCBuffer(c,keyname,keylen);
    }
    updateClientMemUsageAndBucket(c);
    if (!(old_flags & CLIENT_PUSHING)) c->flags &= ~CLIENT_PUSHING;

done:
    if (paused) {
        if (clientHasPendingReplies(c)) {
            serverAssert(!(c->flags & CLIENT_PENDING_WRITE));
            /* Actually we install write handler of client which is in IO thread
             * event loop, it is safe since the io thread is paused */
            connSetWriteHandler(c->conn, sendReplyToClient);
        }
        resumeIOThread(c->running_tid);
    }
}

/* This function is called when a key is modified in Redis and in the case
 * we have at least one client with the BCAST mode enabled.
 * Its goal is to set the key in the right broadcast state if the key
 * matches one or more prefixes in the prefix table. Later when we
 * return to the event loop, we'll send invalidation messages to the
 * clients subscribed to each prefix. */
void trackingRememberKeyToBroadcast(client *c, char *keyname, size_t keylen) {
    raxIterator ri;
    raxStart(&ri,PrefixTable);
    raxSeek(&ri,"^",NULL,0);
    while(raxNext(&ri)) {
        if (ri.key_len > keylen) continue;
        if (ri.key_len != 0 && memcmp(ri.key,keyname,ri.key_len) != 0)
            continue;
        bcastState *bs = ri.data;
        /* We insert the client pointer as associated value in the radix
         * tree. This way we know who was the client that did the last
         * change to the key, and can avoid sending the notification in the
         * case the client is in NOLOOP mode. */
        raxInsert(bs->keys,(unsigned char*)keyname,keylen,c,NULL);
    }
    raxStop(&ri);
}

/* This function is called from keyModified() or other places in Redis
 * when a key changes value. In the context of keys tracking, our task here is
 * to send a notification to every client that may have keys about such caching
 * slot.
 *
 * Note that 'c' may be NULL in case the operation was performed outside the
 * context of a client modifying the database (for instance when we delete a
 * key because of expire).
 *
 * The last argument 'bcast' tells the function if it should also schedule
 * the key for broadcasting to clients in BCAST mode. This is the case when
 * the function is called from the Redis core once a key is modified, however
 * we also call the function in order to evict keys in the key table in case
 * of memory pressure: in that case the key didn't really change, so we want
 * just to notify the clients that are in the table for this key, that would
 * otherwise miss the fact we are no longer tracking the key for them. */
void trackingInvalidateKey(client *c, robj *keyobj, int bcast) {
    if (TrackingTable == NULL) return;

    unsigned char *key = (unsigned char*)keyobj->ptr;
    size_t keylen = sdslen(keyobj->ptr);

    if (bcast && raxSize(PrefixTable) > 0)
        trackingRememberKeyToBroadcast(c,(char *)key,keylen);

    void *result;
    if (!raxFind(TrackingTable,key,keylen,&result)) return;
    rax *ids = result;

    raxIterator ri;
    raxStart(&ri,ids);
    raxSeek(&ri,"^",NULL,0);
    while(raxNext(&ri)) {
        uint64_t id;
        memcpy(&id,ri.key,sizeof(id));
        client *target = lookupClientByID(id);
        /* Note that if the client is in BCAST mode, we don't want to
         * send invalidation messages that were pending in the case
         * previously the client was not in BCAST mode. This can happen if
         * TRACKING is enabled normally, and then the client switches to
         * BCAST mode. */
        if (target == NULL ||
            !(target->flags & CLIENT_TRACKING)||
            target->flags & CLIENT_TRACKING_BCAST)
        {
            continue;
        }

        /* If the client enabled the NOLOOP mode, don't send notifications
         * about keys changed by the client itself. */
        if (target->flags & CLIENT_TRACKING_NOLOOP &&
            target == server.current_client)
        {
            continue;
        }

        /* If target is current client and it's executing a command, we need schedule key invalidation.
         * As the invalidation messages may be interleaved with command
         * response and should after command response. */
        if (target == server.current_client && (server.current_client->flags & CLIENT_EXECUTING_COMMAND)) {
            incrRefCount(keyobj);
            listAddNodeTail(server.tracking_pending_keys, keyobj);
        } else {
            sendTrackingMessage(target,(char *)keyobj->ptr,sdslen(keyobj->ptr),0);
        }
    }
    raxStop(&ri);

    /* Free the tracking table: we'll create the radix tree and populate it
     * again if more keys will be modified in this caching slot. */
    TrackingTableTotalItems -= raxSize(ids);
    raxFree(ids);
    raxRemove(TrackingTable,(unsigned char*)key,keylen,NULL);
}

void trackingHandlePendingKeyInvalidations(void) {
    if (!listLength(server.tracking_pending_keys)) return;

    /* Flush pending invalidation messages only when we are not in nested call.
     * So the messages are not interleaved with transaction response. */
    if (server.execution_nesting) return;

    listNode *ln;
    listIter li;

    listRewind(server.tracking_pending_keys,&li);
    while ((ln = listNext(&li)) != NULL) {
        robj *key = listNodeValue(ln);
        /* current_client maybe freed, so we need to send invalidation
         * message only when current_client is still alive */
        if (server.current_client != NULL) {
            if (key != NULL) {
                sendTrackingMessage(server.current_client,(char *)key->ptr,sdslen(key->ptr),0);
            } else {
                sendTrackingMessage(server.current_client,shared.null[server.current_client->resp]->ptr,
                    sdslen(shared.null[server.current_client->resp]->ptr),1);
            }
        }
        if (key != NULL) decrRefCount(key);
    }
    listEmpty(server.tracking_pending_keys);
}

/* This function is called when one or all the Redis databases are
 * flushed. Caching keys are not specific for each DB but are global: 
 * currently what we do is send a special notification to clients with 
 * tracking enabled, sending a RESP NULL, which means, "all the keys", 
 * in order to avoid flooding clients with many invalidation messages 
 * for all the keys they may hold.
 */
void freeTrackingRadixTreeCallback(void *rt) {
    raxFree(rt);
}

void freeTrackingRadixTree(rax *rt) {
    raxFreeWithCallback(rt,freeTrackingRadixTreeCallback);
}

/* A RESP NULL is sent to indicate that all keys are invalid */
void trackingInvalidateKeysOnFlush(int async) {
    if (server.tracking_clients) {
        listNode *ln;
        listIter li;
        listRewind(server.clients,&li);
        while ((ln = listNext(&li)) != NULL) {
            client *c = listNodeValue(ln);
            if (c->flags & CLIENT_TRACKING) {
                if (c == server.current_client) {
                    /* We use a special NULL to indicate that we should send null */
                    listAddNodeTail(server.tracking_pending_keys,NULL);
                } else {
                    sendTrackingMessage(c,shared.null[c->resp]->ptr,sdslen(shared.null[c->resp]->ptr),1);
                }
            }
        }
    }

    /* In case of FLUSHALL, reclaim all the memory used by tracking. */
    if (TrackingTable) {
        if (async) {
            freeTrackingRadixTreeAsync(TrackingTable);
        } else {
            freeTrackingRadixTree(TrackingTable);
        }
        TrackingTable = raxNew();
        TrackingTableTotalItems = 0;
    }
}

/* Tracking forces Redis to remember information about which client may have
 * certain keys. In workloads where there are a lot of reads, but keys are
 * hardly modified, the amount of information we have to remember server side
 * could be a lot, with the number of keys being totally not bound.
 *
 * So Redis allows the user to configure a maximum number of keys for the
 * invalidation table. This function makes sure that we don't go over the
 * specified fill rate: if we are over, we can just evict information about
 * a random key, and send invalidation messages to clients like if the key was
 * modified. */
void trackingLimitUsedSlots(void) {
    static unsigned int timeout_counter = 0;
    if (TrackingTable == NULL) return;
    if (server.tracking_table_max_keys == 0) return; /* No limits set. */
    size_t max_keys = server.tracking_table_max_keys;
    if (raxSize(TrackingTable) <= max_keys) {
        timeout_counter = 0;
        return; /* Limit not reached. */
    }

    /* We have to invalidate a few keys to reach the limit again. The effort
     * we do here is proportional to the number of times we entered this
     * function and found that we are still over the limit. */
    int effort = 100 * (timeout_counter+1);

    /* We just remove one key after another by using a random walk. */
    raxIterator ri;
    raxStart(&ri,TrackingTable);
    while(effort > 0) {
        effort--;
        raxSeek(&ri,"^",NULL,0);
        raxRandomWalk(&ri,0);
        if (raxEOF(&ri)) break;
        robj *keyobj = createStringObject((char*)ri.key,ri.key_len);
        trackingInvalidateKey(NULL,keyobj,0);
        decrRefCount(keyobj);
        if (raxSize(TrackingTable) <= max_keys) {
            timeout_counter = 0;
            raxStop(&ri);
            return; /* Return ASAP: we are again under the limit. */
        }
    }

    /* If we reach this point, we were not able to go under the configured
     * limit using the maximum effort we had for this run. */
    raxStop(&ri);
    timeout_counter++;
}

/* Build the RESP array of invalidated key names in 'keys', filtered by:
 *   - ACL key permissions of user 'u' (NULL means all keys are permitted).
 *   - NOLOOP: if 'noloop_client' is non-NULL, keys last modified by
 *     that client are excluded.
 *
 * If the resulting array would be empty, NULL is returned instead. */
sds trackingBuildBroadcastReply(user *u, client *noloop_client, rax *keys) {
    raxIterator ri;
    uint64_t count = 0;

    /* Build the bulk strings for the (filtered) keys in a single pass,
     * counting them as we go. The RESP array header needs the count up
     * front, so we accumulate the bodies into a scratch buffer first and
     * prepend the header once at the end. This keeps the (potentially
     * expensive) ACL check to a single call per key.
     *
     * 'body' is grown on demand rather than reserved up front: the post-filter
     * key count is not known here, and reserving for raxSize(keys) would
     * over-allocate whenever the ACL/NOLOOP filter drops keys. */
    char buf[32];
    size_t len;
    sds body = sdsempty();

    /* If the user has unrestricted read access to the whole keyspace, every
     * key would pass ACLUserCheckKeyPerm() anyway, so hoist that determination
     * out of the loop and skip the per-key check entirely. */
    int check_acl = !ACLUserHasUnrestrictedKeyAccess(u, CMD_KEY_ACCESS);

    raxStart(&ri,keys);
    raxSeek(&ri,"^",NULL,0);
    while(raxNext(&ri)) {
        if (noloop_client && ri.data == noloop_client)
            continue;
        if (check_acl && ACLUserCheckKeyPerm(u, (char *)ri.key, ri.key_len, CMD_KEY_ACCESS) != ACL_OK)
            continue;
        len = ll2string(buf,sizeof(buf),ri.key_len);
        body = sdscatlen(body,"$",1);
        body = sdscatlen(body,buf,len);
        body = sdscatlen(body,"\r\n",2);
        body = sdscatlen(body,ri.key,ri.key_len);
        body = sdscatlen(body,"\r\n",2);
        count++;
    }
    raxStop(&ri);

    if (count == 0) {
        sdsfree(body);
        return NULL;
    }

    /* Prepend the array header and append the accumulated bodies, then send
     * the reply to the receiving client. */
    len = ll2string(buf,sizeof(buf),count);
    sds proto = sdsempty();
    proto = sdsMakeRoomFor(proto,1+len+2+sdslen(body));
    proto = sdscatlen(proto,"*",1);
    proto = sdscatlen(proto,buf,len);
    proto = sdscatlen(proto,"\r\n",2);
    proto = sdscatsds(proto,body);
    sdsfree(body);
    return proto;
}

/* Send the pending BCAST invalidation messages accumulated in a single
 * prefix's bcastState to every client subscribed to that prefix, then reset
 * bs->keys so only keys accumulated from now on are tracked.
 *
 * For non-NOLOOP clients the invalidation proto is cached per distinct
 * ACL user pointer so that ACLUserCheckKeyPerm is called O(U*K) times
 * instead of O(C*K) (U = distinct users, C = clients, K = keys). */
static void trackingBcastInvalidationsForPrefix(bcastState *bs) {
    if (raxSize(bs->keys) == 0) return;

    /* Per-user proto cache.  Key: user * pointer (identity),
     * value: sds proto (may be NULL for users whose keys are all
     * filtered out by ACL). The value destructor frees the cached protos
     * on dictRelease (dictSdsDestructor tolerates NULL values). */
    dictType dt = { .hashFunction = dictPtrHash, .valDestructor = dictSdsDestructor };
    dict *user_cache = dictCreate(&dt);

    /* Send this array of keys to every client in the list. */
    raxIterator ri;
    raxStart(&ri,bs->clients);
    raxSeek(&ri,"^",NULL,0);
    while(raxNext(&ri)) {
        client *c;
        memcpy(&c,ri.key,sizeof(c));

        if (c->flags & CLIENT_TRACKING_NOLOOP) {
            sds proto = trackingBuildBroadcastReply(c->user, c, bs->keys);
            if (proto) {
                sendTrackingMessage(c,proto,sdslen(proto),1);
                sdsfree(proto);
            }
        } else {
            dictEntry *existing;
            dictEntry *de = dictAddRaw(user_cache, c->user, &existing);
            if (de != NULL) {
                sds proto = trackingBuildBroadcastReply(c->user, NULL,
                                                        bs->keys);
                dictSetVal(user_cache, de, proto);
            } else {
                de = existing;
            }
            void *cached = dictGetVal(de);
            if (cached)
                sendTrackingMessage(c,(char*)cached,sdslen((sds)cached),1);
        }
    }
    raxStop(&ri);

    /* Frees the dict and all cached protos via the value destructor. */
    dictRelease(user_cache);

    /* Clean up: we can remove everything from this state, because we
     * want to only track the new keys that will be accumulated starting
     * from now. */
    raxFree(bs->keys);
    bs->keys = raxNew();
}

/* Return 1 if at least one client subscribed to 'bs' is authenticated as
 * user 'u', 0 otherwise. */
static int bcastStateHasUser(bcastState *bs, user *u) {
    raxIterator ri;
    raxStart(&ri,bs->clients);
    raxSeek(&ri,"^",NULL,0);
    while(raxNext(&ri)) {
        client *c;
        memcpy(&c,ri.key,sizeof(c));
        if (c->user == u) {
            raxStop(&ri);
            return 1;
        }
    }
    raxStop(&ri);
    return 0;
}

/* Flush the pending BCAST invalidation messages for every prefix that client
 * 'c' subscribes to, so the keys accumulated so far are delivered under c's
 * CURRENT ACL identity.
 *
 * This must be called BEFORE c->user is changed (e.g. on re-AUTH). Otherwise
 * beforeSleep would re-filter the already-accumulated keys by the new
 * (possibly stricter) permissions and drop invalidations for keys the client
 * could previously read. No-op if 'c' is not a BCAST tracking client. */
void trackingBroadcastFlushClientPrefixes(client *c) {
    if (!(c->flags & CLIENT_TRACKING_BCAST)) return;
    if (c->client_tracking_prefixes == NULL) return;
    if (TrackingTable == NULL || !server.tracking_clients) return;

    raxIterator ri;
    raxStart(&ri,c->client_tracking_prefixes);
    raxSeek(&ri,"^",NULL,0);
    while(raxNext(&ri)) {
        void *result;
        int found = raxFind(PrefixTable,ri.key,ri.key_len,&result);
        serverAssert(found);
        trackingBcastInvalidationsForPrefix(result);
    }
    raxStop(&ri);
}

/* This function will run the prefixes of clients in BCAST mode and
 * keys that were modified about each prefix, and will send the
 * notifications to each client in each prefix.
 *
 * If 'u' is non-NULL, only prefixes that have at least one client
 * authenticated as 'u' are flushed. This is used to deliver pending
 * invalidations under the old identity before an in-place ACL change to 'u'
 * would otherwise cause beforeSleep to re-filter them by the new permissions.
 * Passing NULL flushes every prefix. */
void trackingBroadcastInvalidationMessages(user *u) {
    raxIterator ri;

    /* Return ASAP if there is nothing to do here. */
    if (TrackingTable == NULL || !server.tracking_clients) return;

    raxStart(&ri,PrefixTable);
    raxSeek(&ri,"^",NULL,0);

    /* For each prefix... */
    while(raxNext(&ri)) {
        bcastState *bs = ri.data;
        if (u == NULL || bcastStateHasUser(bs, u))
            trackingBcastInvalidationsForPrefix(bs);
    }
    raxStop(&ri);
}

/* This is just used in order to access the amount of used slots in the
 * tracking table. */
uint64_t trackingGetTotalItems(void) {
    return TrackingTableTotalItems;
}

uint64_t trackingGetTotalKeys(void) {
    if (TrackingTable == NULL) return 0;
    return raxSize(TrackingTable);
}

uint64_t trackingGetTotalPrefixes(void) {
    if (PrefixTable == NULL) return 0;
    return raxSize(PrefixTable);
}
