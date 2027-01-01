set testmodule [file normalize tests/modules/timer.so]

start_server {tags {"modules external:skip"}} {
    r module load $testmodule

    test {RM_CreateTimer: a sequence of timers work} {
        # We can't guarantee same-ms but we try using MULTI/EXEC
        r multi
        for {set i 0} {$i < 20} {incr i} {
            r test.createtimer 10 timer-incr-key
        }
        r exec

        after 500
        assert_equal 20 [r get timer-incr-key]
    }

    test {RM_GetTimer: basic sanity} {
        # Getting non-existing timer
        assert_equal {} [r test.gettimer 0]

        # Getting a real timer
        set id [r test.createtimer 10000 timer-incr-key]
        set info [r test.gettimer $id]

        assert_equal "timer-incr-key" [lindex $info 0]
        set remaining [lindex $info 1]
        assert {$remaining < 10000 && $remaining > 1}
        # Stop the timer after get timer test
        assert_equal 1 [r test.stoptimer $id]
    }

    test {RM_StopTimer: basic sanity} {
        r set "timer-incr-key" 0
        set id [r test.createtimer 1000 timer-incr-key]

        assert_equal 1 [r test.stoptimer $id]

        # Wait to be sure timer doesn't execute
        after 2000
        assert_equal 0 [r get timer-incr-key]

        # Stop non-existing timer
        assert_equal 0 [r test.stoptimer $id]
    }

    test {Timer appears non-existing after it fires} {
        r set "timer-incr-key" 0
        set id [r test.createtimer 10 timer-incr-key]

        # verify timer fired
        after 500
        assert_equal 1 [r get timer-incr-key]

        # verify id does not exist
        assert_equal {} [r test.gettimer $id]
    }

    test "Module can be unloaded when timer was finished" {
        r set "timer-incr-key" 0
        r test.createtimer 500 timer-incr-key

        # Make sure the Timer has not been fired
        assert_equal 0 [r get timer-incr-key]
        # Module can not be unloaded since the timer was ongoing
        catch {r module unload timer} err
        assert_match {*the module holds timer that is not fired*} $err

        # Wait to be sure timer has been finished
        wait_for_condition 10 500 {
            [r get timer-incr-key] == 1
        } else {
            fail "Timer not fired"
        }

        # Timer fired, can be unloaded now.
        assert_equal {OK} [r module unload timer]
    }

    test "Module can be unloaded when timer was stopped" {
        r module load $testmodule
        r set "timer-incr-key" 0
        set id [r test.createtimer 5000 timer-incr-key]

        # Module can not be unloaded since the timer was ongoing
        catch {r module unload timer} err
        assert_match {*the module holds timer that is not fired*} $err

        # Stop the timer
        assert_equal 1 [r test.stoptimer $id]

        # Make sure the Timer has not been fired
        assert_equal 0 [r get timer-incr-key]

        # Timer has stopped, can be unloaded now.
        assert_equal {OK} [r module unload timer]
    }

    test "MODULE LOADEX with unconsumed config does not crash when module holds a timer" {
        # Timers created during OnLoad inherit the temp client's DB 0.
        if {!$::singledb} {
            r select 0
        }
        r set "loadex-timer-key" 0
        catch {r module loadex $testmodule CONFIG nonexistent_cfg 1 ARGS onload_timer 200 loadex-timer-key} err
        assert_match {*ERR Error loading the extension*} $err
        assert_equal {PONG} [r ping]

        # Wait for the timer created during OnLoad to fire, then unload cleanly.
        wait_for_condition 50 100 {
            [r get loadex-timer-key] == 1
        } else {
            fail "OnLoad timer did not fire"
        }
        assert_equal {OK} [r module unload timer]
        if {!$::singledb} {
            r select 9
        }
    }
}

start_server {tags {"modules external:skip"}} {
    r module load $testmodule

    proc eventloop_cycles {} {
        return [getInfoProperty [r info stats] eventloop_cycles]
    }

    # Active defrag keeps an idle server's event loop busy by itself, so the
    # cycle count says nothing about timers there.
    test {RM_CreateTimer: a timer longer than INT_MAX ms does not spin the event loop} {
        r set "timer-incr-key" 0
        # 100 s short of 2^32 ms. Truncated to an int, the delay to it is about
        # -100,000, so ae would schedule the event 100 s in the past and fire it
        # on every cycle. Delays nearer 2^31 wrap further back, which on a host
        # up for less than about 25 days lands in the far future instead.
        set long_id [r test.createtimer 4294867306 timer-long-key]
        # A short timer makes the timer handler run while the long one is
        # pending, which is when the delay to the long one is returned.
        r test.createtimer 10 timer-incr-key
        wait_for_condition 50 100 {
            [r get timer-incr-key] == 1
        } else {
            fail "Short timer not fired"
        }

        set before [eventloop_cycles]
        after 1000
        set cycles [expr {[eventloop_cycles] - $before}]
        # An idle server runs about hz cycles a second, plus a few for the
        # INFO calls. A spinning loop runs hundreds of thousands.
        assert_lessthan $cycles 1000

        # Timers created after the long one still fire.
        r test.createtimer 10 timer-incr-key
        wait_for_condition 50 100 {
            [r get timer-incr-key] == 2
        } else {
            fail "Timer created after the long one not fired"
        }

        assert_equal {} [r get timer-long-key]
        assert_equal 1 [r test.stoptimer $long_id]
    } {} {debug_defrag:skip}

    test {RM_CreateTimer: a period near LLONG_MAX ms does not overflow} {
        set id [r test.createtimer 9223372036854775807 timer-huge-key]
        after 200
        assert_equal {} [r get timer-huge-key]
        set remaining [lindex [r test.gettimer $id] 1]
        assert_morethan $remaining 2147483647
        assert_equal 1 [r test.stoptimer $id]
    }

    test {RM_CreateTimer: a negative period fires at once} {
        # Far enough below zero that the expiry time would wrap past the
        # host's uptime and never come due.
        r test.createtimer -1000000000000 timer-negative-key
        wait_for_condition 50 100 {
            [r get timer-negative-key] == 1
        } else {
            fail "Timer with a negative period not fired"
        }
    }
}
