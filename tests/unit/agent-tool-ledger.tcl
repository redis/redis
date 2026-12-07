start_server {tags {"agent-tool-ledger"}} {
    set fd [open utils/agent-tool-ledger.lua r]
    set ledger [read $fd]
    close $fd
    set fp [string repeat a 64]
    set other [string repeat b 64]
    set t1 [string repeat 1 32]
    set t2 [string repeat 2 32]
    test {Agent ledger claims, deduplicates, rejects conflicts and returns cached result} {
        r del agent:tool:1
        assert_equal {acquired} [r eval $ledger 1 agent:tool:1 claim $fp $t1 10000 10000]
        assert_equal {busy} [r eval $ledger 1 agent:tool:1 claim $fp $t2 10000 10000]
        assert_equal {conflict} [r eval $ledger 1 agent:tool:1 claim $other $t2 10000 10000]
        assert_equal {stale} [r eval $ledger 1 agent:tool:1 complete $fp $t2 wrong 10000]
        assert_equal {complete result} [r eval $ledger 1 agent:tool:1 complete $fp $t1 result 10000]
        assert_equal {complete result} [r eval $ledger 1 agent:tool:1 claim $fp $t2 10000 10000]
        assert_equal {conflict} [r eval $ledger 1 agent:tool:1 claim $other $t2 10000 10000]
        assert {[r pttl agent:tool:1] > 0}
    }
    test {Agent ledger rejects expired owners and permits reclaim by fresh token} {
        r del agent:tool:2
        assert_equal {acquired} [r eval $ledger 1 agent:tool:2 claim $fp $t1 10000 10000]
        # Set an expired server-clock deadline deterministically, without sleeps.
        r hset agent:tool:2 deadline 0
        assert_equal {stale} [r eval $ledger 1 agent:tool:2 complete $fp $t1 late 10000]
        assert_equal {stale} [r eval $ledger 1 agent:tool:2 claim $fp $t1 10000 10000]
        assert_equal {acquired} [r eval $ledger 1 agent:tool:2 claim $fp $t2 10000 10000]
        assert_equal {stale} [r eval $ledger 1 agent:tool:2 complete $fp $t1 late 10000]
        assert_equal {complete fresh} [r eval $ledger 1 agent:tool:2 complete $fp $t2 fresh 10000]
    }
    test {Agent ledger rejects invalid arguments before mutating state} {
        r del agent:tool:3
        assert_error "*invalid lease*" {r eval $ledger 1 agent:tool:3 claim $fp $t1 0 10000}
        assert_error "*invalid fingerprint*" {r eval $ledger 1 agent:tool:3 claim bad $t1 1000 10000}
        assert_error "*invalid retention*" {r eval $ledger 1 agent:tool:3 claim $fp $t1 1000 0}
        assert_equal 0 [r exists agent:tool:3]
    }
}
