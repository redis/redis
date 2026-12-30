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
}

# In their own server: these tests reason about used_memory_peak, which is never
# reset, so they must not run after tests that push memory up.
start_server {tags {"obuf-limits external:skip logreqres:skip"}} {
    foreach {kind subcmd pubcmd} {channel subscribe publish
                                   pattern psubscribe publish
                                   shard ssubscribe spublish} {
        test "Pub/Sub message over the hard limit is not buffered ($kind subscribers)" {
            r config set client-output-buffer-limit {pubsub 100000 0 0}
            set num_subscribers 20
            set rds {}
            for {set i 0} {$i < $num_subscribers} {incr i} {
                set rd [redis_deferring_client]
                $rd $subcmd foo
                assert_equal "$subcmd foo 1" [$rd read]
                lappend rds $rd
            }
            r config resetstat

            # One message over the hard limit. No subscriber may receive it,
            # so it must not be copied into any subscriber's output buffer.
            set msglen 1000000
            set used_before [s used_memory]
            assert_equal $num_subscribers [r $pubcmd foo [string repeat x $msglen]]

            # Every subscriber is disconnected for overcoming the limit...
            wait_for_condition 50 100 {
                [s client_output_buffer_limit_disconnections] == $num_subscribers &&
                [s pubsub_clients] == 0
            } else {
                fail "subscribers over the output buffer limit were not disconnected"
            }
            foreach rd $rds {
                catch {$rd read} e
                assert_match "*I/O error*" $e
                $rd close
            }

            # ...and memory never grew by one copy per subscriber.
            set peak_growth [expr {[s used_memory_peak] - $used_before}]
            assert_lessthan $peak_growth [expr {$num_subscribers * $msglen / 2}]
        }
    }

    test "Pub/Sub message under the hard limit is still delivered" {
        r config set client-output-buffer-limit {pubsub 100000 0 0}
        set rd [redis_deferring_client]
        $rd subscribe foo
        assert_equal "subscribe foo 1" [$rd read]
        set msg [string repeat x 50000]
        assert_equal 1 [r publish foo $msg]
        assert_equal [list message foo $msg] [$rd read]
        $rd close
    }

    test "Pub/Sub limit check counts only what grows the output buffer" {
        # Bytes that fit in the subscriber's static buffer, or in the spare
        # room of its last reply block, don't grow what the limit is measured
        # on. Only the block that really gets allocated may count, or a
        # subscriber whose output never reaches the limit gets closed.
        #
        # Three rounds, each a MULTI so nothing is written to the socket in
        # between. Round 1 measures the state a first message leaves behind:
        # a full static buffer (pinned at its size: no resizing) and a reply
        # block that is mostly spare room. Round 2 adds a second message
        # sized from that state, with the limit far away, to measure what the
        # two really cost. Round 3 repeats it under a limit between that cost
        # and what counting the whole second message on top of the first
        # would give.
        r config set client-output-buffer-limit {pubsub 10000000 0 0}
        r debug replybuffer resizing 0
        set rd [redis_deferring_client]
        $rd client setname tailsub
        assert_equal OK [$rd read]
        $rd subscribe foo
        assert_equal "subscribe foo 1" [$rd read]

        # Wire size of a "message foo <payload>" push.
        proc push_wire_len {len} { expr {4 + 13 + 9 + 1 + [string length $len] + 2 + $len + 2} }
        proc tailsub_info {clients} {
            set line [lsearch -inline [split $clients "\r\n"] *name=tailsub*]
            assert {$line ne ""}
            assert {[regexp {flags=(\S+) .*obl=([0-9]+) oll=([0-9]+) omem=([0-9]+)} $line - flags obl oll omem]}
            list $flags $obl $oll $omem
        }
        # Publish the messages in one MULTI and return tailsub's CLIENT LIST
        # fields as they are right after, before anything is written out.
        proc publish_and_list {msgs} {
            r multi
            foreach m $msgs { r publish foo $m }
            r client list
            tailsub_info [lindex [r exec] [llength $msgs]]
        }

        # Round 1: a message a little larger than the static buffer, so that
        # the block it spills into is almost all spare room.
        set first [string repeat x 16500]
        lassign [publish_and_list [list $first]] flags obl oll omem1
        assert_equal [list message foo $first] [$rd read]
        assert_equal 1 $oll
        # obl is the filled static buffer; the rest went to one block of
        # (omem1 - overhead) bytes, the overhead being the block's list node
        # and header: 48 bytes on 64-bit builds. (On 32-bit it is 24, which
        # only makes the second message below 24 bytes shorter: harmless.)
        set spilled1 [expr {[push_wire_len 16500] - $obl}]
        set spare1 [expr {($omem1 - 48) - $spilled1}]
        assert_morethan $spare1 12000

        # The second message fills that spare room and spills 40000 bytes
        # more, into one new block.
        set second_len [expr {$spare1 + 40000 - ([push_wire_len 0] - 1)}]
        set second [string repeat y $second_len]

        # Round 2: what the two messages really cost, limit far away.
        lassign [publish_and_list [list $first $second]] flags obl oll omem2
        assert_equal [list message foo $first] [$rd read]
        assert_equal [list message foo $second] [$rd read]
        assert_equal 2 $oll

        # Round 3: a limit above that cost (so it includes however the
        # allocator rounded the new block) and below the whole second
        # message counted on top of the first.
        set limit [expr {$omem2 + 1000}]
        assert_morethan_equal [expr {$omem1 + 48 + [push_wire_len $second_len]}] $limit
        r config set client-output-buffer-limit "pubsub $limit 0 0"
        lassign [publish_and_list [list $first $second]] flags obl oll omem3
        r debug replybuffer resizing 1
        assert_no_match {*A*} $flags
        assert_equal $omem2 $omem3
        assert_lessthan $omem3 $limit

        # Delivered, in order, to a still connected client.
        assert_equal [list message foo $first] [$rd read]
        assert_equal [list message foo $second] [$rd read]
        assert_equal 1 [s pubsub_clients]
        $rd close
    }

    # The allocator may give a reply block more than was asked for, and the
    # limit is measured on what it gave. The check before allocating has to
    # count the block the same way, or a message whose block only reaches the
    # limit once rounded up is copied first and the client closed after.
    # Needs an allocator whose rounding zmalloc can predict: with another one
    # the block is counted at its requested size and there is nothing to test.
    if {[string match {*jemalloc*} [s mem_allocator]]} {
    test "Pub/Sub message whose block rounds up to the hard limit is not buffered" {
        r config set client-output-buffer-limit {pubsub 10000000 0 0}
        r debug replybuffer resizing 0

        # Round 1: measure what one message costs a subscriber once buffered,
        # with the limit far away. 100000 bytes: what spills past the static
        # buffer is a request jemalloc rounds up by kilobytes.
        set rd [redis_deferring_client]
        $rd client setname tailsub
        assert_equal OK [$rd read]
        $rd subscribe foo
        assert_equal "subscribe foo 1" [$rd read]
        set msg [string repeat r 100000]
        lassign [publish_and_list [list $msg]] flags obl oll omem
        assert_equal [list message foo $msg] [$rd read]
        assert_equal 1 $oll
        # The block was asked for the bytes past the static buffer; what the
        # client is charged for it is more than that, plus the block's list
        # node and header (48 bytes on 64-bit builds). So a check that only
        # counted the request would pass a limit of 'omem', while the check
        # after buffering closes the client at it.
        set spilled [expr {[push_wire_len 100000] - $obl}]
        assert_lessthan [expr {$spilled + 48}] $omem
        $rd close
        wait_for_condition 50 100 {[s pubsub_clients] == 0} else {
            fail "subscriber did not go away"
        }

        # Round 2: the same message under that limit must be refused before
        # it is copied: the close is logged by the check before allocating,
        # naming a block as large as round 1 measured.
        r config set client-output-buffer-limit "pubsub $omem 0 0"
        set rd [redis_deferring_client]
        $rd subscribe foo
        assert_equal "subscribe foo 1" [$rd read]
        set loglines [count_log_lines 0]
        set disconnections [s client_output_buffer_limit_disconnections]
        r publish foo $msg
        set line [lindex [wait_for_log_messages 0 {"*reply block would reach the hard limit*"} $loglines 100 10] 0]
        assert {[regexp {a ([0-9]+)-byte reply block} $line - block_size]}
        assert_morethan $block_size $spilled
        assert_equal [expr {$disconnections + 1}] [s client_output_buffer_limit_disconnections]
        wait_for_condition 50 100 {[s pubsub_clients] == 0} else {
            fail "subscriber over the rounded limit was not disconnected"
        }
        r debug replybuffer resizing 1
        $rd close
    }
    }

    test "Pub/Sub messages a client publishes to itself are still delivered and limited" {
        # A push to the client executing the command is held back in
        # server.pending_push_messages until the command's reply is out, and
        # a second push may share a block with the first. Those blocks are
        # not what the check before allocating looks at, so this client is
        # limited by the check after buffering, like before.
        r config set client-output-buffer-limit {pubsub 200000 0 0}
        set rd [redis_deferring_client]
        $rd hello 3
        $rd read
        $rd subscribe foo
        assert_equal "subscribe foo 1" [$rd read]
        $rd psubscribe f*
        assert_equal "psubscribe f* 2" [$rd read]

        # Two publishes, four pushes of ~23 KB each: well under the limit
        # together, so all of them must arrive and the client must stay.
        set msg [string repeat z 23000]
        $rd multi
        assert_equal OK [$rd read]
        $rd publish foo $msg
        assert_equal QUEUED [$rd read]
        $rd publish foo $msg
        assert_equal QUEUED [$rd read]
        $rd exec
        assert_equal {2 2} [$rd read]
        for {set i 0} {$i < 2} {incr i} {
            assert_equal [list message foo $msg] [$rd read]
            assert_equal [list pmessage f* foo $msg] [$rd read]
        }
        assert_equal 1 [s pubsub_clients]

        # One more publish that does take it over the limit closes it. The
        # limit sits below the raw bytes of its two pushes (~46 KB), so the
        # outcome doesn't depend on how the allocator rounds reply blocks.
        r config set client-output-buffer-limit {pubsub 40000 0 0}
        $rd publish foo $msg
        catch {$rd read} e
        wait_for_condition 50 100 {[s pubsub_clients] == 0} else {
            fail "self-publishing client over the limit was not disconnected"
        }
        $rd close
    }
}
