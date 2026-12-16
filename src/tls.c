/*
 * Copyright (c) 2019-Present, Redis Ltd.
 * All rights reserved.
 *
 * Copyright (c) 2024-present, Valkey contributors.
 * All rights reserved.
 *
 * Licensed under your choice of (a) the Redis Source Available License 2.0
 * (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
 * GNU Affero General Public License v3 (AGPLv3).
 */

#define REDISMODULE_CORE_MODULE /* A module that's part of the redis core, uses server.h too. */

#include "server.h"
#include "connhelpers.h"
#include "adlist.h"

#if (USE_OPENSSL == 1 /* BUILD_YES */ ) || ((USE_OPENSSL == 2 /* BUILD_MODULE */) && (BUILD_TLS_MODULE == 2))

#include <openssl/conf.h>
#include <openssl/ssl.h>
#include <openssl/sha.h>
#include <openssl/x509.h>
#include <openssl/x509v3.h>
#include <openssl/err.h>
#include <openssl/rand.h>
#include <openssl/pem.h>
#if OPENSSL_VERSION_NUMBER >= 0x30000000L
#include <openssl/decoder.h>
#endif
#include <sys/uio.h>
#include <arpa/inet.h>

#define REDIS_TLS_PROTO_TLSv1       (1<<0)
#define REDIS_TLS_PROTO_TLSv1_1     (1<<1)
#define REDIS_TLS_PROTO_TLSv1_2     (1<<2)
#define REDIS_TLS_PROTO_TLSv1_3     (1<<3)

/* Use safe defaults */
#ifdef TLS1_3_VERSION
#define REDIS_TLS_PROTO_DEFAULT     (REDIS_TLS_PROTO_TLSv1_2|REDIS_TLS_PROTO_TLSv1_3)
#else
#define REDIS_TLS_PROTO_DEFAULT     (REDIS_TLS_PROTO_TLSv1_2)
#endif

/* CONN_TLS_SUPPORTS_VERIFY_NAME: whether peer certificate identity verification
 * (tls-expected-peer-name) is available in this build; see tlshelpers.h. When it
 * is compiled out and the option is set, each affected connection warns and
 * proceeds (CA validation still applies). */
#include "tlshelpers.h"

/* TLS groups rely on SSL_CTX_set1_groups_list(), or on the
 * older SSL_CTX_set1_curves_list() name. Build failure is intentional when the
 * OpenSSL headers expose neither API, so Redis does not silently ignore this
 * TLS policy option. Define TLS_NO_GROUPS to compile the feature out. */
#if defined(TLS_NO_GROUPS)
#define CONN_TLS_SUPPORTS_GROUPS 0
#elif defined(SSL_CTX_set1_groups_list)
#define CONN_TLS_SUPPORTS_GROUPS 1
#define redisTlsCtxSetGroupsList(ctx, list) SSL_CTX_set1_groups_list((ctx), (list))
#elif defined(SSL_CTX_set1_curves_list)
#define CONN_TLS_SUPPORTS_GROUPS 1
#define redisTlsCtxSetGroupsList(ctx, list) SSL_CTX_set1_curves_list((ctx), (list))
#else
#error "tls-groups requires OpenSSL with SSL_CTX_set1_groups_list or SSL_CTX_set1_curves_list. Define TLS_NO_GROUPS to build without TLS groups."
#endif

SSL_CTX *redis_tls_ctx = NULL;
SSL_CTX *redis_tls_client_ctx = NULL;
static SSL_CTX *redis_tls_cluster_ctx = NULL;

static int parseProtocolsConfig(const char *str) {
    int i, count = 0;
    int protocols = 0;

    if (!str) return REDIS_TLS_PROTO_DEFAULT;
    sds *tokens = sdssplitlen(str, strlen(str), " ", 1, &count);

    if (!tokens) { 
        serverLog(LL_WARNING, "Invalid tls-protocols configuration string");
        return -1;
    }
    for (i = 0; i < count; i++) {
        if (!strcasecmp(tokens[i], "tlsv1")) protocols |= REDIS_TLS_PROTO_TLSv1;
        else if (!strcasecmp(tokens[i], "tlsv1.1")) protocols |= REDIS_TLS_PROTO_TLSv1_1;
        else if (!strcasecmp(tokens[i], "tlsv1.2")) protocols |= REDIS_TLS_PROTO_TLSv1_2;
        else if (!strcasecmp(tokens[i], "tlsv1.3")) {
#ifdef TLS1_3_VERSION
            protocols |= REDIS_TLS_PROTO_TLSv1_3;
#else
            serverLog(LL_WARNING, "TLSv1.3 is specified in tls-protocols but not supported by OpenSSL.");
            protocols = -1;
            break;
#endif
        } else {
            serverLog(LL_WARNING, "Invalid tls-protocols specified. "
                    "Use a combination of 'TLSv1', 'TLSv1.1', 'TLSv1.2' and 'TLSv1.3'.");
            protocols = -1;
            break;
        }
    }
    sdsfreesplitres(tokens, count);

    return protocols;
}

/**
 * OpenSSL global initialization and locking handling callbacks.
 * Note that this is only required for OpenSSL < 1.1.0.
 */

#if OPENSSL_VERSION_NUMBER < 0x10100000L
#define USE_CRYPTO_LOCKS
#endif

#ifdef USE_CRYPTO_LOCKS

static pthread_mutex_t *openssl_locks;

static void sslLockingCallback(int mode, int lock_id, const char *f, int line) {
    pthread_mutex_t *mt = openssl_locks + lock_id;

    if (mode & CRYPTO_LOCK) {
        pthread_mutex_lock(mt);
    } else {
        pthread_mutex_unlock(mt);
    }

    (void)f;
    (void)line;
}

static void initCryptoLocks(void) {
    unsigned i, nlocks;
    if (CRYPTO_get_locking_callback() != NULL) {
        /* Someone already set the callback before us. Don't destroy it! */
        return;
    }
    nlocks = CRYPTO_num_locks();
    openssl_locks = zmalloc(sizeof(*openssl_locks) * nlocks);
    for (i = 0; i < nlocks; i++) {
        pthread_mutex_init(openssl_locks + i, NULL);
    }
    CRYPTO_set_locking_callback(sslLockingCallback);
}
#endif /* USE_CRYPTO_LOCKS */

static void tlsInit(void) {
    /* Enable configuring OpenSSL using the standard openssl.cnf
     * OPENSSL_config()/OPENSSL_init_crypto() should be the first 
     * call to the OpenSSL* library.
     *  - OPENSSL_config() should be used for OpenSSL versions < 1.1.0
     *  - OPENSSL_init_crypto() should be used for OpenSSL versions >= 1.1.0
     */
    #if OPENSSL_VERSION_NUMBER < 0x10100000L
    OPENSSL_config(NULL);
    SSL_load_error_strings();
    SSL_library_init();
    #elif OPENSSL_VERSION_NUMBER < 0x10101000L
    OPENSSL_init_crypto(OPENSSL_INIT_LOAD_CONFIG, NULL);
    #else
    OPENSSL_init_crypto(OPENSSL_INIT_LOAD_CONFIG|OPENSSL_INIT_ATFORK, NULL);
    #endif

#ifdef USE_CRYPTO_LOCKS
    initCryptoLocks();
#endif

    if (!RAND_poll()) {
        serverLog(LL_WARNING, "OpenSSL: Failed to seed random number generator.");
    }
}

static void tlsCleanup(void) {
    if (redis_tls_ctx) {
        SSL_CTX_free(redis_tls_ctx);
        redis_tls_ctx = NULL;
    }
    if (redis_tls_client_ctx) {
        SSL_CTX_free(redis_tls_client_ctx);
        redis_tls_client_ctx = NULL;
    }
    if (redis_tls_cluster_ctx) {
        SSL_CTX_free(redis_tls_cluster_ctx);
        redis_tls_cluster_ctx = NULL;
    }

    #if OPENSSL_VERSION_NUMBER >= 0x10100000L && !defined(LIBRESSL_VERSION_NUMBER)
    // unavailable on LibreSSL
    OPENSSL_cleanup();
    #endif
}

/* Callback for passing a keyfile password stored as an sds to OpenSSL */
static int tlsPasswordCallback(char *buf, int size, int rwflag, void *u) {
    UNUSED(rwflag);

    const char *pass = u;
    size_t pass_len;

    if (!pass) return -1;
    pass_len = strlen(pass);
    if (pass_len > (size_t) size) return -1;
    memcpy(buf, pass, pass_len);

    return (int) pass_len;
}

#if CONN_TLS_SUPPORTS_GROUPS
/* Walk the entries of a tls-groups list in OpenSSL's syntax. Entries are
 * separated by ':' (and '/' between group tuples). Each entry may carry the
 * prefixes '?' (optional: ignore it when the group is unknown), '*' (send a key
 * share) and '-' (remove the group). The callback gets the bare group name and
 * whether the entry was optional or a removal; a non-zero return stops the walk
 * and is returned. The list itself is never rewritten: this only reads it. */
typedef int (*tlsGroupEntryCb)(const char *name, int optional, int removal, void *privdata);

static int tlsForEachGroupEntry(const char *list, tlsGroupEntryCb cb, void *privdata) {
    int count, ret = 0;
    sds *entries = sdssplitlen(list, strlen(list), ":", 1, &count);
    for (int i = 0; i < count && ret == 0; i++) {
        int tcount;
        sds *tuple = sdssplitlen(entries[i], sdslen(entries[i]), "/", 1, &tcount);
        for (int j = 0; j < tcount && ret == 0; j++) {
            const char *name = tuple[j];
            int optional = 0, removal = 0;
            while (*name == '?' || *name == '*' || *name == '-') {
                if (*name == '?') optional = 1;
                if (*name == '-') removal = 1;
                name++;
            }
            if (*name) ret = cb(name, optional, removal, privdata);
        }
        sdsfreesplitres(tuple, tcount);
    }
    sdsfreesplitres(entries, count);
    return ret;
}

/* True if the linked OpenSSL accepts the name in a groups list. The DEFAULT
 * keyword is checked the same way: 3.5 accepts it, earlier versions do not. */
static int tlsGroupNameKnown(SSL_CTX *probe, const char *name) {
    int ok = redisTlsCtxSetGroupsList(probe, name);
    ERR_clear_error();
    return ok;
}

