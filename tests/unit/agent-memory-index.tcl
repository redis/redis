start_server {tags {"agent-memory-index"}} {
    set fd [open utils/agent-memory-index.lua r]
    set script [read $fd]
    close $fd
    test {Memory recency is ordered and stale retries do not regress it} {
        r del agent:memory
        assert_equal {indexed} [r eval $script 1 agent:memory put a 10]
        assert_equal {indexed} [r eval $script 1 agent:memory put b 20]
        assert_equal {unchanged} [r eval $script 1 agent:memory put b 5]
        assert_equal {unchanged} [r eval $script 1 agent:memory put b 20]
        assert_equal {b a} [r eval $script 1 agent:memory list 2]
        assert_equal {indexed} [r eval $script 1 agent:memory put a 30]
        assert_equal {a b} [r eval $script 1 agent:memory list 2]
        assert {[r pttl agent:memory] > 0}
    }
    test {Memory index evicts oldest entries and rejects malformed input} {
        r del agent:memory
        for {set i 1} {$i <= 1001} {incr i} {
            r eval $script 1 agent:memory put id$i $i
        }
        assert_equal 1000 [r zcard agent:memory]
        assert_equal {id1001 id1000} [r eval $script 1 agent:memory list 2]
        assert_equal {unchanged} [r eval $script 1 agent:memory put id1 1]
        assert_equal 1000 [r zcard agent:memory]
        assert_error {*invalid memory*} {r eval $script 1 agent:memory put bad 9007199254740992}
        assert_error {*invalid count*} {r eval $script 1 agent:memory list 101}
    }
}
