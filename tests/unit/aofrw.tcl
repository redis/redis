# This unit has the potential to create huge .reqres files, causing log-req-res-validator.py to run for a very long time...
# Since this unit doesn't do anything worth validating, reply_schema-wise, we decided to skip it
start_server {tags {"aofrw external:skip logreqres:skip"} overrides {save {}}} {
    # Enable the AOF
    r config set appendonly yes
    r config set auto-aof-rewrite-percentage 0 ; # Disable auto-rewrite.
    waitForBgrewriteaof r

    foreach rdbpre {yes no} {
        r config set aof-use-rdb-preamble $rdbpre
        test "AOF rewrite during write load: RDB preamble=$rdbpre" {
            # Start a write load for 10 seconds
            set master [srv 0 client]
            set master_host [srv 0 host]
            set master_port [srv 0 port]
            set load_handle0 [start_write_load $master_host $master_port 10]
            set load_handle1 [start_write_load $master_host $master_port 10]
            set load_handle2 [start_write_load $master_host $master_port 10]
            set load_handle3 [start_write_load $master_host $master_port 10]
            set load_handle4 [start_write_load $master_host $master_port 10]

            # Make sure the instance is really receiving data
            wait_for_condition 50 100 {
                [r dbsize] > 0
            } else {
                fail "No write load detected."
            }

            # After 3 seconds, start a rewrite, while the write load is still
            # active.
            after 3000
            r bgrewriteaof
            waitForBgrewriteaof r

            # Let it run a bit more so that we'll append some data to the new
            # AOF.
            after 1000

            # Stop the processes generating the load if they are still active
            stop_write_load $load_handle0
            stop_write_load $load_handle1
            stop_write_load $load_handle2
            stop_write_load $load_handle3
            stop_write_load $load_handle4

            # Make sure no more commands processed, before taking debug digest
            wait_load_handlers_disconnected

            # Get the data set digest
            set d1 [debug_digest]

            # Load the AOF
            r debug loadaof
            set d2 [debug_digest]

            # Make sure they are the same
            assert {$d1 eq $d2}
        }
    }
}