typedef struct tlsGroupsCheck {
    SSL_CTX *probe;
    sds *added;          /* Known groups the list adds, minus the ones it removes. */
    int nadded;
    const char *unknown; /* First unprefixed entry OpenSSL does not know. */
    char unknown_buf[128];
} tlsGroupsCheck;

static int tlsGroupEntryCheck(const char *name, int optional, int removal, void *privdata) {
    tlsGroupsCheck *chk = privdata;
    if (removal) {
        /* "-name" takes the group out again. Names are matched as written, so
         * removing an alias ("-P-256" after "prime256v1") is not seen; OpenSSL
         * still applies it, this check only errs on the side of accepting. */
        for (int i = 0; i < chk->nadded; i++) {
            if (!strcasecmp(chk->added[i], name)) {
                sdsfree(chk->added[i]);
                chk->added[i] = chk->added[--chk->nadded];
                break;
            }
        }
    } else if (tlsGroupNameKnown(chk->probe, name)) {
        int i;
        for (i = 0; i < chk->nadded; i++)
            if (!strcasecmp(chk->added[i], name)) break;
        if (i == chk->nadded) {
            chk->added = zrealloc(chk->added, sizeof(sds) * (chk->nadded + 1));
            chk->added[chk->nadded++] = sdsnew(name);
        }
    } else if (!optional && !chk->unknown) {
        snprintf(chk->unknown_buf, sizeof(chk->unknown_buf), "%s", name);
        chk->unknown = chk->unknown_buf;
    }
    return 0;
}

/* Inspect a tls-groups list, using a throwaway context so the real one is not
 * touched. On return, *unknown_name (if not NULL) holds the first group name
 * without the optional '?' prefix that the linked OpenSSL does not know, and
 * the return value is 1 if at least one group OpenSSL knows is left once the
 * '-' removals are applied. OpenSSL accepts a list that resolves to nothing,
 * such as "?bogus" (only optional unknown names, 3.5 and later) or
 * "X25519:-X25519" (every group added is removed again), and then no handshake
 * can succeed. The DEFAULT keyword counts as one added group: the groups it
 * stands for cannot all be removed by name in practice. */
static int tlsGroupsListUsable(const char *list, char *unknown_name, size_t unknown_len) {
    tlsGroupsCheck chk = {0};
    chk.probe = SSL_CTX_new(SSLv23_method());
    if (!chk.probe) return 0;
    tlsForEachGroupEntry(list, tlsGroupEntryCheck, &chk);
    SSL_CTX_free(chk.probe);
    if (unknown_name && unknown_len) {
        snprintf(unknown_name, unknown_len, "%s", chk.unknown ? chk.unknown : "");
    }
    int usable = chk.nadded > 0;
    for (int i = 0; i < chk.nadded; i++) sdsfree(chk.added[i]);
    zfree(chk.added);
    return usable;
}

/* The hybrid post-quantum groups strict mode accepts, by their OpenSSL names:
 * each combines a classical key exchange with ML-KEM. The pure MLKEM512,
 * MLKEM768 and MLKEM1024 groups have no classical part and are left out on
 * purpose. A hybrid group that a later OpenSSL ships is added here once it is
 * released, so that strict mode never accepts a name it was not reviewed for. */
static const char *tls_hybrid_groups[] = {
    "X25519MLKEM768",
    "SecP256r1MLKEM768",
    "SecP384r1MLKEM1024",
    NULL
};

static int tlsIsHybridGroupName(const char *name) {
    for (int i = 0; tls_hybrid_groups[i]; i++)
        if (!strcasecmp(name, tls_hybrid_groups[i])) return 1;
    return 0;
}

typedef struct tlsStrictCheck {
    SSL_CTX *probe;
    int entries;        /* Group names seen; a list of separators only has none. */
    const char *bad;    /* Points into bad_buf when a group was refused. */
    const char *why;
    char bad_buf[128];  /* The walker frees its copy of the list, so keep the name. */
} tlsStrictCheck;

static int tlsStrictEntryCheck(const char *name, int optional, int removal, void *privdata) {
    tlsStrictCheck *chk = privdata;
    (void)optional; (void)removal; /* Prefixes were already refused on the raw list. */
    chk->entries++;
    snprintf(chk->bad_buf, sizeof(chk->bad_buf), "%s", name);
    chk->bad = chk->bad_buf;
    if (!strcasecmp(name, "DEFAULT")) {
        chk->why = "DEFAULT is not allowed, list the hybrid groups explicitly";
    } else if (!tlsIsHybridGroupName(name)) {
        chk->why = "not a hybrid post-quantum group";
    } else if (!tlsGroupNameKnown(chk->probe, name)) {
        chk->why = "not supported by the linked OpenSSL";
    } else {
        chk->bad = NULL;
        return 0;
    }
    return 1;
}
#endif

/* Check the tls-groups settings without touching the live contexts. Only
 * strict mode has rules of its own: the list must be non-empty, made of plain
 * names (no '?', '*', '-', '/' or DEFAULT, so nothing can be silently dropped),
 * every name must be a hybrid post-quantum group the linked OpenSSL knows, and
 * TLS 1.3 must be available, since hybrid key exchange only exists there.
 * Permissive mode is checked when the contexts are built, exactly as before.
 * Logs the reason and returns C_ERR on failure. */
static int tlsValidateConfig(void *priv) {
    redisTLSContextConfig *ctx_config = priv;
    if (ctx_config->groups_mode != TLS_GROUPS_MODE_STRICT) return C_OK;

#if !defined(TLS1_3_VERSION)
    serverLog(LL_WARNING, "tls-groups-mode strict requires TLS 1.3, which this OpenSSL does not support");
    return C_ERR;
#elif !CONN_TLS_SUPPORTS_GROUPS
    serverLog(LL_WARNING, "tls-groups-mode strict requires TLS groups support, which this build lacks");
    return C_ERR;
#else
    if (!ctx_config->groups || !ctx_config->groups[0]) {
        serverLog(LL_WARNING, "tls-groups-mode strict requires tls-groups to list the allowed hybrid "
                  "post-quantum groups, for example X25519MLKEM768:SecP256r1MLKEM768");
        return C_ERR;
    }
    if (strpbrk(ctx_config->groups, "?*-/")) {
        serverLog(LL_WARNING, "tls-groups-mode strict accepts plain group names only: '%s' uses a "
                  "'?', '*', '-' or '/' modifier", ctx_config->groups);
        return C_ERR;
    }
    tlsStrictCheck chk = {0};
    chk.probe = SSL_CTX_new(SSLv23_method());
    if (!chk.probe) return C_ERR;
    tlsForEachGroupEntry(ctx_config->groups, tlsStrictEntryCheck, &chk);
    SSL_CTX_free(chk.probe);
    if (chk.bad) {
        serverLog(LL_WARNING, "tls-groups-mode strict refuses group '%s' in tls-groups '%s': %s",
                  chk.bad, ctx_config->groups, chk.why);
        return C_ERR;
    }
    if (!chk.entries) {
        /* Separators only, such as ":": nothing was checked, and OpenSSL
         * would be left with no group to negotiate. */
        serverLog(LL_WARNING, "tls-groups-mode strict requires tls-groups to name at least one "
                  "hybrid post-quantum group: '%s' names none", ctx_config->groups);
        return C_ERR;
    }
    return C_OK;
#endif
}

/* Create a *base* SSL_CTX using the SSL configuration provided. The base context
 * includes everything that's common for both client-side and server-side connections.
 */
