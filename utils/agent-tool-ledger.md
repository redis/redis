# Atomic tool-call ledger for agent orchestration

A reference Redis Lua protocol, not a new Redis command. Use a dedicated key per tenant and logical tool call, a lowercase SHA-256 fingerprint of the canonical action and arguments, and a fresh random 128-bit hex attempt token for every new attempt.

```sh
redis-cli --eval utils/agent-tool-ledger.lua agent:tenant1:call1 , claim "$FINGERPRINT" "$TOKEN" 30000 86400000
redis-cli --eval utils/agent-tool-ledger.lua agent:tenant1:call1 , complete "$FINGERPRINT" "$TOKEN" "result-reference" 86400000
```

Only acquired permits work to begin. busy means another live lease; complete returns the stored result; conflict rejects mismatched input; stale rejects an expired or displaced attempt. Do not blindly retry ambiguous side effects. For remote actions use the downstream system's own idempotency key or fencing protocol; Redis cannot make external calls exactly once. A lost claim response is ambiguous; wait for expiry or reconcile before starting work. TTL, eviction, failover and data loss limit deduplication guarantees. Use appropriate persistence and a no-eviction policy if required, and choose retention longer than retry windows. Tokens must never be reused. The server clock determines leases; clock jumps can affect timing. Result data is limited to 64 KiB; store a reference rather than credentials or sensitive outputs. Retention and lease arguments are integer milliseconds, 1 to 604800000 each. Each operation touches one hash, making it compatible with single-slot cluster routing. Apply ACLs and key isolation externally. Test with `./runtest --single unit/agent-tool-ledger`.
