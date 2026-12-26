#include "redismodule.h"
#include <string.h>

static long long calls;

static const char *validate(RedisModuleString *const *argv, int argc) {
    calls++;
    if (argc < 2) return NULL;
    size_t len;
    const char *key = RedisModule_StringPtrLen(argv[1], &len);
    if (len == 6 && !memcmp(key, "denied", 6)) return "request rejected";
    return NULL;
}

static int count(RedisModuleCtx *ctx, RedisModuleString **argv, int argc) {
    REDISMODULE_NOT_USED(argv);
    REDISMODULE_NOT_USED(argc);
    return RedisModule_ReplyWithLongLong(ctx, calls);
}

static int removeValidator(RedisModuleCtx *ctx, RedisModuleString **argv, int argc) {
    REDISMODULE_NOT_USED(argv);
    REDISMODULE_NOT_USED(argc);
    return RedisModule_ReplyWithLongLong(ctx,
        RedisModule_UnregisterRequestValidator(ctx, "set") == REDISMODULE_OK);
}

int RedisModule_OnLoad(RedisModuleCtx *ctx, RedisModuleString **argv, int argc) {
    REDISMODULE_NOT_USED(argv);
    if (RedisModule_Init(ctx, "requestvalidator", 1, REDISMODULE_APIVER_1) != REDISMODULE_OK)
        return REDISMODULE_ERR;
    if (RedisModule_CreateCommand(ctx, "validator.count", count, "readonly", 0, 0, 0) ||
        RedisModule_CreateCommand(ctx, "validator.remove", removeValidator, "", 0, 0, 0))
        return REDISMODULE_ERR;

    if (RedisModule_RegisterRequestValidator(ctx, "SeT", validate) != REDISMODULE_OK ||
        RedisModule_RegisterRequestValidator(ctx, "set", validate) != REDISMODULE_ERR ||
        RedisModule_RegisterRequestValidator(ctx, "nonexistent", validate) != REDISMODULE_ERR ||
        RedisModule_RegisterRequestValidator(ctx, "validator.count", validate) != REDISMODULE_ERR ||
        RedisModule_RegisterRequestValidator(ctx, "get", NULL) != REDISMODULE_ERR)
        return REDISMODULE_ERR;

    /* Exercise cleanup after a partially successful load. */
    return argc ? REDISMODULE_ERR : REDISMODULE_OK;
}