static SSL_CTX *createSSLContext(redisTLSContextConfig *ctx_config, int protocols, int client) {
    const char *cert_file = client ? ctx_config->client_cert_file : ctx_config->cert_file;
    const char *key_file = client ? ctx_config->client_key_file : ctx_config->key_file;
    const char *key_file_pass = client ? ctx_config->client_key_file_pass : ctx_config->key_file_pass;
    char errbuf[256];
    SSL_CTX *ctx = NULL;

    ctx = SSL_CTX_new(SSLv23_method());
    if (!ctx) goto error;

    SSL_CTX_set_options(ctx, SSL_OP_NO_SSLv2|SSL_OP_NO_SSLv3);

#ifdef SSL_OP_DONT_INSERT_EMPTY_FRAGMENTS
    SSL_CTX_set_options(ctx, SSL_OP_DONT_INSERT_EMPTY_FRAGMENTS);
#endif

    if (!(protocols & REDIS_TLS_PROTO_TLSv1))
        SSL_CTX_set_options(ctx, SSL_OP_NO_TLSv1);
    if (!(protocols & REDIS_TLS_PROTO_TLSv1_1))
        SSL_CTX_set_options(ctx, SSL_OP_NO_TLSv1_1);
#ifdef SSL_OP_NO_TLSv1_2
    if (!(protocols & REDIS_TLS_PROTO_TLSv1_2))
        SSL_CTX_set_options(ctx, SSL_OP_NO_TLSv1_2);
#endif
#ifdef SSL_OP_NO_TLSv1_3
    if (!(protocols & REDIS_TLS_PROTO_TLSv1_3))
        SSL_CTX_set_options(ctx, SSL_OP_NO_TLSv1_3);
#endif

#ifdef SSL_OP_NO_COMPRESSION
    SSL_CTX_set_options(ctx, SSL_OP_NO_COMPRESSION);
#endif

    SSL_CTX_set_mode(ctx, SSL_MODE_ENABLE_PARTIAL_WRITE|SSL_MODE_ACCEPT_MOVING_WRITE_BUFFER);
    SSL_CTX_set_verify(ctx, SSL_VERIFY_PEER|SSL_VERIFY_FAIL_IF_NO_PEER_CERT, NULL);

    SSL_CTX_set_default_passwd_cb(ctx, tlsPasswordCallback);
    SSL_CTX_set_default_passwd_cb_userdata(ctx, (void *) key_file_pass);

    if (SSL_CTX_use_certificate_chain_file(ctx, cert_file) <= 0) {
        ERR_error_string_n(ERR_get_error(), errbuf, sizeof(errbuf));
        serverLog(LL_WARNING, "Failed to load certificate: %s: %s", cert_file, errbuf);
        goto error;
    }

    if (SSL_CTX_use_PrivateKey_file(ctx, key_file, SSL_FILETYPE_PEM) <= 0) {
        ERR_error_string_n(ERR_get_error(), errbuf, sizeof(errbuf));
        serverLog(LL_WARNING, "Failed to load private key: %s: %s", key_file, errbuf);
        goto error;
    }

    if ((ctx_config->ca_cert_file || ctx_config->ca_cert_dir) &&
        SSL_CTX_load_verify_locations(ctx, ctx_config->ca_cert_file, ctx_config->ca_cert_dir) <= 0) {
        ERR_error_string_n(ERR_get_error(), errbuf, sizeof(errbuf));
        serverLog(LL_WARNING, "Failed to configure CA certificate(s) file/directory: %s", errbuf);
        goto error;
    }

    if (ctx_config->ciphers && !SSL_CTX_set_cipher_list(ctx, ctx_config->ciphers)) {
        serverLog(LL_WARNING, "Failed to configure ciphers: %s", ctx_config->ciphers);
        goto error;
    }

#ifdef TLS1_3_VERSION
    if (ctx_config->ciphersuites && !SSL_CTX_set_ciphersuites(ctx, ctx_config->ciphersuites)) {
        serverLog(LL_WARNING, "Failed to configure ciphersuites: %s", ctx_config->ciphersuites);
        goto error;
    }
#endif

    if (ctx_config->groups) {
#if CONN_TLS_SUPPORTS_GROUPS
        char unknown[128];
        if (!redisTlsCtxSetGroupsList(ctx, ctx_config->groups)) {
            ERR_clear_error();
            int usable = tlsGroupsListUsable(ctx_config->groups, unknown, sizeof(unknown));
            if (unknown[0]) {
                serverLog(LL_WARNING, "Failed to configure TLS groups: %s: unknown group '%s'%s",
                          ctx_config->groups, unknown,
                          !strcasecmp(unknown, "DEFAULT") ? " (the DEFAULT keyword needs OpenSSL 3.5)" : "");
            } else if (!usable) {
                /* Some OpenSSL versions refuse a list that leaves no group
                 * (for example "?bogus" on 3.3 and 3.4) instead of accepting it. */
                serverLog(LL_WARNING, "Failed to configure TLS groups: %s: the list leaves no group to "
                          "negotiate, so no TLS handshake could succeed", ctx_config->groups);
            } else {
                /* Every name is known, so the list syntax itself was refused:
                 * '?' needs OpenSSL 3.3, '*' (key share), '-' (removal) and
                 * '/' (tuples) need 3.5. */
                serverLog(LL_WARNING, "Failed to configure TLS groups: %s: the list syntax is not "
                          "supported by the linked OpenSSL (the '?', '*', '-' and '/' modifiers need "
                          "a newer OpenSSL)", ctx_config->groups);
            }
            goto error;
        }
        /* OpenSSL accepts a list that resolves to no group at all, such as
         * "?bogus" (only optional unknown names) or "X25519:-X25519" (every
         * group added is removed again). No TLS handshake could succeed, so
         * refuse it rather than start a server nobody can connect to. */
        if (!tlsGroupsListUsable(ctx_config->groups, NULL, 0)) {
            serverLog(LL_WARNING, "Failed to configure TLS groups: %s: the list leaves no group to "
                      "negotiate, so no TLS handshake could succeed", ctx_config->groups);
            goto error;
        }
#else
        serverLog(LL_WARNING, "Failed to configure TLS groups: not supported by this build");
        goto error;
#endif
    }

    return ctx;

error:
    if (ctx) SSL_CTX_free(ctx);
    return NULL;
}

static int configureServerSSLContext(SSL_CTX *ctx,
                                     redisTLSContextConfig *ctx_config,
                                     const char *session_id_context,
                                     unsigned int session_id_context_len);

/* Attempt to configure/reconfigure TLS. This operation is atomic and will
 * leave the SSL_CTX unchanged if fails.
 * @priv: config of redisTLSContextConfig.
 * @reconfigure: if true, ignore the previous configure; if false, only
 *               configure from @ctx_config if redis_tls_ctx is NULL.
 */
static int tlsConfigure(void *priv, int reconfigure) {
    redisTLSContextConfig *ctx_config = (redisTLSContextConfig *)priv;
    SSL_CTX *ctx = NULL;
    SSL_CTX *client_ctx = NULL;
    SSL_CTX *cluster_ctx = NULL;

    if (!reconfigure && redis_tls_ctx) {
        return C_OK;
    }

    if (!ctx_config->cert_file) {
        serverLog(LL_WARNING, "No tls-cert-file configured!");
        goto error;
    }

    if (!ctx_config->key_file) {
        serverLog(LL_WARNING, "No tls-key-file configured!");
        goto error;
    }

    if (((server.tls_auth_clients != TLS_CLIENT_AUTH_NO) || server.tls_cluster || server.tls_replication) &&
            !ctx_config->ca_cert_file && !ctx_config->ca_cert_dir) {
        serverLog(LL_WARNING, "Either tls-ca-cert-file or tls-ca-cert-dir must be specified when tls-cluster, tls-replication or tls-auth-clients are enabled!");
        goto error;
    }

    if (tlsValidateConfig(ctx_config) == C_ERR) goto error;

    int protocols = parseProtocolsConfig(ctx_config->protocols);
    if (protocols == -1) goto error;

#ifdef TLS1_3_VERSION
    /* Hybrid key exchange exists only in TLS 1.3. A TLS 1.2 peer would
     * otherwise still connect, with a classical or even static-RSA key
     * exchange, which is exactly what strict mode promises cannot happen. */
    if (ctx_config->groups_mode == TLS_GROUPS_MODE_STRICT) {
        if (protocols != REDIS_TLS_PROTO_TLSv1_3)
            serverLog(LL_NOTICE, "tls-groups-mode strict: only TLSv1.3 is enabled; "
                      "tls-protocols is overridden");
        protocols = REDIS_TLS_PROTO_TLSv1_3;
    }
#endif

    /* Create server-side contexts with identical TLS settings but distinct
     * session namespaces. */
    ctx = createSSLContext(ctx_config, protocols, 0);
    if (!ctx) goto error;
    if (configureServerSSLContext(ctx, ctx_config, "redis",
                                  sizeof("redis") - 1) == C_ERR)
        goto error;

    /* Use an independent TLS session namespace for inbound cluster-bus
     * connections. The context is only needed when the cluster bus uses TLS. */
    if (server.tls_cluster) {
        cluster_ctx = createSSLContext(ctx_config, protocols, 0);
        if (!cluster_ctx) goto error;
        if (configureServerSSLContext(cluster_ctx, ctx_config, "redis-cluster",
                                      sizeof("redis-cluster") - 1) == C_ERR)
            goto error;
    }

    /* If a client-side certificate is configured, create an explicit client context */
    if (ctx_config->client_cert_file && ctx_config->client_key_file) {
        client_ctx = createSSLContext(ctx_config, protocols, 1);
        if (!client_ctx) goto error;
    }

    SSL_CTX_free(redis_tls_ctx);
    SSL_CTX_free(redis_tls_client_ctx);
    SSL_CTX_free(redis_tls_cluster_ctx);
    redis_tls_ctx = ctx;
    redis_tls_client_ctx = client_ctx;
    redis_tls_cluster_ctx = cluster_ctx;

    /* One line an operator can check: which OpenSSL the server actually
     * runs with (hybrid groups need 3.5+) and what it was told about groups. */
#if OPENSSL_VERSION_NUMBER >= 0x10100000L
    const char *openssl_version = OpenSSL_version(OPENSSL_VERSION);
#else
    const char *openssl_version = SSLeay_version(SSLEAY_VERSION);
#endif
    serverLog(LL_NOTICE, "TLS configured: %s; tls-groups: %s; tls-groups-mode: %s; tls-protocols: %s",
              openssl_version,
              ctx_config->groups ? ctx_config->groups : "(OpenSSL default)",
              ctx_config->groups_mode == TLS_GROUPS_MODE_STRICT ? "strict" : "permissive",
              ctx_config->protocols ? ctx_config->protocols : "(default)");

    return C_OK;

error:
    if (ctx) SSL_CTX_free(ctx);
    if (client_ctx) SSL_CTX_free(client_ctx);
    if (cluster_ctx) SSL_CTX_free(cluster_ctx);
    return C_ERR;
}

/* Configure the TLS options shared by server-side listeners. Each listener
 * receives a distinct session namespace, so TLS sessions cannot cross roles. */
static int configureServerSSLContext(SSL_CTX *ctx,
                                     redisTLSContextConfig *ctx_config,
                                     const char *session_id_context,
                                     unsigned int session_id_context_len) {
    char errbuf[256];

    if (ctx_config->session_caching) {
        SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_SERVER);
        SSL_CTX_sess_set_cache_size(ctx, ctx_config->session_cache_size);
        SSL_CTX_set_timeout(ctx, ctx_config->session_cache_timeout);
        if (!SSL_CTX_set_session_id_context(ctx,
                (const unsigned char *)session_id_context,
                session_id_context_len)) {
            ERR_error_string_n(ERR_get_error(), errbuf, sizeof(errbuf));
            serverLog(LL_WARNING, "Failed to set TLS session context: %s", errbuf);
            return C_ERR;
        }
    } else {
        SSL_CTX_set_session_cache_mode(ctx, SSL_SESS_CACHE_OFF);
    }

#ifdef SSL_OP_NO_CLIENT_RENEGOTIATION
    SSL_CTX_set_options(ctx, SSL_OP_NO_CLIENT_RENEGOTIATION);
#endif

    if (ctx_config->prefer_server_ciphers)
        SSL_CTX_set_options(ctx, SSL_OP_CIPHER_SERVER_PREFERENCE);

#if ((OPENSSL_VERSION_NUMBER < 0x30000000L) && defined(SSL_CTX_set_ecdh_auto))
    SSL_CTX_set_ecdh_auto(ctx, 1);
