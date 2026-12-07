# Bounded agent memory recency index

Use a dedicated sorted set key per authorized agent run or memory namespace. Call:
```sh
redis-cli --eval utils/agent-memory-index.lua agent:memory:run42 , put memory_a 10
redis-cli --eval utils/agent-memory-index.lua agent:memory:run42 , list 20
```

IDs refer to immutable external memory objects; logical sequences are positive integers at most 2^53-1. ZADD GT prevents an older replay from decreasing a retained member's score. The atomic script retains at most 1,000 identifiers, returns at most 100 per read, and refreshes a 24-hour TTL only for a surviving changed update. Equal scores are ordered by Redis reverse lexicographic ordering. Reads do not refresh retention. Use unique monotonic sequences when strict chronology is required.

This is a recency index, not vector search, a semantic memory store, or a durable deduplication ledger. Trimmed IDs can be reintroduced by later writes; a lost/expired/evicted key is not historical evidence. External objects require separate retention and authorization. Prevent direct mutation of the index, use bounded tenant/run namespaces and treat returned IDs as untrusted references. Atomicity applies on the executing primary only.

Test from repository root after building: `./runtest --single unit/agent-memory-index`.
