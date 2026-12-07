-- Atomic token reservations for external agents. One hash per budget window.
-- KEYS[1] budget key. ARGV: init limit ttl_ms | reserve id amount | settle id actual.
local function integer(s, min, max)
    if not s or not string.match(s, "^%d+$") then return nil end
    local n = tonumber(s)
    if not n or n < min or n > max or n ~= math.floor(n) then return nil end
    return n
end
local key = KEYS[1]
local op = ARGV[1]
if #KEYS ~= 1 or #ARGV ~= 3 then return redis.error_reply("invalid arguments") end
if op == "init" then
    local limit = integer(ARGV[2], 1, 2147483647)
    local ttl = integer(ARGV[3], 1, 86400000)
    if not limit or not ttl then return redis.error_reply("invalid budget or TTL") end
    if redis.call("EXISTS", key) ~= 0 then return {"exists"} end
    redis.call("HSET", key, "remaining", limit, "count", 0)
    redis.call("PEXPIRE", key, ttl)
    return {"initialized", limit}
end
if op ~= "reserve" and op ~= "settle" then return redis.error_reply("unknown operation") end
local id = ARGV[2]
local amount = integer(ARGV[3], op == "reserve" and 1 or 0, 2147483647)
if not id or #id > 64 or not string.match(id, "^[%w_-]+$") or not amount then
    return redis.error_reply("invalid reservation")
end
local remaining = tonumber(redis.call("HGET", key, "remaining"))
if not remaining then return {"missing"} end
local reserved = tonumber(redis.call("HGET", key, "r:" .. id))
local actual = tonumber(redis.call("HGET", key, "s:" .. id))
if op == "reserve" then
    if reserved then
        if reserved ~= amount then return {"conflict"} end
        if actual then return {"settled", actual} end
        return {"reserved", reserved}
    end
    if amount > remaining then return {"denied", remaining} end
    if tonumber(redis.call("HGET", key, "count")) >= 10000 then return {"capacity"} end
    redis.call("HSET", key, "r:" .. id, amount, "remaining", remaining - amount)
    redis.call("HINCRBY", key, "count", 1)
    return {"reserved", amount}
end
if not reserved then return {"unknown"} end
if actual then
    if actual ~= amount then return {"conflict"} end
    return {"settled", actual}
end
if amount > reserved then return {"overrun"} end
redis.call("HSET", key, "s:" .. id, amount, "remaining", remaining + reserved - amount)
return {"settled", amount}