#endif
    SSL_CTX_set_options(ctx, SSL_OP_SINGLE_DH_USE);

    if (ctx_config->dh_params_file) {
        FILE *dhfile = fopen(ctx_config->dh_params_file, "r");
        if (!dhfile) {
            serverLog(LL_WARNING, "Failed to load %s: %s", ctx_config->dh_params_file, strerror(errno));
            return C_ERR;
        }

#if (OPENSSL_VERSION_NUMBER >= 0x30000000L)
        EVP_PKEY *pkey = NULL;
        OSSL_DECODER_CTX *dctx = OSSL_DECODER_CTX_new_for_pkey(
                &pkey, "PEM", NULL, "DH", OSSL_KEYMGMT_SELECT_DOMAIN_PARAMETERS, NULL, NULL);
        if (!dctx) {
            serverLog(LL_WARNING, "No decoder for DH params.");
            fclose(dhfile);
            return C_ERR;
        }
        if (!OSSL_DECODER_from_fp(dctx, dhfile)) {
            serverLog(LL_WARNING, "%s: failed to read DH params.", ctx_config->dh_params_file);
            OSSL_DECODER_CTX_free(dctx);
            fclose(dhfile);
            return C_ERR;
        }

        OSSL_DECODER_CTX_free(dctx);
        fclose(dhfile);

        if (SSL_CTX_set0_tmp_dh_pkey(ctx, pkey) <= 0) {
            ERR_error_string_n(ERR_get_error(), errbuf, sizeof(errbuf));
            serverLog(LL_WARNING, "Failed to load DH params file: %s: %s", ctx_config->dh_params_file, errbuf);
            EVP_PKEY_free(pkey);
            return C_ERR;
        }
        /* Not freeing pkey, it is owned by OpenSSL now */
#else
        DH *dh = PEM_read_DHparams(dhfile, NULL, NULL, NULL);
        fclose(dhfile);
        if (!dh) {
            serverLog(LL_WARNING, "%s: failed to read DH params.", ctx_config->dh_params_file);
            return C_ERR;
        }

        if (SSL_CTX_set_tmp_dh(ctx, dh) <= 0) {
            ERR_error_string_n(ERR_get_error(), errbuf, sizeof(errbuf));
            serverLog(LL_WARNING, "Failed to load DH params file: %s: %s", ctx_config->dh_params_file, errbuf);
            DH_free(dh);
            return C_ERR;
        }

        DH_free(dh);
#endif
    } else {
#if (OPENSSL_VERSION_NUMBER >= 0x30000000L)
        SSL_CTX_set_dh_auto(ctx, 1);
#endif
    }

    return C_OK;
}

#ifdef TLS_DEBUGGING
#define TLSCONN_DEBUG(fmt, ...) \
    serverLog(LL_DEBUG, "TLSCONN: " fmt, __VA_ARGS__)
#else
#define TLSCONN_DEBUG(fmt, ...)
#endif

static ConnectionType CT_TLS;

/* Normal socket connections have a simple events/handler correlation.
 *
 * With TLS connections we need to handle cases where during a logical read
 * or write operation, the SSL library asks to block for the opposite
 * socket operation.
 *
 * When this happens, we need to do two things:
 * 1. Make sure we register for the event.
 * 2. Make sure we know which handler needs to execute when the
 *    event fires.  That is, if we notify the caller of a write operation
 *    that it blocks, and SSL asks for a read, we need to trigger the
 *    write handler again on the next read event.
 *
 */

typedef enum {
    WANT_READ = 1,
    WANT_WRITE
} WantIOType;

#define TLS_CONN_FLAG_READ_WANT_WRITE   (1<<0)
#define TLS_CONN_FLAG_WRITE_WANT_READ   (1<<1)
#define TLS_CONN_FLAG_FD_SET            (1<<2)
#define TLS_CONN_FLAG_RESUMED           (1<<3)

typedef struct tls_connection {
    connection c;
    int flags;
    SSL *ssl;
    char *ssl_error;
    listNode *pending_list_node;
    /* Key exchange group of the handshake, set by tlsHandshakeCompleted and
     * formatted by connTLSGetKeyExchangeGroup. kx_group points at a string
     * owned by OpenSSL, valid as long as the SSL object, or at a literal; it
     * is NULL until the handshake completes, or when OpenSSL knows the group
     * by its TLS group id only, kept in kx_group_id. */
    const char *kx_group;
    int kx_group_id;
} tls_connection;

/* The key exchange group of a TLS connection, as shown in the tls-group field
 * of CLIENT LIST. This is how an operator checks that a connection really
 * used a hybrid post-quantum key exchange. Values:
 *
 *   <group>          the group OpenSSL reports for the handshake, in OpenSSL's
 *                    own spelling (x25519, secp256r1, X25519MLKEM768, ...)
 *   resumed:<group>  the same, for a resumed session
 *   none             the handshake had no key exchange group, as with a
 *                    TLSv1.2 static RSA cipher (or resumed:none)
 *   id:0x<hex>       a group OpenSSL knows by its TLS group id only
 *   unavailable      the linked OpenSSL predates the readout APIs (3.0)
 *   (empty)          the handshake has not completed yet
 *
 * The group is read from the SSL object once, by the thread that completed
 * the handshake, and kept in the connection: a client may later be served by
 * an IO thread while the main thread answers CLIENT LIST or INFO, and an SSL
 * object must not be touched by two threads at once. The fields are fixed
 * before the connection is handed over, so reading them needs no lock.
 *
 * SSL_get0_group_name needs OpenSSL 3.2; before it, SSL_get_negotiated_group
 * (3.0) gives a NID, which is mapped to its short name. */
static void tlsRecordKeyExchangeGroup(tls_connection *conn) {
    conn->kx_group = NULL;
    conn->kx_group_id = 0;
    conn->flags &= ~TLS_CONN_FLAG_RESUMED;
    if (!conn->ssl || !SSL_is_init_finished(conn->ssl)) return;
#if OPENSSL_VERSION_NUMBER >= 0x30000000L && !defined(LIBRESSL_VERSION_NUMBER)
    if (SSL_session_reused(conn->ssl)) conn->flags |= TLS_CONN_FLAG_RESUMED;
#if OPENSSL_VERSION_NUMBER >= 0x30200000L
    conn->kx_group = SSL_get0_group_name(conn->ssl);
#endif
    if (!conn->kx_group) {
        int nid = SSL_get_negotiated_group(conn->ssl);
        if (nid == NID_undef) {
            conn->kx_group = "none";
        } else if (nid & TLSEXT_nid_unknown) {
            /* Not an OpenSSL built-in group: the TLS group id is all we have. */
            conn->kx_group_id = nid & 0xffff;
        } else {
            conn->kx_group = OBJ_nid2sn(nid);
            if (!conn->kx_group) conn->kx_group_id = nid;
        }
    }
#else
    conn->kx_group = "unavailable";
#endif
}

/* The handshake is done: the connection is usable, and its key exchange group
 * is recorded now, while this thread still owns the SSL object. Every path
 * that completes a handshake ends here. */
static void tlsHandshakeCompleted(tls_connection *conn) {
    conn->c.state = CONN_STATE_CONNECTED;
    tlsRecordKeyExchangeGroup(conn);
}

static connection *createTLSConnection(struct aeEventLoop *el, int client_side, SSL_CTX *accept_ctx) {
    SSL_CTX *ctx = accept_ctx ? accept_ctx : redis_tls_ctx;
    if (!accept_ctx && client_side && redis_tls_client_ctx)
        ctx = redis_tls_client_ctx;
    tls_connection *conn = zcalloc(sizeof(tls_connection));
    conn->c.type = &CT_TLS;
    conn->c.fd = -1;
    conn->c.el = el;
    conn->c.iovcnt = IOV_MAX;
    conn->ssl = SSL_new(ctx);
    return (connection *) conn;
}

static connection *connCreateTLS(struct aeEventLoop *el) {
    return createTLSConnection(el, 1, NULL);
}

/* Fetch the latest OpenSSL error and store it in the connection */
static void updateTLSError(tls_connection *conn) {
    conn->c.last_errno = 0;
    if (conn->ssl_error) zfree(conn->ssl_error);
    conn->ssl_error = zmalloc(512);
    ERR_error_string_n(ERR_get_error(), conn->ssl_error, 512);
}

/* Bind an accepted connection's resumable sessions to the way it verifies.
 *
 * Certificate verification runs during a full handshake only: when a client
 * resumes a TLS session, OpenSSL restores the verification result stored with
 * that session and verifies nothing again. The cluster bus accepts with its
 * own server context, so a client-port session is unknown there: not in its
 * cache, and sealed with a ticket key it does not have. Within one context,
 * though, the checks differ per connection and over time: the client port
 * asks for a client certificate only as tls-auth-clients says, and the bus,
 * with tls-expected-peer-name, requires that it carry an expected identity.
 * Both settings change at runtime without a context rebuild. A session
 * established under weaker checks could therefore be resumed where stronger
 * ones apply and skip them: a certificate-less session issued while
 * tls-auth-clients was no would keep resuming after it is set to yes, and a
 * bus session would keep resuming after the expected names are narrowed.
 *
 * OpenSSL resumes a session only if its session-ID context matches the
 * connection's, so derive the context from the settings the connection
 * verifies with: the verify mode set by connCreateAcceptedTLS() and the
 * expected names bound by connTLSSetVerifyName(). Sessions then resume only
 * between connections that verify the same way; any other combination, which
 * includes a tls-auth-clients or tls-expected-peer-name change at runtime,
 * goes through a full, verified handshake. The context is a label, not a
 * secret: hashing only brings an unbounded names list down to the 32 bytes
 * SSL_MAX_SID_CTX_LENGTH allows, without the collisions truncation would
 * cause between policies sharing a prefix. */
static int tlsSetSessionIdContext(SSL *ssl, const char *names) {
    _Static_assert(SHA256_DIGEST_LENGTH <= SSL_MAX_SID_CTX_LENGTH,
                   "the session-ID context must fit SSL_MAX_SID_CTX_LENGTH");
    unsigned char sid_ctx[SHA256_DIGEST_LENGTH];
    sds tagged = sdscatprintf(sdsempty(), "redis:accept:%d:%s",
                              SSL_get_verify_mode(ssl), names ? names : "");
    /* SHA256() can fail from OpenSSL 3.0 on, when the digest comes from a
     * provider, and then sid_ctx is unset. Fail closed and log here: the
     * callers refuse the connection but log at verbose level only. */
    int ok = SHA256((const unsigned char *) tagged, sdslen(tagged), sid_ctx) != NULL &&
             SSL_set_session_id_context(ssl, sid_ctx, sizeof(sid_ctx)) == 1;
    sdsfree(tagged);
    if (!ok) {
        char errbuf[256];
        ERR_error_string_n(ERR_peek_last_error(), errbuf, sizeof(errbuf));
        serverLog(LL_WARNING, "Failed to set the TLS session ID context: %s", errbuf);
        return C_ERR;
    }
    return C_OK;
}

