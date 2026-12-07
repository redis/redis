-- Atomic single-key tool-call ledger. See agent-tool-ledger.md.
-- EVAL script 1 key claim fingerprint attempt-token lease-ms retention-ms
-- EVAL script 1 key complete fingerprint attempt-token result retention-ms
local function valid_hex(s, n)
    return s and #s == n and string.match(s, "^[0-9a-f]+$") ~= nil
end
local function ms(s)
    if not s or not string.match(s, "^%d+$") or #s > 9 then return nil end
    local n = tonumber(s)
    if not n or n < 1 or n > 604800000 then return nil end
    return n
end
if #KEYS ~= 1 or #ARGV ~= 5 then
    return redis.error_reply("ERR expected one key and five arguments")
end
local action, fingerprint, token = ARGV[1], ARGV[2], ARGV[3]
if not valid_hex(fingerprint, 64) or not valid_hex(token, 32) then
    return redis.error_reply("ERR invalid fingerprint or attempt token")
end
local retention = ms(ARGV[5])
if not retention then return redis.error_reply("ERR invalid retention") end
local lease
if action == "claim" then
    lease = ms(ARGV[4])
    if not lease then return redis.error_reply("ERR invalid lease") end
elseif action == "complete" then
    if #ARGV[4] > 65536 then return redis.error_reply("ERR result too large") end
else
    return redis.error_reply("ERR unknown action")
end

local key = KEYS[1]
local t = redis.call("TIME")
local now = tonumber(t[1]) * 1000 + math.floor(tonumber(t[2]) / 1000)
local record = redis.call("HMGET", key, "state", "fingerprint", "token", "deadline", "result")
local state = record[1]
if not state and redis.call("EXISTS", key) == 1 then
    return redis.error_reply("ERR invalid ledger record")
end
if state then
    if state ~= "running" and state ~= "complete" then
        return redis.error_reply("ERR invalid ledger state")
    end
    if record[2] ~= fingerprint then return {"conflict"} end
    if state == "complete" then
        if record[5] == false then return redis.error_reply("ERR missing result") end
        return {"complete", record[5]}
    end
    if not valid_hex(record[3], 32) or not tonumber(record[4]) then
        return redis.error_reply("ERR invalid running record")
    end
end
if action == "claim" then
    if state == "running" and tonumber(record[4]) > now then
        return {"busy"}
    end
    -- Reclaims must use a fresh token, even if the caller previously owned it.
    if state == "running" and record[3] == token then return {"stale"} end
    redis.call("HSET", key, "state", "running", "fingerprint", fingerprint,
        "token", token, "deadline", string.format("%.0f", now + lease))
    redis.call("HDEL", key, "result")
    redis.call("PEXPIRE", key, lease + retention)
    return {"acquired"}
end
if state ~= "running" or record[3] ~= token or tonumber(record[4]) <= now then
    return {"stale"}
end
redis.call("HSET", key, "state", "complete", "result", ARGV[4])
redis.call("HDEL", key, "deadline", "token")
redis.call("PEXPIRE", key, retention)
return {"complete", ARGV[4]}
