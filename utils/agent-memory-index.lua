-- Bounded index of immutable memory identifiers ordered by logical sequence.
-- KEYS[1]: per-run ZSET; ARGV: put id sequence | list count.
local function uint(s, lo, hi)
    if not s or #s > 16 or not string.match(s, "^%d+$") then return nil end
    local n = tonumber(s)
    if not n or n < lo or n > hi or n ~= math.floor(n) then return nil end
    return n
end
if #KEYS ~= 1 then return redis.error_reply("one key required") end
local key = KEYS[1]
if ARGV[1] == "list" and #ARGV == 2 then
    local count = uint(ARGV[2], 1, 100)
    if not count then return redis.error_reply("invalid count") end
    return redis.call("ZREVRANGE", key, 0, count-1)
end
if ARGV[1] ~= "put" or #ARGV ~= 3 then return redis.error_reply("invalid operation") end
local id = ARGV[2]
local seq = uint(ARGV[3], 1, 9007199254740991)
if not seq or #id < 1 or #id > 128 or not string.match(id, "^[%w_-]+$") then
    return redis.error_reply("invalid memory identifier or sequence")
end
local changed = redis.call("ZADD", key, "GT", "CH", ARGV[3], id)
local excess = redis.call("ZCARD", key) - 1000
if excess > 0 then redis.call("ZREMRANGEBYRANK", key, 0, excess-1) end
-- Refresh only when an accepted update survives trimming.
if changed == 1 and redis.call("ZSCORE", key, id) then
    redis.call("PEXPIRE", key, 86400000)
    return {"indexed"}
end
return {"unchanged"}