/* Create a new TLS connection that is already associated with
 * an accepted underlying file descriptor.
 *
 * The socket is not ready for I/O until connAccept() was called and
 * invoked the connection-level accept handler.
 *
 * Callers should use connGetState() and verify the created connection
 * is not in an error state.
 */
static connection *connCreateAcceptedTLS(struct aeEventLoop *el, int fd, void *priv) {
    TLSAcceptConfig *accept_config = priv;
    serverAssert(!accept_config->is_cluster_bus || redis_tls_cluster_ctx);
    SSL_CTX *ctx = accept_config->is_cluster_bus ? redis_tls_cluster_ctx : redis_tls_ctx;
    tls_connection *conn = (tls_connection *) createTLSConnection(el, 0, ctx);
    conn->c.fd = fd;
    conn->c.el = el;
    conn->c.state = CONN_STATE_ACCEPTING;

    if (!conn->ssl) {
        updateTLSError(conn);
        conn->c.state = CONN_STATE_ERROR;
        return (connection *) conn;
    }

    switch (accept_config->require_auth) {
        case TLS_CLIENT_AUTH_NO:
            SSL_set_verify(conn->ssl, SSL_VERIFY_NONE, NULL);
            break;
        case TLS_CLIENT_AUTH_OPTIONAL:
            SSL_set_verify(conn->ssl, SSL_VERIFY_PEER, NULL);
            break;
        default: /* TLS_CLIENT_AUTH_YES, also fall-secure */
            SSL_set_verify(conn->ssl, SSL_VERIFY_PEER|SSL_VERIFY_FAIL_IF_NO_PEER_CERT, NULL);
            break;
    }

    /* Resumable only by connections that verify the same way. */
    if (tlsSetSessionIdContext(conn->ssl, NULL) != C_OK) {
        updateTLSError(conn);
        conn->c.state = CONN_STATE_ERROR;
        return (connection *) conn;
    }

    SSL_set_fd(conn->ssl, conn->c.fd);
    SSL_set_accept_state(conn->ssl);

    return (connection *) conn;
}

static void tlsEventHandler(struct aeEventLoop *el, int fd, void *clientData, int mask);
static void updateSSLEvent(tls_connection *conn);

/* Process the return code received from OpenSSL>
 * Update the want parameter with expected I/O.
 * Update the connection's error state if a real error has occurred.
 * Returns an SSL error code, or 0 if no further handling is required.
 */
static int handleSSLReturnCode(tls_connection *conn, int ret_value, WantIOType *want) {
    if (ret_value <= 0) {
        int ssl_err = SSL_get_error(conn->ssl, ret_value);
        switch (ssl_err) {
            case SSL_ERROR_WANT_WRITE:
                *want = WANT_WRITE;
                return 0;
            case SSL_ERROR_WANT_READ:
                *want = WANT_READ;
                return 0;
            case SSL_ERROR_SYSCALL:
                conn->c.last_errno = errno;
                if (conn->ssl_error) zfree(conn->ssl_error);
                conn->ssl_error = errno ? zstrdup(strerror(errno)) : NULL;
                break;
            case SSL_ERROR_ZERO_RETURN:
                /* The peer sent a close_notify alert: a graceful TLS shutdown,
                 * the equivalent of a zero-length read on a plain socket. This
                 * is not an error and the OpenSSL error queue is empty here, so
                 * it must not be formatted (that yields the meaningless
                 * "error:00000000:lib(0)::reason(0)"). Leave ssl_error untouched
                 * and let the caller report a clean EOF. */
                conn->c.last_errno = 0;
                break;
            default:
                /* Error! */
                updateTLSError(conn);
                break;
        }

        return ssl_err;
    }

    return 0;
}

/* Handle OpenSSL return code following SSL_write() or SSL_read():
 *
 * - Updates conn state and last_errno.
 * - If update_event is nonzero, calls updateSSLEvent() when necessary.
 *
 * Returns ret_value, or -1 on error or dropped connection.
 */
static int updateStateAfterSSLIO(tls_connection *conn, int ret_value, int update_event) {
    /* If system call was interrupted, there's no need to go through the full
     * OpenSSL error handling and just report this for the caller to retry the
     * operation.
     */
    if (errno == EINTR) {
        conn->c.last_errno = EINTR;
        return -1;
    }

    if (ret_value <= 0) {
        WantIOType want = 0;
        int ssl_err;
        if (!(ssl_err = handleSSLReturnCode(conn, ret_value, &want))) {
            if (want == WANT_READ) conn->flags |= TLS_CONN_FLAG_WRITE_WANT_READ;
            if (want == WANT_WRITE) conn->flags |= TLS_CONN_FLAG_READ_WANT_WRITE;
            if (update_event) updateSSLEvent(conn);
            errno = EAGAIN;
            return -1;
        } else {
            if (ssl_err == SSL_ERROR_ZERO_RETURN ||
                ((ssl_err == SSL_ERROR_SYSCALL && !errno))) {
                conn->c.state = CONN_STATE_CLOSED;
                return -1;
            } else {
                conn->c.state = CONN_STATE_ERROR;
                return -1;
            }
        }
    }

    return ret_value;
}

static void registerSSLEvent(tls_connection *conn, WantIOType want) {
    int mask = aeGetFileEvents(conn->c.el, conn->c.fd);

    switch (want) {
        case WANT_READ:
            if (mask & AE_WRITABLE) aeDeleteFileEvent(conn->c.el, conn->c.fd, AE_WRITABLE);
            if (!(mask & AE_READABLE)) aeCreateFileEvent(conn->c.el, conn->c.fd, AE_READABLE,
                        tlsEventHandler, conn);
            break;
        case WANT_WRITE:
            if (mask & AE_READABLE) aeDeleteFileEvent(conn->c.el, conn->c.fd, AE_READABLE);
            if (!(mask & AE_WRITABLE)) aeCreateFileEvent(conn->c.el, conn->c.fd, AE_WRITABLE,
                        tlsEventHandler, conn);
            break;
        default:
            serverAssert(0);
            break;
    }
}

static void updateSSLEvent(tls_connection *conn) {
    serverAssert(conn->c.el);
    int mask = aeGetFileEvents(conn->c.el, conn->c.fd);
    int need_read = conn->c.read_handler || (conn->flags & TLS_CONN_FLAG_WRITE_WANT_READ);
    int need_write = conn->c.write_handler || (conn->flags & TLS_CONN_FLAG_READ_WANT_WRITE);

    if (need_read && !(mask & AE_READABLE))
        aeCreateFileEvent(conn->c.el, conn->c.fd, AE_READABLE, tlsEventHandler, conn);
    if (!need_read && (mask & AE_READABLE))
        aeDeleteFileEvent(conn->c.el, conn->c.fd, AE_READABLE);

    if (need_write && !(mask & AE_WRITABLE))
        aeCreateFileEvent(conn->c.el, conn->c.fd, AE_WRITABLE, tlsEventHandler, conn);
    if (!need_write && (mask & AE_WRITABLE))
        aeDeleteFileEvent(conn->c.el, conn->c.fd, AE_WRITABLE);
}

/* Add a connection to the list of connections with pending data that has
 * already been read from the socket but has not yet been served to the reader. */
static void tlsPendingAdd(tls_connection *conn) {
    if (!conn->c.el->privdata[1])
        conn->c.el->privdata[1] = listCreate();

    list *pending_list = conn->c.el->privdata[1];
    if (!conn->pending_list_node) {
        listAddNodeTail(pending_list, conn);
        conn->pending_list_node = listLast(pending_list);
    }
}

/* Removes a connection from the list of connections with pending data. */
static void tlsPendingRemove(tls_connection *conn) {
    if (conn->pending_list_node) {
        list *pending_list = conn->c.el->privdata[1];
        listDelNode(pending_list, conn->pending_list_node);
        conn->pending_list_node = NULL;
    }
}

/* Returns the requested certificate subject field as a newly allocated,
 * binary-safe sds, or NULL on failure. */
static sds getCertFieldByName(X509 *cert, const char *field) {
    if (!cert || !field) return NULL;

    int nid = -1;

    if (!strcasecmp(field, "CN"))
        nid = NID_commonName;
    else if (!strcasecmp(field, "O"))
        nid = NID_organizationName;
    /* Add more mappings here as needed */

    if (nid == -1) return NULL;

    /* The subject (e.g. "CN=alice, O=redis"), its entries and their values
     * are all owned by the cert, don't free them. They are deliberately not
     * held in typed locals: the const-ness of these accessors differs between
     * OpenSSL 1.0.2, 3.x and 4.0, and chaining the calls keeps every version
     * warning-free. */
    if (!X509_get_subject_name(cert)) return NULL;

    /* Find the first entry of type nid (e.g. CN), searching from the start
     * (-1). Returns its index, or -1 if not found. */
    int index = X509_NAME_get_index_by_NID(X509_get_subject_name(cert), nid, -1);
    if (index < 0) return NULL;

    /* Decode the entry's ASN.1 string (UTF8String, BMPString, ...) into UTF-8.
     * The name may contain embedded NULs, so use the returned length, not
     * strlen, to build the proper binary-safe string. */
    unsigned char *utf8 = NULL;
    int len = ASN1_STRING_to_UTF8(&utf8,
        X509_NAME_ENTRY_get_data(X509_NAME_get_entry(X509_get_subject_name(cert), index)));
    if (len <= 0) {
        OPENSSL_free(utf8);
        return NULL;
    }

    sds result = sdstrynewlen(utf8, len);
    OPENSSL_free(utf8);
    return result;
}

