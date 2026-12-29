proc obuf_client_field {name field} {
    set c [lsearch -inline [split [r client list] "\r\n"] *name=$name*]
    if {$c eq ""} {return -1}
    if {![regexp " $field=(\[0-9\]+)" $c - val]} {return -1}
    return $val
}

start_server {tags {"obuf-limits external:skip logreqres:skip"}} {
    test {CONFIG SET client-output-buffer-limit} {
        set oldval [lindex [r config get client-output-buffer-limit] 1]

        catch {r config set client-output-buffer-limit "wrong number"} e
        assert_match {*Wrong*arguments*} $e

        catch {r config set client-output-buffer-limit "invalid_class 10mb 10mb 60"} e
        assert_match {*Invalid*client*class*} $e
        catch {r config set client-output-buffer-limit "master 10mb 10mb 60"} e
        assert_match {*Invalid*client*class*} $e

        catch {r config set client-output-buffer-limit "normal 10mbs 10mb 60"} e
        assert_match {*Error*hard*} $e

        catch {r config set client-output-buffer-limit "replica 10mb 10mbs 60"} e
        assert_match {*Error*soft*} $e

        catch {r config set client-output-buffer-limit "pubsub 10mb 10mb 60s"} e
        assert_match {*Error*soft_seconds*} $e

        r config set client-output-buffer-limit "normal 1mb 2mb 60 replica 3mb 4mb 70 pubsub 5mb 6mb 80"
        set res [lindex [r config get client-output-buffer-limit] 1]
        assert_equal $res "normal 1048576 2097152 60 slave 3145728 4194304 70 pubsub 5242880 6291456 80"

        r config set client-output-buffer-limit "normal 18014398509481985kb 0 0 replica 0 0 0 pubsub 0 0 0"
        set res [lindex [r config get client-output-buffer-limit] 1]
        assert_equal $res "normal 18446744073709551615 0 0 slave 0 0 0 pubsub 0 0 0"

        # Set back to the original value.
        r config set client-output-buffer-limit $oldval
    }

    test {Client output buffer hard limit is enforced} {
        r config set client-output-buffer-limit {pubsub 100000 0 0}
        set rd1 [redis_deferring_client]

        $rd1 subscribe foo
        set reply [$rd1 read]
        assert {$reply eq "subscribe foo 1"}

        set omem 0
        while 1 {
            # The larger content size ensures that client.buf gets filled more quickly,
            # allowing us to correctly observe the gradual increase of `omem`
            r publish foo [string repeat bar 50]
            set clients [split [r client list] "\r\n"]
            set c [split [lindex $clients 1] " "]
            if {![regexp {omem=([0-9]+)} $c - omem]} break
            if {$omem > 200000} break
        }
        assert {$omem >= 70000 && $omem < 200000}
        $rd1 close
    }
    
    foreach {soft_limit_time wait_for_timeout} {3 yes
                                                4 no } {
        if $wait_for_timeout {
            set test_name "Client output buffer soft limit is enforced if time is overreached"
        } else {
            set test_name "Client output buffer soft limit is not enforced too early and is enforced when no traffic"
        }

        test $test_name {
            r config set client-output-buffer-limit "pubsub 0 100000 $soft_limit_time"
            set soft_limit_time [expr $soft_limit_time*1000]
            set rd1 [redis_deferring_client]

            $rd1 client setname test_client
            set reply [$rd1 read]
            assert {$reply eq "OK"}

            $rd1 subscribe foo
            set reply [$rd1 read]
            assert {$reply eq "subscribe foo 1"}

            set omem 0
            set start_time 0
            set time_elapsed 0
            set last_under_limit_time [clock milliseconds]
            while 1 {
                r publish foo [string repeat "x" 1000]
                set clients [split [r client list] "\r\n"]
                set c [lsearch -inline $clients *name=test_client*]
                if {$start_time != 0} {
                    set time_elapsed [expr {[clock milliseconds]-$start_time}]
                    # Make sure test isn't taking too long
                    assert {$time_elapsed <= [expr $soft_limit_time+3000]}
                }
                if {$wait_for_timeout && $c == ""} {
                    # Make sure we're disconnected when we reach the soft limit
                    assert {$omem >= 100000 && $time_elapsed >= $soft_limit_time}
                    break
                } else {
                    assert {[regexp {omem=([0-9]+)} $c - omem]}
                }
                if {$omem > 100000} {
                    if {$start_time == 0} {set start_time $last_under_limit_time}
                    if {!$wait_for_timeout && $time_elapsed >= [expr $soft_limit_time-1000]} break
                    # Slow down loop when omem has reached the limit.
                    after 10
                } else {
                    # if the OS socket buffers swallowed what we previously filled, reset the start timer.
                    set start_time 0
                    set last_under_limit_time [clock milliseconds]
                }
            }

            if {!$wait_for_timeout} {
                # After we completely stopped the traffic, wait for soft limit to time out
                set timeout [expr {$soft_limit_time+1500 - ([clock milliseconds]-$start_time)}]
                wait_for_condition [expr $timeout/10] 10 {
                    [lsearch [split [r client list] "\r\n"] *name=test_client*] == -1
                } else {
                    fail "Soft limit timed out but client still connected"
                }
            }

            $rd1 close
        }
    }

    test {No response for single command if client output buffer hard limit is enforced} {
        r config set latency-tracking no
        r config set client-output-buffer-limit {normal 100000 0 0}
        # Total size of all items must be more than 100k
        set item [string repeat "x" 1000]
        for {set i 0} {$i < 150} {incr i} {
            r lpush mylist $item
        }
        set orig_mem [s used_memory]
        # Set client name and get all items
        set rd [redis_deferring_client]
        $rd client setname mybiglist
        assert {[$rd read] eq "OK"}
        $rd lrange mylist 0 -1
        $rd flush
        after 100

        # Before we read reply, redis will close this client.
        set clients [r client list]
        assert_no_match "*name=mybiglist*" $clients
        set cur_mem [s used_memory]
        # 10k just is a deviation threshold
        assert {$cur_mem < 10000 + $orig_mem}

        # Read nothing
        set fd [$rd channel]
        assert_equal {} [$rd rawread]
    }

    # Note: This test assumes that what's written with one write, will be read by redis in one read.
    # this assumption is wrong, but seem to work empirically (for now)
    test {No response for multi commands in pipeline if client output buffer limit is enforced} {
        r config set client-output-buffer-limit {normal 100000 0 0}
        set value [string repeat "x" 10000]
        r set bigkey $value
        set rd [redis_deferring_client]
        $rd client setname multicommands
        assert_equal "OK" [$rd read]

        set server_pid [s process_id]
        # Pause the server, so that the client's write will be buffered
        pause_process $server_pid

        # Create a pipeline of commands that will be processed in one socket read.
        # It is important to use one write, in TLS mode independent writes seem
        # to wait for response from the server.
        # Total size should be less than OS socket buffer, redis can
        # execute all commands in this pipeline when it wakes up.
        set buf ""
        for {set i 0} {$i < 15} {incr i} {
            append buf "set $i $i\r\n"
            append buf "get $i\r\n"
            append buf "del $i\r\n"
            # One bigkey is 10k, total response size must be more than 100k
            append buf "get bigkey\r\n"
        }
        $rd write $buf
        $rd flush

        # Resume the server to process the pipeline in one go
        resume_process $server_pid
        # Make sure the pipeline of commands is processed
        wait_for_condition 100 10 {
            [expr {[regexp {calls=(\d+)} [cmdrstat get r] -> calls] ? $calls : 0}] >= 5
        } else {
            fail "the pipeline of commands commands is not processed"
        }

        # Redis must wake up if it can send reply
        assert_equal "PONG" [r ping]
        set clients [r client list]
        assert_no_match "*name=multicommands*" $clients
        assert_equal {} [$rd rawread]
    }

    test {Execute transactions completely even if client output buffer limit is enforced} {
        r config set client-output-buffer-limit {normal 100000 0 0}
        # Total size of all items must be more than 100k
        set item [string repeat "x" 1000]
        for {set i 0} {$i < 150} {incr i} {
            r lpush mylist2 $item
        }

        # Output buffer limit is enforced during executing transaction
        r client setname transactionclient
        r set k1 v1
        r multi
        r set k2 v2
        r get k2
        r lrange mylist2 0 -1
        r set k3 v3
        r del k1
        catch {[r exec]} e
        assert_match "*I/O error*" $e
        reconnect
        set clients [r client list]
        assert_no_match "*name=transactionclient*" $clients

        # Transactions should be executed completely
        assert_equal {} [r get k1]
        assert_equal "v2" [r get k2]
        assert_equal "v3" [r get k3]
    }

    test "Obuf limit, HRANDFIELD with huge count stopped mid-run" {
        r config set client-output-buffer-limit {normal 1000000 0 0}
        r hset myhash a b
        catch {r hrandfield myhash -999999999} e
        assert_match "*I/O error*" $e
        reconnect
    }

    test "Obuf limit, ZRANDMEMBER with a large positive count stopped mid-run" {
        r config set client-output-buffer-limit {normal 0 0 0}
        r del myzset
        for {set i 0} {$i < 20000} {incr i 1000} {
            set args {}
            for {set j $i} {$j < $i + 1000} {incr j} { lappend args $j member:$j }
            r zadd myzset {*}$args
        }
        assert_encoding btree myzset
        set before [s client_output_buffer_limit_disconnections]
        r config set client-output-buffer-limit {normal 65536 0 0}
        # A sampling walk abandoned for a closing client must neither assert
        # nor leak. Replies to a closing client are dropped, so this does not
        # tell the early stop apart from a full walk.
        catch {r zrandmember myzset 15000 withscores} e
        assert_match "*I/O error*" $e
        reconnect
        assert_equal [expr {$before + 1}] [s client_output_buffer_limit_disconnections]
        r config set client-output-buffer-limit {normal 0 0 0}
        assert_equal 15000 [llength [r zrandmember myzset 15000]]
        r del myzset
    }

    test "Obuf limit, KEYS stopped mid-run" {
        r config set client-output-buffer-limit {normal 100000 0 0}
        populate 1000 "long-key-name-prefix-of-100-chars-------------------------------------------------------------------"
        catch {r keys *} e
        assert_match "*I/O error*" $e
        reconnect
    }

    test "zero-copy referenced reply bytes are reflected in memory stats" {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0}
        # Use a value large enough to trigger copy avoidance
        set val_size 100000
        r set bigkey [string repeat v $val_size]

        # Use MULTI/EXEC so all observers see the zero-copy ref before it is sent.
        r client setname refmem_test
        r multi
        r get bigkey      ;# adds zero-copy ref to output buffer
        r client list     ;# per-client omem / omem-shared / omem-unshared / tot-mem
        r info memory     ;# global mem_clients_normal_shared / mem_clients_normal_unshared
        r memory stats    ;# clients.normal.shared and clients.normal.unshared
        set res [r exec]
        
        # omem-shared tracks total shared reply bytes, key is still alive so omem-unshared must be 0.
        set clients [split [string trim [lindex $res 1]] "\r\n"]
        set c [lsearch -inline $clients *name=refmem_test*]
        regexp {omem-shared=([0-9]+)} $c - omem_shared
        regexp {omem-unshared=([0-9]+)} $c - omem_unshared
        assert {$omem_shared >= $val_size}
        assert_equal 0 $omem_unshared

        # mem_clients_normal_shared is updated incrementally, so it doesn't reflect the reply yet;
        # normal.unshared is 0 since the key is still in keyspace
        set info_mem [lindex $res 2]
        assert_equal 0 [getInfoProperty $info_mem mem_clients_normal_unshared]
        set mem_stats [lindex $res 3]
        assert_equal 0 [dict get $mem_stats clients.normal.unshared] ;# key still in keyspace

        # After the reply is fully sent, the global counter must return to 0
        wait_for_condition 50 10 {
            [s mem_clients_normal_shared] == 0
        } else {
            fail "mem_clients_normal_shared did not return to 0 after reply was sent"
        }
    }

    test "shared reply bytes are tracked as unshared after the key is deleted" {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0}

        set rr [redis_deferring_client]
        $rr client setname test_client
        $rr flush

        # Repeatedly SET/GET/DEL a big key on a deferred client and poll CLIENT LIST
        # until omem-unshared on test_client reflects the referenced bytes.
        set val_size 100000
        set deadline [expr {[clock milliseconds] + 5000}]
        while {true} {
            r set k [string repeat v $val_size]
            $rr get k
            $rr del k
            $rr flush
            after 10

            set clients [split [r client list] "\r\n"]
            set c [lsearch -inline $clients *name=test_client*]
            regexp {omem-shared=([0-9]+)} $c - omem_shared
            regexp {omem-unshared=([0-9]+)} $c - omem_unshared
            if {$omem_unshared >= $val_size} {
                assert_morethan_equal $omem_shared $omem_unshared
                break
            }

            if {[clock milliseconds] > $deadline} {
                fail "timed out waiting for omem-unshared to reflect unshared bytes"
            }
        }

        $rr close
    }

    test {RESP3 subscriber with large replies uses the normal limit and counts only push bytes} {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 100000 0 0}
        r set bigkey [string repeat x 1000000]
        set msg [string repeat m 1000]
        set push_len 1035

        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname mixed
        $rd read
        $rd subscribe foo
        $rd read

        for {set i 0} {$i < 20} {incr i} {
            $rd get bigkey
        }
        for {set i 0} {$i < 5} {incr i} {
            $rd get bigkey
            $rd publish foo $msg
        }
        $rd flush

        wait_for_condition 100 50 {
            [obuf_client_field mixed omem-push] == [expr {5 * $push_len}]
        } else {
            fail "self published pushes were not counted: [obuf_client_field mixed omem-push]"
        }
        for {set i 0} {$i < 3} {incr i} {
            r publish foo $msg
        }
        assert_equal [expr {8 * $push_len}] [obuf_client_field mixed omem-push]
        assert_morethan [obuf_client_field mixed omem] 1000000

        for {set i 0} {$i < 20} {incr i} {
            assert_equal 1000000 [string length [$rd read]]
        }
        for {set i 0} {$i < 5} {incr i} {
            assert_equal 1000000 [string length [$rd read]]
            assert_equal 1 [$rd read]
            assert_equal [list message foo $msg] [$rd read]
        }
        for {set i 0} {$i < 3} {incr i} {
            assert_equal [list message foo $msg] [$rd read]
        }
        wait_for_condition 100 10 {
            [obuf_client_field mixed omem-push] == 0 &&
            [obuf_client_field mixed omem] == 0
        } else {
            fail "push bytes were not released after reading"
        }
        $rd close
        r del bigkey
    }

    test {RESP3 subscriber is disconnected by the pubsub hard limit on push bytes} {
        r config set client-output-buffer-limit {pubsub 100000 0 0}
        set before [s client_output_buffer_limit_disconnections]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname pushhard
        $rd read
        $rd subscribe foo
        $rd read

        set pushed 0
        while {[obuf_client_field pushhard omem-push] != -1} {
            r publish foo [string repeat bar 50]
            incr pushed
            assert_lessthan $pushed 1000000
        }
        assert_equal [expr {$before + 1}] [s client_output_buffer_limit_disconnections]
        assert_equal 1 [count_log_message 0 "name=pushhard .*output buffer limits (push)"]
        $rd close
    }

    test {RESP3 client tracking BCAST client is disconnected by the pubsub limit} {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 100000 0 0}
        set before [s client_output_buffer_limit_disconnections]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname cscbcast
        $rd read
        $rd client tracking on bcast
        $rd read

        set prefix [string repeat k 1000]
        set disconnected 0
        for {set i 0} {$i < 50000} {incr i} {
            r set $prefix$i 1
            if {$i % 500 == 0 && [obuf_client_field cscbcast omem-push] == -1} {
                set disconnected 1
                break
            }
        }
        assert_equal 1 $disconnected
        assert_equal [expr {$before + 1}] [s client_output_buffer_limit_disconnections]
        assert_equal 1 [count_log_message 0 "name=cscbcast .*output buffer limits (push)"]
        $rd close
        r flushdb
    }

    test {RESP3 push bytes are not counted against the normal limit} {
        r config set client-output-buffer-limit {normal 100000 0 0 pubsub 0 0 0}
        set before [s client_output_buffer_limit_disconnections]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname pushnotnormal
        $rd read
        $rd subscribe pushnotnormal
        $rd read

        set msg [string repeat x 100000]
        set sent 0
        while {[obuf_client_field pushnotnormal omem-push] <= 1000000} {
            assert_lessthan $sent 1000
            r publish pushnotnormal $msg
            incr sent
        }
        assert_morethan [obuf_client_field pushnotnormal omem] 1000000
        assert_equal $before [s client_output_buffer_limit_disconnections]
        $rd close
    }

    test {RESP3 subscriber replies are checked against the normal limit} {
        r flushdb
        r config set client-output-buffer-limit {normal 100000 0 0 pubsub 1mb 0 0}
        r set bigkey [string repeat x 1000000]
        set before [s client_output_buffer_limit_disconnections]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname repliesnormal
        $rd read
        $rd subscribe repliesnormal
        $rd read

        # The server may close the connection while we are still sending, which
        # is the expected outcome, so a write error here is not a failure.
        for {set i 0} {$i < 20} {incr i} {
            if {[catch {$rd get bigkey}]} break
        }
        catch {$rd flush}
        wait_for_condition 100 50 {
            [obuf_client_field repliesnormal omem] == -1
        } else {
            fail "client was not disconnected by the normal limit"
        }
        assert_equal [expr {$before + 1}] [s client_output_buffer_limit_disconnections]
        assert_equal 1 [count_log_message 0 "name=repliesnormal .*output buffer limits\\."]
        assert_equal 0 [count_log_message 0 "name=repliesnormal .*output buffer limits (push)"]
        $rd close
        r del bigkey
    }

    test {RESP3 pushes to a blocked client are counted and released} {
        r del mylist
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 1mb 0 0}
        r set bigkey [string repeat x 1000000]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname blocked
        $rd read
        $rd subscribe foo
        $rd read
        for {set i 0} {$i < 20} {incr i} {
            $rd get bigkey
        }
        $rd blmpop 0 1 mylist LEFT
        $rd flush
        wait_for_blocked_client
        for {set i 0} {$i < 3} {incr i} {
            r publish foo msg$i
        }
        assert_equal [expr {3 * 36}] [obuf_client_field blocked omem-push]
        r lpush mylist a
        for {set i 0} {$i < 20} {incr i} {
            assert_equal 1000000 [string length [$rd read]]
        }
        for {set i 0} {$i < 3} {incr i} {
            assert_equal [list message foo msg$i] [$rd read]
        }
        assert_equal {mylist a} [$rd read]
        wait_for_condition 100 10 {
            [obuf_client_field blocked omem-push] == 0
        } else {
            fail "push bytes of a blocked client were not released"
        }
        $rd close
        r del bigkey
    }

    test {RESP3 self publish inside MULTI is counted after EXEC} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 1mb 0 0}
        r set bigkey [string repeat x 1000000]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname multipub
        $rd read
        $rd subscribe foo
        $rd read
        for {set i 0} {$i < 20} {incr i} {
            $rd get bigkey
        }
        $rd multi
        $rd publish foo a
        $rd publish foo b
        $rd exec
        $rd flush
        wait_for_condition 100 50 {
            [obuf_client_field multipub omem-push] == [expr {2 * 33}]
        } else {
            fail "MULTI self publish was not counted: [obuf_client_field multipub omem-push]"
        }
        for {set i 0} {$i < 20} {incr i} {
            assert_equal 1000000 [string length [$rd read]]
        }
        assert_equal OK [$rd read]
        assert_equal QUEUED [$rd read]
        assert_equal QUEUED [$rd read]
        assert_equal {1 1} [$rd read]
        assert_equal {message foo a} [$rd read]
        assert_equal {message foo b} [$rd read]
        wait_for_condition 100 10 {
            [obuf_client_field multipub omem-push] == 0
        } else {
            fail "push bytes of MULTI self publish were not released"
        }
        $rd close
        r del bigkey
    }

    test {Push bytes queued before HELLO 2 are released} {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 1mb 0 0}
        r set bigkey [string repeat x 1000000]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname hello2
        $rd read
        $rd client tracking on bcast
        $rd read
        for {set i 0} {$i < 20} {incr i} {
            $rd get bigkey
        }
        $rd flush
        wait_for_condition 100 50 {
            [obuf_client_field hello2 tot-cmds] >= 24 &&
            [obuf_client_field hello2 omem] > 1000000
        } else {
            fail "replies did not back up"
        }
        r set k1 v1
        wait_for_condition 100 10 {
            [obuf_client_field hello2 omem-push] > 0
        } else {
            fail "invalidation was not counted"
        }
        $rd hello 2
        $rd flush
        for {set i 0} {$i < 20} {incr i} {
            assert_equal 1000000 [string length [$rd read]]
        }
        $rd read
        $rd read
        wait_for_condition 100 10 {
            [obuf_client_field hello2 omem-push] == 0
        } else {
            fail "push bytes queued before HELLO 2 were not released"
        }
        $rd close
        r flushdb
    }

    test {RESP3 subscriber is disconnected by the pubsub soft limit on push bytes} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 0 100000 1}
        set before [s client_output_buffer_limit_disconnections]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname pushsoft
        $rd read
        $rd subscribe pushsoft
        $rd read

        set start [clock milliseconds]
        set max_push 0
        set push 0
        while {$push != -1} {
            r publish pushsoft [string repeat x 1000]
            if {$push > $max_push} {set max_push $push}
            if {$push > 100000} {after 10}
            assert_lessthan [expr {[clock milliseconds] - $start}] 20000
            set push [obuf_client_field pushsoft omem-push]
        }
        assert_morethan $max_push 100000
        assert_equal [expr {$before + 1}] [s client_output_buffer_limit_disconnections]
        assert_equal 1 [count_log_message 0 "name=pushsoft .*output buffer limits (push)"]
        $rd close
    }

    test {RESP3 push soft limit timer is reset after the push backlog drains} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 0 100000 1}
        set before [s client_output_buffer_limit_disconnections]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname pushdrain
        $rd read
        $rd subscribe pushdrain
        $rd read

        set msg [string repeat x 200000]
        r publish pushdrain $msg
        assert_equal [list message pushdrain $msg] [$rd read]
        wait_for_condition 50 10 {
            [obuf_client_field pushdrain omem-push] == 0
        } else {
            fail "push backlog was not drained"
        }

        after 2000
        r publish pushdrain $msg
        assert_equal [list message pushdrain $msg] [$rd read]
        assert_equal 0 [obuf_client_field pushdrain omem-push]
        assert_equal $before [s client_output_buffer_limit_disconnections]
        $rd close
    }

    test {RESP3 push larger than the pubsub hard limit disconnects the client} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 100000 0 0}
        set before [s client_output_buffer_limit_disconnections]
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname pushbig
        $rd read
        $rd subscribe pushbig
        $rd read

        r publish pushbig [string repeat x 200000]
        wait_for_condition 100 10 {
            [obuf_client_field pushbig omem-push] == -1
        } else {
            fail "client was not disconnected by a push larger than the hard limit"
        }
        assert_equal [expr {$before + 1}] [s client_output_buffer_limit_disconnections]
        assert_equal 1 [count_log_message 0 "name=pushbig .*output buffer limits (push)"]
        $rd close
    }

    test {RESP3 omem-push keeps counting a partly written push until it is released} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 0 0 0}
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname pushpartial
        $rd read
        $rd subscribe foo
        $rd read

        set base [obuf_client_field pushpartial tot-net-out]
        set n 32000000
        set total [expr {4 + 13 + 9 + [string length "\$$n\r\n"] + $n + 2}]
        r publish foo [string repeat x $n]
        wait_for_condition 100 10 {
            [obuf_client_field pushpartial tot-net-out] > $base + 16384
        } else {
            fail "the push was not partly written"
        }
        set c [lsearch -inline [split [r client list] "\r\n"] *name=pushpartial*]
        assert {[regexp { tot-net-out=([0-9]+)} $c - out]}
        assert {[regexp { omem-push=([0-9]+)} $c - push]}
        # Push bytes are released only when the buffer or reply node holding
        # them is fully written (same as the normal accounting), so the sent
        # part of the big node is still counted. Only the part that was in
        # c->buf (up to 16KB) may have been released.
        assert {$push <= $total && $push >= $total - 32768}

        assert_equal $n [string length [lindex [$rd read] 2]]
        wait_for_condition 100 10 {
            [obuf_client_field pushpartial omem-push] == 0
        } else {
            fail "push bytes were not released after reading"
        }
        $rd close
    }

    test {Push bytes counted in RESP2 are released after RESET and HELLO 3} {
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 0 0 0}
        set rd [redis_deferring_client]
        $rd client setname resetpush
        $rd read
        $rd subscribe foo
        $rd read

        set msg [string repeat x 8000000]
        for {set i 0} {$i < 3} {incr i} {
            r publish foo $msg
        }
        assert_morethan [obuf_client_field resetpush omem-push] 0
        $rd reset
        $rd hello 3
        $rd client setname resetpush
        $rd flush
        for {set i 0} {$i < 3} {incr i} {
            assert_equal [list message foo $msg] [$rd read]
        }
        assert_equal RESET [$rd read]
        $rd read
        assert_equal OK [$rd read]
        wait_for_condition 100 10 {
            [obuf_client_field resetpush omem-push] == 0
        } else {
            fail "push bytes counted in RESP2 were not released"
        }
        assert_equal 3 [obuf_client_field resetpush resp]
        $rd close
    }

    test {RESP3 deferred length replies mixed with pushes release all push bytes} {
        r flushdb
        r config set client-output-buffer-limit {normal 0 0 0 pubsub 0 0 0}
        for {set i 0} {$i < 100} {incr i} {
            r set key$i [string repeat v 100]
        }
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd client setname mixdefer
        $rd read
        $rd subscribe foo
        $rd read

        for {set i 0} {$i < 50} {incr i} {
            $rd publish foo a$i
            $rd keys *
            $rd publish foo b$i
            r publish foo c$i
        }
        $rd flush
        set messages 0
        set keys_replies 0
        set ints 0
        while {$messages < 150 || $keys_replies < 50 || $ints < 100} {
            set reply [$rd read]
            if {[lindex $reply 0] eq "message"} {
                incr messages
            } elseif {[llength $reply] == 100} {
                incr keys_replies
            } else {
                assert_equal 1 $reply
                incr ints
            }
        }
        wait_for_condition 100 10 {
            [obuf_client_field mixdefer omem-push] == 0
        } else {
            fail "push bytes were not released"
        }
        $rd close
        r flushdb
    }
}