start_server {tags {"aofrw external:skip debug_defrag:skip"} overrides {aof-use-rdb-preamble no}} {
    test {Turning off AOF kills the background writing child if any} {
        r config set appendonly yes
        waitForBgrewriteaof r

        # start a slow AOFRW
        r set k v
        r config set rdb-key-save-delay 10000000
        r bgrewriteaof

        # disable AOF and wait for the child to be killed
        r config set appendonly no
        wait_for_condition 50 100 {
            [string match {*Killing*AOF*child*} [exec tail -5 < [srv 0 stdout]]]
        } else {
            fail "Can't find 'Killing AOF child' into recent logs"
        }
        r config set rdb-key-save-delay 0
    }

    foreach d {string int} {
        foreach e {listpack quicklist} {
            test "AOF rewrite of list with $e encoding, $d data" {
                r flushall
                if {$e eq {listpack}} {
                    r config set list-max-listpack-size -2
                    set len 10
                } else {
                    r config set list-max-listpack-size 10
                    set len 1000
                }
                for {set j 0} {$j < $len} {incr j} {
                    if {$d eq {string}} {
                        set data [randstring 0 16 alpha]
                    } else {
                        set data [randomInt 4000000000]
                    }
                    r lpush key $data
                }
                assert_equal [r object encoding key] $e
                set d1 [debug_digest]
                r bgrewriteaof
                waitForBgrewriteaof r
                r debug loadaof
                set d2 [debug_digest]
                if {$d1 ne $d2} {
                    error "assertion:$d1 is not equal to $d2"
                }
            }
        }
    }

    foreach d {string int} {
        foreach e {intset hashtable} {
            test "AOF rewrite of set with $e encoding, $d data" {
                r flushall
                if {$e eq {intset}} {set len 10} else {set len 1000}
                for {set j 0} {$j < $len} {incr j} {
                    if {$d eq {string}} {
                        set data [randstring 0 16 alpha]
                    } else {
                        set data [randomInt 4000000000]
                    }
                    r sadd key $data
                }
                if {$d ne {string}} {
                    assert_equal [r object encoding key] $e
                }
                set d1 [debug_digest]
                r bgrewriteaof
                waitForBgrewriteaof r
                r debug loadaof
                set d2 [debug_digest]
                if {$d1 ne $d2} {
                    error "assertion:$d1 is not equal to $d2"
                }
            }
        }
    }

    foreach d {string int} {
        foreach e {hashpack listpack hashtable} {
            test "AOF rewrite of hash with $e encoding, $d data" {
                r flushall
                r config set hash-hashpack-encoding [expr {$e eq "listpack" ? "no" : "yes"}]
                if {$e ne {hashtable}} {set len 10} else {set len 1000}
                for {set j 0} {$j < $len} {incr j} {
                    if {$d eq {string}} {
                        set data [randstring 0 16 alpha]
                    } else {
                        set data [randomInt 4000000000]
                    }
                    r hset key $data $data
                }
                # The key keeps its encoding, so the config goes back before
                # anything below can fail and leave it off for later tests.
                r config set hash-hashpack-encoding yes
                assert_equal [r object encoding key] $e
                set d1 [debug_digest]
                r bgrewriteaof
                waitForBgrewriteaof r
                r debug loadaof
                set d2 [debug_digest]
                if {$d1 ne $d2} {
                    error "assertion:$d1 is not equal to $d2"
                }
            }
        }
    }

    foreach d {string int} {
        foreach e {listpack btree} {
            test "AOF rewrite of zset with $e encoding, $d data" {
                r flushall
                if {$e eq {listpack}} {set len 10} else {set len 1000}
                for {set j 0} {$j < $len} {incr j} {
                    if {$d eq {string}} {
                        set data [randstring 0 16 alpha]
                    } else {
                        set data [randomInt 4000000000]
                    }
                    r zadd key [expr rand()] $data
                }
                assert_equal [r object encoding key] $e
                set d1 [debug_digest]
                r bgrewriteaof
                waitForBgrewriteaof r
                r debug loadaof
                set d2 [debug_digest]
                if {$d1 ne $d2} {
                    error "assertion:$d1 is not equal to $d2"
                }
            }
        }
    }

    test {AOF rewrite of zset with external members} {
        r flushall
        set members {}
        for {set j 0} {$j < 600} {incr j} {
            set len [lindex {319 320 321 4096} [expr {$j % 4}]]
            set prefix [format "%04d:" $j]
            set member "$prefix[string repeat x [expr {$len-[string length $prefix]}]]"
            lappend members $member
            r zadd key $j $member
        }
        assert_encoding btree key
        set expected [r zrange key 0 -1 withscores]

        r bgrewriteaof
        waitForBgrewriteaof r
        r debug loadaof

        assert_encoding btree key
        assert_equal $expected [r zrange key 0 -1 withscores]
        assert_equal 599 [r zscore key [lindex $members 599]]
    }

    test "AOF rewrite functions" {
        r flushall
        r FUNCTION LOAD {#!lua name=test
            redis.register_function('test', function() return 1 end)
        }
        r bgrewriteaof
        waitForBgrewriteaof r
        r function flush
        r debug loadaof
        assert_equal [r fcall test 0] 1
        r FUNCTION LIST
    } {{library_name test engine LUA functions {{name test description {} flags {}}}}}

    # Array AOF rewrite tests
    test "AOF rewrite of array with mixed value types" {
        r flushall
        # Create array with various value types
        r arset myarray 0 12345           ;# int
        r arset myarray 1 "hello"         ;# small string
        r arset myarray 2 3.14159         ;# float
        r arset myarray 100 [string repeat x 50]  ;# large string
        r arset myarray 10000 "sparse"    ;# sparse index
        set d1 [debug_digest]
        r bgrewriteaof
        waitForBgrewriteaof r
        r debug loadaof
        set d2 [debug_digest]
        if {$d1 ne $d2} {
            error "assertion:$d1 is not equal to $d2"
        }
    }

    test "AOF rewrite of array with insert_idx (circular buffer)" {
        r flushall
        # Create circular buffer using ARRING
        for {set i 0} {$i < 25} {incr i} {
            r arring myarray 10 "v$i"
        }
        # insert_idx should be 4 ((25-1) % 10 = 4)
        set next_before [r arnext myarray]
        set d1 [debug_digest]

        r bgrewriteaof
        waitForBgrewriteaof r
        r debug loadaof

        set d2 [debug_digest]
        if {$d1 ne $d2} {
            error "assertion:$d1 is not equal to $d2"
        }
        # Verify insert_idx preserved
        assert_equal $next_before [r arnext myarray]

        # Continue inserting - should continue from correct position
        set new_idx [r arring myarray 10 "after_aof"]
        assert_equal $next_before $new_idx
    }

    test "AOF rewrite of array spanning multiple slices" {
        r flushall
        # Create array across multiple slices (slice_size = 4096)
        for {set slice 0} {$slice < 5} {incr slice} {
            set base [expr {$slice * 4096}]
            for {set i 0} {$i < 20} {incr i} {
                r arset myarray [expr {$base + $i * 100}] "s${slice}_v$i"
            }
        }
        set d1 [debug_digest]
        r bgrewriteaof
        waitForBgrewriteaof r
        r debug loadaof
        set d2 [debug_digest]
        if {$d1 ne $d2} {
            error "assertion:$d1 is not equal to $d2"
        }
    }

    test {BGREWRITEAOF is delayed if BGSAVE is in progress} {
        r flushall
        r set k v
        r config set rdb-key-save-delay 10000000
        r bgsave
        assert_match {*scheduled*} [r bgrewriteaof]
        assert_equal [s aof_rewrite_scheduled] 1
        r config set rdb-key-save-delay 0
        catch {exec kill -9 [get_child_pid 0]}
        while {[s aof_rewrite_scheduled] eq 1 || [s aof_rewrite_in_progress] eq 1} {
            after 100
        }
    }

    test {Turning off AOF before postponed initial rewrite does not close an unopened fd} {
        # Keep a BGSAVE child running so enabling AOF postpones its initial
        # rewrite before an AOF file descriptor has been opened.
        r config set appendonly no
        r set k v
        r config set rdb-key-save-delay 10000000
        r bgsave
        assert_equal 1 [s rdb_bgsave_in_progress]

        r config set appendonly yes
        assert_equal 1 [s aof_rewrite_scheduled]
        assert_equal 0 [s aof_rewrite_in_progress]

        # This calls stopAppendOnly() while aof_fd is still -1.
        r config set appendonly no
        assert_equal 0 [s aof_enabled]
        assert_equal PONG [r ping]

        # Restore the delay and clean up the BGSAVE child created by this test.
        r config set rdb-key-save-delay 0
        catch {exec kill -9 [get_child_pid 0]}

        # Restore the AOF state expected by the following tests and wait for
        # its initial rewrite to finish before starting another child process.
        r config set appendonly yes
        waitForBgrewriteaof r
    }

    test {BGREWRITEAOF is refused if already in progress} {
        r config set aof-use-rdb-preamble yes
        r config set rdb-key-save-delay 10000000
        catch {
            r bgrewriteaof
            r bgrewriteaof
        } e
        assert_match {*ERR*already*} $e
        r config set rdb-key-save-delay 0
        catch {exec kill -9 [get_child_pid 0]}
    }
}