sds tlsGetPeerUsername(connection *conn_) {
    tls_connection *conn = (tls_connection *)conn_;
    if (!conn || !SSL_is_init_finished(conn->ssl)) return NULL;

    /* Find the corresponding field name from the enum mapping */
    const char *field = NULL;
    switch (server.tls_ctx_config.client_auth_user) {
    case TLS_CLIENT_FIELD_CN:
        field = "CN";
        break;
    default:
        return NULL;
    }

    if (!field) return NULL;

    X509 *cert = SSL_get_peer_certificate(conn->ssl);
    if (!cert) return NULL;

    sds result = getCertFieldByName(cert, field);
    if (!result)
        serverLog(LL_NOTICE, "TLS: Failed to extract field '%s' from certificate", field);

    X509_free(cert);
    return result;
}

static void tlsHandleEvent(tls_connection *conn, int mask) {
    int ret, conn_error;

    TLSCONN_DEBUG("tlsEventHandler(): fd=%d, state=%d, mask=%d, r=%d, w=%d, flags=%d",
            conn->c.fd, conn->c.state, mask, conn->c.read_handler != NULL, conn->c.write_handler != NULL,
            conn->flags);

    switch (conn->c.state) {
        case CONN_STATE_CONNECTING:
            ERR_clear_error();
            conn_error = anetGetError(conn->c.fd);
            if (conn_error) {
                conn->c.last_errno = conn_error;
                conn->c.state = CONN_STATE_ERROR;
            } else {
                if (!(conn->flags & TLS_CONN_FLAG_FD_SET)) {
                    SSL_set_fd(conn->ssl, conn->c.fd);
                    conn->flags |= TLS_CONN_FLAG_FD_SET;
                }
                ret = SSL_connect(conn->ssl);
                if (ret <= 0) {
                    WantIOType want = 0;
                    if (!handleSSLReturnCode(conn, ret, &want)) {
                        registerSSLEvent(conn, want);

                        /* Avoid hitting UpdateSSLEvent, which knows nothing
                         * of what SSL_connect() wants and instead looks at our
                         * R/W handlers.
                         */
                        return;
                    }

                    /* If not handled, it's an error */
                    conn->c.state = CONN_STATE_ERROR;
                } else {
                    tlsHandshakeCompleted(conn);
                }
            }

            if (!callHandler((connection *) conn, conn->c.conn_handler)) return;
            conn->c.conn_handler = NULL;
            break;
        case CONN_STATE_ACCEPTING:
            ERR_clear_error();
            ret = SSL_accept(conn->ssl);
            if (ret <= 0) {
                WantIOType want = 0;
                if (!handleSSLReturnCode(conn, ret, &want)) {
                    /* Avoid hitting UpdateSSLEvent, which knows nothing
                     * of what SSL_connect() wants and instead looks at our
                     * R/W handlers.
                     */
                    registerSSLEvent(conn, want);
                    return;
                }

                /* If not handled, it's an error */
                conn->c.state = CONN_STATE_ERROR;
            } else {
                tlsHandshakeCompleted(conn);
            }

            if (!callHandler((connection *) conn, conn->c.conn_handler)) return;
            conn->c.conn_handler = NULL;
            break;
        case CONN_STATE_CONNECTED:
        {
            int call_read = ((mask & AE_READABLE) && conn->c.read_handler) ||
                ((mask & AE_WRITABLE) && (conn->flags & TLS_CONN_FLAG_READ_WANT_WRITE));
            int call_write = ((mask & AE_WRITABLE) && conn->c.write_handler) ||
                ((mask & AE_READABLE) && (conn->flags & TLS_CONN_FLAG_WRITE_WANT_READ));

            /* Normally we execute the readable event first, and the writable
             * event laster. This is useful as sometimes we may be able
             * to serve the reply of a query immediately after processing the
             * query.
             *
             * However if WRITE_BARRIER is set in the mask, our application is
             * asking us to do the reverse: never fire the writable event
             * after the readable. In such a case, we invert the calls.
             * This is useful when, for instance, we want to do things
             * in the beforeSleep() hook, like fsynching a file to disk,
             * before replying to a client. */
            int invert = conn->c.flags & CONN_FLAG_WRITE_BARRIER;

            if (!invert && call_read) {
                conn->flags &= ~TLS_CONN_FLAG_READ_WANT_WRITE;
                if (!callHandler((connection *) conn, conn->c.read_handler)) return;
            }

            /* Fire the writable event. */
            if (call_write) {
                conn->flags &= ~TLS_CONN_FLAG_WRITE_WANT_READ;
                if (!callHandler((connection *) conn, conn->c.write_handler)) return;
            }

            /* If we have to invert the call, fire the readable event now
             * after the writable one. */
            if (invert && call_read) {
                conn->flags &= ~TLS_CONN_FLAG_READ_WANT_WRITE;
                if (!callHandler((connection *) conn, conn->c.read_handler)) return;
            }

            /* If SSL has pending that, already read from the socket, we're at
             * risk of not calling the read handler again, make sure to add it
             * to a list of pending connection that should be handled anyway. */
            if ((mask & AE_READABLE)) {
                if (SSL_pending(conn->ssl) > 0) {
                    tlsPendingAdd(conn);
                } else if (conn->pending_list_node) {
                    tlsPendingRemove(conn);
                }
            }

            break;
        }
        default:
            break;
    }

    /* The event loop may have been unbound during the event processing above. */
    if (conn->c.el) updateSSLEvent(conn);
}

static void tlsEventHandler(struct aeEventLoop *el, int fd, void *clientData, int mask) {
    UNUSED(el);
    UNUSED(fd);
    tls_connection *conn = clientData;
    tlsHandleEvent(conn, mask);
}

static void tlsAcceptHandler(aeEventLoop *el, int fd, void *privdata, int mask) {
    int cport, cfd;
    int max = server.max_new_tls_conns_per_cycle;
    char cip[NET_IP_STR_LEN];
    UNUSED(mask);
    UNUSED(privdata);

    TLSAcceptConfig accept_config = {
        .require_auth = server.tls_auth_clients,
        .is_cluster_bus = 0
    };

    while(max--) {
        cfd = anetTcpAccept(server.neterr, fd, cip, sizeof(cip), &cport);
        if (cfd == ANET_ERR) {
            if (anetAcceptFailureNeedsRetry(errno))
                continue;
            if (errno != EWOULDBLOCK)
                serverLog(LL_WARNING,
                    "Accepting client connection: %s", server.neterr);
            return;
        }
        serverLog(LL_VERBOSE,"Accepted %s:%d", cip, cport);
        acceptCommonHandler(connCreateAcceptedTLS(el, cfd, &accept_config), 0, cip);
    }
}

static int connTLSAddr(connection *conn, char *ip, size_t ip_len, int *port, int remote) {
    return anetFdToString(conn->fd, ip, ip_len, port, remote);
}

static int connTLSIsLocal(connection *conn) {
    return connectionTypeTcp()->is_local(conn);
}

static int connTLSListen(connListener *listener) {
    return listenToPort(listener);
}

static void connTLSShutdown(connection *conn_) {
    tls_connection *conn = (tls_connection *) conn_;

    if (conn->ssl) {
        if (conn->c.state == CONN_STATE_CONNECTED)
            SSL_shutdown(conn->ssl);
        SSL_free(conn->ssl);
        conn->ssl = NULL;
    }

    connectionTypeTcp()->shutdown(conn_);
}

static void connTLSClose(connection *conn_) {
    tls_connection *conn = (tls_connection *) conn_;

    if (conn->ssl) {
        if (conn->c.state == CONN_STATE_CONNECTED)
            SSL_shutdown(conn->ssl);
        SSL_free(conn->ssl);
        conn->ssl = NULL;
    }

    if (conn->ssl_error) {
        zfree(conn->ssl_error);
        conn->ssl_error = NULL;
    }

    if (conn->pending_list_node) {
        list *pending_list = conn->c.el->privdata[1];
        listDelNode(pending_list, conn->pending_list_node);
        conn->pending_list_node = NULL;
    }

    connectionTypeTcp()->close(conn_);
}

static int connTLSAccept(connection *_conn, ConnectionCallbackFunc accept_handler) {
    tls_connection *conn = (tls_connection *) _conn;
    int ret;

    if (conn->c.state != CONN_STATE_ACCEPTING) return C_ERR;
    ERR_clear_error();

    /* Try to accept */
    conn->c.conn_handler = accept_handler;
    ret = SSL_accept(conn->ssl);

    if (ret <= 0) {
        WantIOType want = 0;
        if (!handleSSLReturnCode(conn, ret, &want)) {
            registerSSLEvent(conn, want);   /* We'll fire back */
            return C_OK;
        } else {
            conn->c.state = CONN_STATE_ERROR;
            return C_ERR;
        }
    }

    tlsHandshakeCompleted(conn);
    if (!callHandler((connection *) conn, conn->c.conn_handler)) return C_OK;
    conn->c.conn_handler = NULL;

    return C_OK;
}

/* Configure the SSL object to verify the peer certificate's SAN/CN against the
 * given space-separated list of expected name(s), in addition to CA chain
 * validation. Used to bind server-to-server connections to a specific identity
 * (tls-expected-peer-name) rather than trusting any CA-signed certificate. The
 * name(s) come from local configuration, never from the wire. A subsequent
 * handshake fails with X509_V_ERR_HOSTNAME_MISMATCH if no listed name matches.
 * Returns C_OK on success, C_ERR if a name could not be applied or the value
 * contained no usable name. On a TLS_NO_PEER_NAME_VERIFICATION build (OpenSSL
 * < 1.0.2) it cannot enforce the name; it logs a warning and returns C_OK so the
 * connection still proceeds (CA validation still applies).
 *
 * Not static: Sentinel applies tls-expected-peer-name to its hiredis-based
 * links through it. Sentinel's TLS code is compiled only for linked-in TLS
 * builds (USE_OPENSSL == 1), where this file is part of the server binary, so a
 * module build leaves no undefined reference. */
