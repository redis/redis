start_server {tags {"agent-token-budget"}} {
    set fd [open utils/agent-token-budget.lua r]
    set script [read $fd]
    close $fd
    test {Agent budget reserves and settles exactly once per ID} {
        r del agent:budget
        assert_equal {initialized 100} [r eval $script 1 agent:budget init 100 60000]
        assert_equal {exists} [r eval $script 1 agent:budget init 200 60000]
        assert_equal {reserved 70} [r eval $script 1 agent:budget reserve first 70]
        assert_equal {reserved 70} [r eval $script 1 agent:budget reserve first 70]
        assert_equal {conflict} [r eval $script 1 agent:budget reserve first 71]
        assert_equal {denied 30} [r eval $script 1 agent:budget reserve second 40]
        assert_equal {overrun} [r eval $script 1 agent:budget settle first 71]
        assert_equal {settled 0} [r eval $script 1 agent:budget settle first 0]
        assert_equal {settled 0} [r eval $script 1 agent:budget settle first 0]
        assert_equal {conflict} [r eval $script 1 agent:budget settle first 1]
        assert_equal {settled 0} [r eval $script 1 agent:budget reserve first 70]
        assert_equal 100 [r hget agent:budget remaining]
        assert_equal {reserved 100} [r eval $script 1 agent:budget reserve second 100]
        assert_equal {denied 0} [r eval $script 1 agent:budget reserve third 1]
        assert_equal {unknown} [r eval $script 1 agent:budget settle third 0]
        assert {[r pttl agent:budget] > 0}
        r del agent:budget
        assert_equal {missing} [r eval $script 1 agent:budget reserve first 70]
    }
    test {Agent budget rejects malformed input before writing} {
        r del agent:bad
        assert_error {*invalid budget*} {r eval $script 1 agent:bad init -1 1000}
        assert_equal 0 [r exists agent:bad]
        assert_error {*invalid reservation*} {r eval $script 1 agent:bad reserve a 1.5}
    }
}