int tlsSetVerifyName(SSL *ssl, const char *names) {
#if CONN_TLS_SUPPORTS_VERIFY_NAME
    X509_VERIFY_PARAM *param = SSL_get0_param(ssl);

    int count = 0;
    sds *tokens = sdssplitlen(names, strlen(names), " ", 1, &count);
    if (!tokens) return C_ERR;

    /* The first name replaces the expected host list, each subsequent one is
     * appended, so a match against any listed name succeeds. The config
     * validator admits DNS names only, so the shared helper's IP branch is never
     * taken here. */
    int first = 1, ok = 1;
    for (int i = 0; i < count; i++) {
        if (sdslen(tokens[i]) == 0) continue; /* skip empty tokens from runs of spaces */
        int r = tlsVerifyParamAddIdentity(param, tokens[i], sdslen(tokens[i]), first);
        first = 0;
        if (r != 1) { ok = 0; break; }
    }
    sdsfreesplitres(tokens, count);

    /* !ok: a name failed to apply. first still set: the value had no usable
     * token (e.g. all whitespace). Either way, fail closed. */
    return (ok && !first) ? C_OK : C_ERR;
#else
    /* This build was compiled with TLS_NO_PEER_NAME_VERIFICATION (either to opt
     * out, or because it targets OpenSSL < 1.0.2, which lacks the X509_VERIFY_PARAM
     * host API), so we cannot honor tls-expected-peer-name. Warn and let the
     * connection proceed (CA chain validation still applies) rather than refusing it. */
    UNUSED(ssl);
    UNUSED(names);
    serverLog(LL_WARNING,
        "tls-expected-peer-name is set but peer certificate name verification is "
        "disabled in this build (TLS_NO_PEER_NAME_VERIFICATION); the name is not "
        "enforced on this connection.");
    return C_OK;
#endif
}

/* Bind the SSL object to a single expected peer identity, the way a TLS client
 * verifies the host it dials: an IP address literal is matched against the
 * certificate's IP SAN entries (no fallback), anything else against its DNS SAN
 * entries (with the CN as a fallback per OpenSSL rules). Used by Sentinel for
 * the address of each instance it connects to. Returns C_OK on success, C_ERR
 * if the name is empty or could not be applied. On a
 * TLS_NO_PEER_NAME_VERIFICATION build it cannot enforce the identity; it logs a
 * warning and returns C_OK so the connection proceeds with CA validation only,
 * matching tlsSetVerifyName(). Not static, for the same reason as that one. */
int tlsSetVerifyIdentity(SSL *ssl, const char *name) {
    if (!name || !name[0]) return C_ERR;
#if CONN_TLS_SUPPORTS_VERIFY_NAME
    X509_VERIFY_PARAM *param = SSL_get0_param(ssl);
    return tlsVerifyParamAddIdentity(param, name, strlen(name), 1) == 1 ? C_OK : C_ERR;
#else
    UNUSED(ssl);
    serverLog(LL_WARNING,
        "Peer certificate identity verification is disabled in this build "
        "(TLS_NO_PEER_NAME_VERIFICATION); the identity of %s is not verified.", name);
    return C_OK;
#endif
}

/* Set the expected peer name(s) to verify on an already-created SSL connection.
 * Used on the accepting side (e.g. the cluster bus) to verify the connecting
 * peer's client certificate. No-op when name is empty.
 *
 * The names become part of the way this connection verifies, so its
 * session-ID context is derived again to include them: a session established
 * without this policy, or under a previous one, cannot be resumed here and
 * must go through a full handshake that verifies the names (see
 * tlsSetSessionIdContext()). */
static int connTLSSetVerifyName(connection *conn_, const char *name) {
    tls_connection *conn = (tls_connection *) conn_;
    if (!conn->ssl || !name || !name[0]) return C_OK;
    if (tlsSetVerifyName(conn->ssl, name) != C_OK) {
        serverLog(LL_WARNING, "Failed to set expected TLS peer name on accepted connection");
        return C_ERR;
    }
    if (tlsSetSessionIdContext(conn->ssl, name) != C_OK) return C_ERR;
    return C_OK;
}

/* Apply the configured tls-expected-peer-name (if any) to an outbound connection's
 * SSL object before the handshake. Shared by the non-blocking (connTLSConnect) and
 * blocking (connTLSBlockingConnect) connect paths so that every outbound
 * server-to-server connection -- replication, cluster bus and MIGRATE -- is
 * verified against the configured identity. Returns C_OK on success or when no
 * name is configured; on failure sets the connection error state and returns
 * C_ERR. */
static int tlsApplyExpectedPeerName(tls_connection *conn, const char *addr) {
    const char *name = server.tls_ctx_config.expected_peer_name;
    if (!name || !name[0]) return C_OK;
    if (tlsSetVerifyName(conn->ssl, name) != C_OK) {
        serverLog(LL_WARNING, "Failed to set expected TLS peer name for outbound connection to %s", addr);
        conn->c.state = CONN_STATE_ERROR;
        return C_ERR;
    }
    return C_OK;
}

static int connTLSConnect(connection *conn_, const char *addr, int port, const char *src_addr, ConnectionCallbackFunc connect_handler) {
    tls_connection *conn = (tls_connection *) conn_;
    unsigned char addr_buf[sizeof(struct in6_addr)];

    if (conn->c.state != CONN_STATE_NONE) return C_ERR;
    ERR_clear_error();

    /* Check whether addr is an IP address, if not, use the value for Server Name Indication */
    if (inet_pton(AF_INET, addr, addr_buf) != 1 && inet_pton(AF_INET6, addr, addr_buf) != 1) {
        SSL_set_tlsext_host_name(conn->ssl, addr);
    }

    /* When tls-expected-peer-name is configured, verify the peer (server)
     * certificate against the configured name(s) on this outbound connection. */
    if (tlsApplyExpectedPeerName(conn, addr) != C_OK) return C_ERR;

    /* Initiate Socket connection first */
    if (connectionTypeTcp()->connect(conn_, addr, port, src_addr, connect_handler) == C_ERR) return C_ERR;

    /* Return now, once the socket is connected we'll initiate
     * TLS connection from the event handler.
     */
    return C_OK;
}

static void connTLSUnbindEventLoop(connection *conn_) {
    tls_connection *conn = (tls_connection *) conn_;

    /* We need to remove all events from the old event loop. The subsequent
     * updateSSLEvent() will add the appropriate events to the new event loop. */
    if (conn->c.el) {
        int mask = aeGetFileEvents(conn->c.el, conn->c.fd);
        if (mask & AE_READABLE) aeDeleteFileEvent(conn->c.el, conn->c.fd, AE_READABLE);
        if (mask & AE_WRITABLE) aeDeleteFileEvent(conn->c.el, conn->c.fd, AE_WRITABLE);

        /* Check if there are pending events and handle accordingly. */
        int has_pending = conn->pending_list_node != NULL;
        if (has_pending) tlsPendingRemove(conn);
    }
}

static int connTLSRebindEventLoop(connection *conn_, aeEventLoop *el) {
    tls_connection *conn = (tls_connection *) conn_;
    serverAssert(!conn->c.el && !conn->c.read_handler &&
                 !conn->c.write_handler && !conn->pending_list_node);
    conn->c.el = el;
    if (el && SSL_pending(conn->ssl)) tlsPendingAdd(conn);
    /* Add the appropriate events to the new event loop. */
    updateSSLEvent((tls_connection *) conn);
    return C_OK;
}

static int connTLSWrite(connection *conn_, const void *data, size_t data_len) {
    tls_connection *conn = (tls_connection *) conn_;
    int ret;

    if (conn->c.state != CONN_STATE_CONNECTED) return -1;
    ERR_clear_error();
    ret = SSL_write(conn->ssl, data, data_len);
    return updateStateAfterSSLIO(conn, ret, 1);
}

static int connTLSWritev(connection *conn_, const struct iovec *iov, int iovcnt) {
    if (iovcnt == 1) return connTLSWrite(conn_, iov[0].iov_base, iov[0].iov_len);

    /* Accumulate the amount of bytes of each buffer and check if it exceeds NET_MAX_WRITES_PER_EVENT. */
    size_t iov_bytes_len = 0;
    for (int i = 0; i < iovcnt; i++) {
        iov_bytes_len += iov[i].iov_len;
        if (iov_bytes_len > NET_MAX_WRITES_PER_EVENT) break;
    }

    /* The amount of all buffers is greater than NET_MAX_WRITES_PER_EVENT, 
     * which is not worth doing so much memory copying to reduce system calls,
     * therefore, invoke connTLSWrite() multiple times to avoid memory copies. */
    if (iov_bytes_len > NET_MAX_WRITES_PER_EVENT) {
        ssize_t tot_sent = 0;
        for (int i = 0; i < iovcnt; i++) {
            ssize_t sent = connTLSWrite(conn_, iov[i].iov_base, iov[i].iov_len);
            if (sent <= 0) return tot_sent > 0 ? tot_sent : sent;
            tot_sent += sent;
            if ((size_t) sent != iov[i].iov_len) break;
        }
        return tot_sent;
    }

    /* The amount of all buffers is less than NET_MAX_WRITES_PER_EVENT, 
     * which is worth doing more memory copies in exchange for fewer system calls, 
     * so concatenate these scattered buffers into a contiguous piece of memory 
     * and send it away by one call to connTLSWrite(). */
    char buf[iov_bytes_len];
    size_t offset = 0;
    for (int i = 0; i < iovcnt; i++) {
        memcpy(buf + offset, iov[i].iov_base, iov[i].iov_len);
        offset += iov[i].iov_len;
    }
    return connTLSWrite(conn_, buf, iov_bytes_len);
}

static int connTLSRead(connection *conn_, void *buf, size_t buf_len) {
    tls_connection *conn = (tls_connection *) conn_;
    int ret;

    if (conn->c.state != CONN_STATE_CONNECTED) return -1;
    ERR_clear_error();
    ret = SSL_read(conn->ssl, buf, buf_len);
    ret = updateStateAfterSSLIO(conn, ret, 1);
    /* A graceful TLS shutdown (peer close_notify) leaves the connection in the
     * CLOSED state and returns -1. Report it as a zero-length read so callers
     * treat it as a clean EOF -- matching a plain socket read() returning 0 --
     * rather than as an error disconnect. */
    if (ret == -1 && conn->c.state == CONN_STATE_CLOSED) return 0;
    return ret;
}

static const char *connTLSGetLastError(connection *conn_) {
    tls_connection *conn = (tls_connection *) conn_;

    if (conn->ssl_error) return conn->ssl_error;
    return NULL;
}

static int connTLSSetWriteHandler(connection *conn, ConnectionCallbackFunc func, int barrier) {
    conn->write_handler = func;
    if (barrier)
        conn->flags |= CONN_FLAG_WRITE_BARRIER;
    else
        conn->flags &= ~CONN_FLAG_WRITE_BARRIER;
    updateSSLEvent((tls_connection *) conn);
    return C_OK;
}

static int connTLSSetReadHandler(connection *conn, ConnectionCallbackFunc func) {
    conn->read_handler = func;
    updateSSLEvent((tls_connection *) conn);
    return C_OK;
}

static void setBlockingTimeout(tls_connection *conn, long long timeout) {
    anetBlock(NULL, conn->c.fd);
    anetSendTimeout(NULL, conn->c.fd, timeout);
    anetRecvTimeout(NULL, conn->c.fd, timeout);
}

static void unsetBlockingTimeout(tls_connection *conn) {
    anetNonBlock(NULL, conn->c.fd);
    anetSendTimeout(NULL, conn->c.fd, 0);
    anetRecvTimeout(NULL, conn->c.fd, 0);
}

static int connTLSBlockingConnect(connection *conn_, const char *addr, int port, long long timeout) {
    tls_connection *conn = (tls_connection *) conn_;
    int ret;

    if (conn->c.state != CONN_STATE_NONE) return C_ERR;

    /* Initiate socket blocking connect first */
    if (connectionTypeTcp()->blocking_connect(conn_, addr, port, timeout) == C_ERR) return C_ERR;

    /* When tls-expected-peer-name is configured, verify the peer (server)
     * certificate against the configured name(s). This path is used by MIGRATE,
     * so it must enforce the same identity check as connTLSConnect. */
    if (tlsApplyExpectedPeerName(conn, addr) != C_OK) return C_ERR;

    /* Initiate TLS connection now.  We set up a send/recv timeout on the socket,
     * which means the specified timeout will not be enforced accurately. */
    SSL_set_fd(conn->ssl, conn->c.fd);
    setBlockingTimeout(conn, timeout);
    ERR_clear_error();

    if ((ret = SSL_connect(conn->ssl)) <= 0) {
        conn->c.state = CONN_STATE_ERROR;
        return C_ERR;
    }
    unsetBlockingTimeout(conn);

    tlsHandshakeCompleted(conn);
    return C_OK;
}

static ssize_t connTLSSyncWrite(connection *conn_, char *ptr, ssize_t size, long long timeout) {
    tls_connection *conn = (tls_connection *) conn_;

    setBlockingTimeout(conn, timeout);
    SSL_clear_mode(conn->ssl, SSL_MODE_ENABLE_PARTIAL_WRITE);
    ERR_clear_error();
    int ret = SSL_write(conn->ssl, ptr, size);
    ret = updateStateAfterSSLIO(conn, ret, 0);
    SSL_set_mode(conn->ssl, SSL_MODE_ENABLE_PARTIAL_WRITE);
    unsetBlockingTimeout(conn);

    return ret;
}

static ssize_t connTLSSyncRead(connection *conn_, char *ptr, ssize_t size, long long timeout) {
    tls_connection *conn = (tls_connection *) conn_;

    setBlockingTimeout(conn, timeout);
    ERR_clear_error();
    int ret = SSL_read(conn->ssl, ptr, size);
    ret = updateStateAfterSSLIO(conn, ret, 0);
    unsetBlockingTimeout(conn);

    return ret;
}

static ssize_t connTLSSyncReadLine(connection *conn_, char *ptr, ssize_t size, long long timeout) {
    tls_connection *conn = (tls_connection *) conn_;
    ssize_t nread = 0;

    setBlockingTimeout(conn, timeout);

    size--;
    while(size) {
        char c;

        ERR_clear_error();
        int ret = SSL_read(conn->ssl, &c, 1);
        ret = updateStateAfterSSLIO(conn, ret, 0);
        if (ret <= 0) {
            nread = -1;
            goto exit;
        }
        if (c == '\n') {
            *ptr = '\0';
            if (nread && *(ptr-1) == '\r') *(ptr-1) = '\0';
            goto exit;
        } else {
            *ptr++ = c;
            *ptr = '\0';
            nread++;
        }
        size--;
    }
exit:
    unsetBlockingTimeout(conn);
    return nread;
}

static const char *connTLSGetType(connection *conn_) {
    (void) conn_;

    return CONN_TYPE_TLS;
}

static int tlsHasPendingData(struct aeEventLoop *el) {
    list *pending_list = el->privdata[1];
    if (!pending_list)
        return 0;
    return listLength(pending_list) > 0;
}

static int tlsProcessPendingData(struct aeEventLoop *el) {
    list *pending_list = el->privdata[1];
    if (!pending_list) return 0;
    int processed = listLength(pending_list);
    for (int i = 0; i < processed; i++) {
        listNode *ln = listFirst(pending_list);
        if (!ln) break;
        tls_connection *conn = listNodeValue(ln);
        tlsPendingRemove(conn);
        tlsHandleEvent(conn, AE_READABLE);
    }
    return processed;
}

/* Format the key exchange group recorded by tlsHandshakeCompleted. Only the
 * connection's own fields are read, never the SSL object, so this is safe from
 * the main thread while an IO thread serves the connection. */
static const char *connTLSGetKeyExchangeGroup(connection *conn_, char *buf, size_t buflen) {
    tls_connection *conn = (tls_connection *) conn_;
    buf[0] = '\0';
    if (conn_->type != connectionTypeTls()) return buf;
    const char *prefix = (conn->flags & TLS_CONN_FLAG_RESUMED) ? "resumed:" : "";
    if (conn->kx_group)
        snprintf(buf, buflen, "%s%s", prefix, conn->kx_group);
    else if (conn->kx_group_id)
        snprintf(buf, buflen, "%sid:0x%x", prefix, conn->kx_group_id);
    return buf;
}

/* Fetch the peer certificate used for authentication on the specified
 * connection and return it as a PEM-encoded sds.
 */
static sds connTLSGetPeerCert(connection *conn_) {
    tls_connection *conn = (tls_connection *) conn_;
    if ((conn_->type != connectionTypeTls()) || !conn->ssl) return NULL;

    X509 *cert = SSL_get_peer_certificate(conn->ssl);
    if (!cert) return NULL;

    BIO *bio = BIO_new(BIO_s_mem());
    if (bio == NULL || !PEM_write_bio_X509(bio, cert)) {
        if (bio != NULL) BIO_free(bio);
        X509_free(cert);
        return NULL;
    }

    const char *bio_ptr;
    long long bio_len = BIO_get_mem_data(bio, &bio_ptr);
    sds cert_pem = sdsnewlen(bio_ptr, bio_len);
    BIO_free(bio);
    X509_free(cert);

    return cert_pem;
}

static ConnectionType CT_TLS = {
    /* connection type */
    .get_type = connTLSGetType,

    /* connection type initialize & finalize & configure */
    .init = tlsInit,
    .cleanup = tlsCleanup,
    .configure = tlsConfigure,
    .validate_config = tlsValidateConfig,

    /* ae & accept & listen & error & address handler */
    .ae_handler = tlsEventHandler,
    .accept_handler = tlsAcceptHandler,
    .addr = connTLSAddr,
    .is_local = connTLSIsLocal,
    .listen = connTLSListen,

    /* create/shutdown/close connection */
    .conn_create = connCreateTLS,
    .conn_create_accepted = connCreateAcceptedTLS,
    .shutdown = connTLSShutdown,
    .close = connTLSClose,

    /* connect & accept */
    .connect = connTLSConnect,
    .blocking_connect = connTLSBlockingConnect,
    .accept = connTLSAccept,

    /* event loop */
    .unbind_event_loop = connTLSUnbindEventLoop,
    .rebind_event_loop = connTLSRebindEventLoop,

    /* IO */
    .read = connTLSRead,
    .write = connTLSWrite,
    .writev = connTLSWritev,
    .set_write_handler = connTLSSetWriteHandler,
    .set_read_handler = connTLSSetReadHandler,
    .get_last_error = connTLSGetLastError,
    .sync_write = connTLSSyncWrite,
    .sync_read = connTLSSyncRead,
    .sync_readline = connTLSSyncReadLine,

    /* pending data */
    .has_pending_data = tlsHasPendingData,
    .process_pending_data = tlsProcessPendingData,

    /* TLS specified methods */
    .get_peer_cert = connTLSGetPeerCert,
    .get_peer_username = tlsGetPeerUsername,
    .set_verify_name = connTLSSetVerifyName,
    .get_key_exchange_group = connTLSGetKeyExchangeGroup,
};

int RedisRegisterConnectionTypeTLS(void) {
    return connTypeRegister(&CT_TLS);
}

#else   /* USE_OPENSSL */

int RedisRegisterConnectionTypeTLS(void) {
    serverLog(LL_VERBOSE, "Connection type %s not builtin", CONN_TYPE_TLS);
    return C_ERR;
}

#endif

#if BUILD_TLS_MODULE == 2 /* BUILD_MODULE */

#include "release.h"

int RedisModule_OnLoad(void *ctx, RedisModuleString **argv, int argc) {
    UNUSED(argv);
    UNUSED(argc);

    /* Connection modules must be part of the same build as redis. */
    if (strcmp(REDIS_BUILD_ID_RAW, redisBuildIdRaw())) {
        serverLog(LL_NOTICE, "Connection type %s was not built together with the redis-server used.", CONN_TYPE_TLS);
        return REDISMODULE_ERR;
    }

    if (RedisModule_Init(ctx,"tls",1,REDISMODULE_APIVER_1) == REDISMODULE_ERR)
        return REDISMODULE_ERR;

    /* Connection modules is available only bootup. */
    if ((RedisModule_GetContextFlags(ctx) & REDISMODULE_CTX_FLAGS_SERVER_STARTUP) == 0) {
        serverLog(LL_NOTICE, "Connection type %s can be loaded only during bootup", CONN_TYPE_TLS);
        return REDISMODULE_ERR;
    }

    RedisModule_SetModuleOptions(ctx, REDISMODULE_OPTIONS_HANDLE_REPL_ASYNC_LOAD);

    if(connTypeRegister(&CT_TLS) != C_OK)
        return REDISMODULE_ERR;

    return REDISMODULE_OK;
}

int RedisModule_OnUnload(void *arg) {
    UNUSED(arg);
    serverLog(LL_NOTICE, "Connection type %s can not be unloaded", CONN_TYPE_TLS);
    return REDISMODULE_ERR;
}
#endif
