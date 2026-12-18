#
# Copyright (c) 2009-Present, Redis Ltd.
# All rights reserved.
#
# Copyright (c) 2024-present, Valkey contributors.
# All rights reserved.
#
# Licensed under your choice of (a) the Redis Source Available License 2.0
# (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
# GNU Affero General Public License v3 (AGPLv3).
#
# Portions of this file are available under BSD3 terms; see REDISCONTRIBUTIONS for more information.
#

proc test_memory_efficiency {range} {
    r flushall
    set rd [redis_deferring_client]
    set base_mem [s used_memory]
    set written 0
    for {set j 0} {$j < 10000} {incr j} {
        set key key:$j
        set val [string repeat A [expr {int(rand()*$range)}]]
        $rd set $key $val
        incr written [string length $key]
        incr written [string length $val]
        incr written 2 ;# A separator is the minimum to store key-value data.
        
        if {($j + 1) % 500 == 0} {
            for {set i 0} {$i < 500} {incr i} {
                $rd read ; # Discard replies
            }
        }
    }

    set current_mem [s used_memory]
    set used [expr {$current_mem-$base_mem}]
    set efficiency [expr {double($written)/$used}]
    return $efficiency
}

start_server {tags {"memefficiency external:skip"}} {
    foreach {size_range expected_min_efficiency} {
        32    0.15
        64    0.25
        128   0.35
        1024  0.75
        16384 0.82
    } {
        test "Memory efficiency with values in range $size_range" {
            set efficiency [test_memory_efficiency $size_range]
            assert {$efficiency >= $expected_min_efficiency}
        }
    }
}

test "Active defrag handles equal fragmentation thresholds" {
    start_server {tags {"defrag"} overrides {save ""}} {
        r config set hz 100
        r config set activedefrag no
        r config set active-defrag-ignore-bytes 1
        r config set active-defrag-threshold-lower 1 active-defrag-threshold-upper 1

        # Leave allocated regions between freed regions so jemalloc reports
        # fragmentation while retaining keys for active defrag to scan.
        populate 1000 defrag-test-key 1024
        for {set j 0} {$j < 1000} {incr j 2} {
            r del defrag-test-key$j
        }

        # DEBUG_DEFRAG=force reports 99% fragmentation and SIZE_MAX
        # fragmented bytes, guaranteeing that computeDefragCycles() handles
        # the equal thresholds without reaching the interpolation.
        catch {r config set activedefrag yes}

        # The final PING verifies that the server stayed alive.
        if {[r config get activedefrag] eq "activedefrag yes"} {
            wait_for_condition 50 100 {
                [s active_defrag_key_hits] + [s active_defrag_key_misses] > 0
            } else {
                fail "defrag not started."
            }
        }
        assert_equal PONG [r ping]
    }
} {} {defrag external:skip tsan:skip standalone}

if {$::debug_defrag} {
    start_server {tags {"defrag bitmap bitmap-roaring needs:debug external:skip cluster:skip"} overrides {save ""}} {
        test {forced active defrag relocates Roaring BITSET storage with known and unknown allocation sizes} {
            r flushdb
            set old_bitmap_default_roaring [config_get_set bitmap-default-roaring no]
            set old_activedefrag [config_get_set activedefrag no]
            wait_for_condition 500 10 {
                [s active_defrag_running] eq 0
            } else {
                fail "bitmap defrag did not stop"
            }
            r config resetstat

            # Alternating bits exceed ARRAY capacity and cannot be compressed
            # usefully as runs, forcing a BITSET container with an independently
            # aligned words allocation.
            set dense [string repeat [binary format H* aa] 8192]
            r set bitmap:defrag:dense $dense
            convert_string_bitmap_to_roaring r bitmap:defrag:dense
            r set bitmap:defrag:lazy $dense
            convert_string_bitmap_to_roaring r bitmap:defrag:lazy
            assert_equal bitmap [r type bitmap:defrag:dense]
            assert_equal 32768 [r bitcount bitmap:defrag:dense]
            assert_morethan [r memory usage bitmap:defrag:dense] 8192
            # Leave this object's allocation cache unmaterialized until after
            # defrag to cover relocation of an unknown cached size.
            assert_equal bitmap [r type bitmap:defrag:lazy]
            assert_equal 32768 [r bitcount bitmap:defrag:lazy]

            set old_hz [config_get_set hz 100]
            set old_threshold [config_get_set active-defrag-threshold-lower 1]
            set old_cycle_min [config_get_set active-defrag-cycle-min 65]
            set old_cycle_max [config_get_set active-defrag-cycle-max 75]
            set old_ignore_bytes [config_get_set active-defrag-ignore-bytes 1]
            r config set activedefrag yes

            # DEBUG_DEFRAG=force moves every eligible allocation, so two key
            # hits prove both BITSET-backed fixtures and their cache states
            # were exercised without depending on jemalloc fragmentation.
            wait_for_condition 500 10 {
                [s active_defrag_key_hits] >= 2
            } else {
                puts [r info memory]
                puts [r info stats]
                fail "forced defrag did not relocate both dense bitmaps"
            }

            r config set activedefrag no
            wait_for_condition 500 10 {
                [s active_defrag_running] eq 0
            } else {
                fail "bitmap defrag did not stop"
            }
            r config set hz $old_hz
            r config set active-defrag-threshold-lower $old_threshold
            # Lower min first so restoring an old max below the test's min
            # cannot transiently violate the min <= max constraint.
            r config set active-defrag-cycle-min 1
            r config set active-defrag-cycle-max $old_cycle_max
            r config set active-defrag-cycle-min $old_cycle_min
            r config set active-defrag-ignore-bytes $old_ignore_bytes
            assert_equal bitmap [r type bitmap:defrag:dense]
            assert_equal 32768 [r bitcount bitmap:defrag:dense]
            assert_equal $dense [r debug bitmap-raw bitmap:defrag:dense]
            assert_morethan [r memory usage bitmap:defrag:lazy] 8192
            assert_equal 32768 [r bitcount bitmap:defrag:lazy]
            assert_equal $dense [r debug bitmap-raw bitmap:defrag:lazy]
            assert_equal 2 [r del bitmap:defrag:dense bitmap:defrag:lazy]
            r config set bitmap-default-roaring $old_bitmap_default_roaring
            assert_equal OK [r config set activedefrag $old_activedefrag]
        } {} {needs:config-resetstat}

        test {forced active defrag walks a large Roaring bitmap incrementally} {
            r flushall
            set old_bitmap_default_roaring [config_get_set bitmap-default-roaring yes]
            set old_activedefrag [config_get_set activedefrag no]
            wait_for_condition 500 10 {
                [s active_defrag_running] eq 0
            } else {
                fail "bitmap defrag did not stop"
            }
            r config resetstat

            # One set bit per 2^16-bit chunk makes one sparse ARRAY container
            # per chunk. More containers than active-defrag-max-scan-fields
            # send the key to defragLater(), and more than two batches of 128
            # make bitroarDefragIncremental() resume its cursor in every walk.
            set containers 300
            for {set j 0} {$j < $containers} {incr j} {
                r setbit bitmap:defrag:sparse [expr {$j * 65536 + $j % 97}] 1
            }
            assert_equal bitmap-roaring [r object encoding bitmap:defrag:sparse]
            set digest [debug_digest_value bitmap:defrag:sparse]
            set old_max_scan_fields [config_get_set active-defrag-max-scan-fields 100]
            # With jemalloc, serverCron's cached allocator stats rather than the
            # forced 99% decide whether a cycle starts, so start on any
            # fragmentation.
            set old_threshold [config_get_set active-defrag-threshold-lower 0]
            set old_ignore_bytes [config_get_set active-defrag-ignore-bytes 1]

            set cycles [run_complete_defrag_cycles]
            assert_morethan $cycles 0
            # DEBUG_DEFRAG=force moves every allocation, so each walk step is a
            # key hit: the main scan that queues the key, then one defragLater()
            # step per batch of up to 128 containers. Every walk also moves
            # each container and its value array.
            set batches [expr {($containers + 127) / 128}]
            assert_equal 0 [s active_defrag_key_misses]
            assert_equal [expr {$cycles * (1 + $batches)}] [s active_defrag_key_hits]
            assert_morethan_equal [s active_defrag_hits] [expr {$cycles * 2 * $containers}]

            r config set active-defrag-max-scan-fields $old_max_scan_fields
            r config set active-defrag-threshold-lower $old_threshold
            r config set active-defrag-ignore-bytes $old_ignore_bytes
            assert_equal $containers [r bitcount bitmap:defrag:sparse]
            assert_equal $digest [debug_digest_value bitmap:defrag:sparse]
            assert_equal 1 [r del bitmap:defrag:sparse]
            r config set bitmap-default-roaring $old_bitmap_default_roaring
            assert_equal OK [r config set activedefrag $old_activedefrag]
        } {} {needs:config-resetstat}
    }
}

run_solo {defrag} {
    proc wait_for_defrag_stop {maxtries delay {expect_frag 0}} {
        wait_for_condition $maxtries $delay {
            [s active_defrag_running] eq 0 && ($expect_frag == 0 || [s allocator_frag_ratio] <= $expect_frag)
        } else {
            after 120 ;# serverCron only updates the info once in 100ms
            puts [r info memory]
            puts [r info stats]
            puts [r memory malloc-stats]
            if {$expect_frag != 0} {
                fail "defrag didn't stop or failed to achieve expected frag ratio ([s allocator_frag_ratio] > $expect_frag)"
            } else {
                fail "defrag didn't stop."
            }
        }
    }

    proc discard_replies_every {rd count frequency discard_num} {
        if {$count % $frequency == 0} {
            for {set k 0} {$k < $discard_num} {incr k} {
                $rd read ; # Discard replies
            }
        }
    }

    proc test_active_defrag {type} {

    # note: Disabling lookahead because it changes the number and order of allocations which interferes with defrag and causes tests to fail
    r config set lookahead 1

    if {[string match {*jemalloc*} [s mem_allocator]] && [r debug mallctl arenas.page] <= 8192} {
        test "Active defrag main dictionary: $type" {
            r config set hz 100
            r config set activedefrag no
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 2mb
            r config set maxmemory 100mb
            r config set maxmemory-policy allkeys-lru

            populate 700000 asdf1 150
            populate 100 asdf1 150 0 false 1000
            populate 170000 asdf2 300
            populate 100 asdf2 300 0 false 1000

            assert {[scan [regexp -inline {expires\=([\d]*)} [r info keyspace]] expires=%d] > 0}
            after 120 ;# serverCron only updates the info once in 100ms
            set frag [s allocator_frag_ratio]
            if {$::verbose} {
                puts "frag $frag"
            }
            assert {$frag >= 1.4}

            r config set latency-monitor-threshold 5
            r latency reset
            r config set maxmemory 110mb ;# prevent further eviction (not to fail the digest test)
            set digest [debug_digest]
            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
                # Wait for the active defrag to start working (decision once a
                # second).
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # This test usually runs for a while, during this interval, we test the range.
                assert_range [s active_defrag_running] 65 75
                r config set active-defrag-cycle-min 1
                r config set active-defrag-cycle-max 1
                after 120 ;# serverCron only updates the info once in 100ms
                assert_range [s active_defrag_running] 1 1
                r config set active-defrag-cycle-min 65
                r config set active-defrag-cycle-max 75

                # Wait for the active defrag to stop working.
                wait_for_defrag_stop 2000 100 1.1

                # Test the fragmentation is lower.
                after 120 ;# serverCron only updates the info once in 100ms
                set frag [s allocator_frag_ratio]
                set max_latency 0
                foreach event [r latency latest] {
                    lassign $event eventname time latency max
                    if {$eventname == "active-defrag-cycle"} {
                        set max_latency $max
                    }
                }
                if {$::verbose} {
                    puts "frag $frag"
                    set misses [s active_defrag_misses]
                    set hits [s active_defrag_hits]
                    puts "hits: $hits"
                    puts "misses: $misses"
                    puts "max latency $max_latency"
                    puts [r latency latest]
                    puts [r latency history active-defrag-cycle]
                }
                # due to high fragmentation, 100hz, and active-defrag-cycle-max set to 75,
                # we expect max latency to be not much higher than 7.5ms but due to rare slowness threshold is set higher
                if {!$::no_latency} {
                    assert {$max_latency <= 30}
                }
            }
            # verify the data isn't corrupted or changed
            set newdigest [debug_digest]
            assert {$digest eq $newdigest}
            r save ;# saving an rdb iterates over all the data / pointers

            # if defrag is supported, test AOF loading too
            if {[r config get activedefrag] eq "activedefrag yes" && $type eq "standalone"} {
            test "Active defrag - AOF loading" {
                # reset stats and load the AOF file
                r config resetstat
                r config set key-load-delay -25 ;# sleep on average 1/25 usec
                # Note: This test is checking if defrag is working DURING AOF loading (while
                #       timers are not active).  So we don't give any extra time, and we deactivate
                #       defrag immediately after the AOF loading is complete.  During loading,
                #       defrag will get invoked less often, causing starvation prevention.  We
                #       should expect longer latency measurements.
                r debug loadaof
                r config set activedefrag no
                # measure hits and misses right after aof loading
                set misses [s active_defrag_misses]
                set hits [s active_defrag_hits]

                after 120 ;# serverCron only updates the info once in 100ms
                set frag [s allocator_frag_ratio]
                set max_latency 0
                foreach event [r latency latest] {
                    lassign $event eventname time latency max
                    if {$eventname == "while-blocked-cron"} {
                        set max_latency $max
                    }
                }
                if {$::verbose} {
                    puts "AOF loading:"
                    puts "frag $frag"
                    puts "hits: $hits"
                    puts "misses: $misses"
                    puts "max latency $max_latency"
                    puts [r latency latest]
                    puts [r latency history "while-blocked-cron"]
                }
                # make sure we had defrag hits during AOF loading
                assert {$hits > 100000}
                # make sure the defragger did enough work to keep the fragmentation low during loading.
                # we cannot check that it went all the way down, since we don't wait for full defrag cycle to complete.
                assert {$frag < 1.4}
                # since the AOF contains simple (fast) SET commands (and the cron during loading runs every 1024 commands),
                # it'll still not block the loading for long periods of time.
                if {!$::no_latency} {
                    assert {$max_latency <= 40}
                }
            }
            } ;# Active defrag - AOF loading
        }
        r config set appendonly no
        r config set key-load-delay 0

        test "Active defrag eval scripts: $type" {
            r flushdb
            r script flush sync
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 1500kb
            r config set maxmemory 0

            set n 50000

            # Populate memory with interleaving script-key pattern of same size
            set dummy_script "--[string repeat x 400]\nreturn "
            set rd [redis_deferring_client]
            # Send commands in batches and read responses to avoid TCP deadlock.
            # Without interleaving reads, TCP congestion control can throttle
            # the connection when buffers fill, causing the test to hang.
            set batch_size 1000
            for {set j 0} {$j < $n} {incr j} {
                set val "$dummy_script[format "%06d" $j]"
                $rd script load $val
                $rd set k$j $val
                if {($j + 1) % $batch_size == 0} {
                    for {set i 0} {$i < $batch_size} {incr i} {
                        $rd read ; # Discard script load replies
                        $rd read ; # Discard set replies
                    }
                }
            }
            # Read remaining responses
            set remaining [expr {$n % $batch_size}]
            for {set j 0} {$j < $remaining} {incr j} {
                $rd read ; # Discard script load replies
                $rd read ; # Discard set replies
            }
            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_lessthan [s allocator_frag_ratio] 1.05

            # Delete all the keys to create fragmentation
            # Use same batching pattern to avoid TCP deadlock
            for {set j 0} {$j < $n} {incr j} {
                $rd del k$j
                if {($j + 1) % $batch_size == 0} {
                    for {set i 0} {$i < $batch_size} {incr i} {
                        $rd read
                    }
                }
            }
            set remaining [expr {$n % $batch_size}]
            for {set j 0} {$j < $remaining} {incr j} { $rd read }
            if {$type eq "cluster"} {
                $rd config resetstat
                $rd read ; # Discard config resetstat reply
            }
            $rd close
            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_morethan [s allocator_frag_ratio] 1.4

            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
            
                # wait for the active defrag to start working (decision once a second)
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # wait for the active defrag to stop working
                wait_for_defrag_stop 500 100 1.05

                # test the fragmentation is lower
                after 120 ;# serverCron only updates the info once in 100ms
                if {$::verbose} {
                    puts "used [s allocator_allocated]"
                    puts "rss [s allocator_active]"
                    puts "frag [s allocator_frag_ratio]"
                    puts "frag_bytes [s allocator_frag_bytes]"
                }
            }
            # Flush all script to make sure we don't crash after defragging them
            r script flush sync
        } {OK}

        test "Active defrag big keys: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-max-scan-fields 1000
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 2mb
            r config set maxmemory 0
            r config set list-max-ziplist-size 5 ;# list of 10k items will have 2000 quicklist nodes
            r config set stream-node-max-entries 5
            r config set hash-max-listpack-entries 10
            r hmset hash_lp h1 v1 h2 v2 h3 v3
            assert_encoding listpack hash_lp
            r hmset hash_ht h1 v1 h2 v2 h3 v3 h4 v4 h5 v5 h6 v6 h7 v7 h8 v8 h9 v9 h10 v10 h11 v11
            assert_encoding hashtable hash_ht
            r lpush list a b c d
            r zadd zset 0 a 1 b 2 c 3 d
            r sadd set a b c d
            r xadd stream * item 1 value a
            r xadd stream * item 2 value b
            r xgroup create stream mygroup 0
            r xreadgroup GROUP mygroup Alice COUNT 1 STREAMS stream >

            # create big keys with 10k items
            # Use batching to avoid TCP deadlock
            set rd [redis_deferring_client]
            set batch_size 100
            for {set j 0} {$j < 10000} {incr j} {
                $rd hset bighash $j [concat "asdfasdfasdf" $j]
                $rd lpush biglist [concat "asdfasdfasdf" $j]
                $rd zadd bigzset $j [concat "asdfasdfasdf" $j]
                $rd sadd bigset [concat "asdfasdfasdf" $j]
                $rd xadd bigstream * item 1 value a
                if {($j + 1) % $batch_size == 0} {
                    for {set i 0} {$i < [expr {$batch_size * 5}]} {incr i} {
                        $rd read
                    }
                }
            }
            # Read remaining replies
            set remaining [expr {(10000 % $batch_size) * 5}]
            for {set j 0} {$j < $remaining} {incr j} {
                $rd read
            }

            # create some small items (effective in cluster-enabled)
            r set "{bighash}smallitem" val
            r set "{biglist}smallitem" val
            r set "{bigzset}smallitem" val
            r set "{bigset}smallitem" val
            r set "{bigstream}smallitem" val


            set expected_frag 1.49
            if {$::accurate} {
                # scale the hash to 1m fields in order to have a measurable the latency
                set count 0
                for {set j 10000} {$j < 1000000} {incr j} {
                    $rd hset bighash $j [concat "asdfasdfasdf" $j]

                    incr count
                    discard_replies_every $rd $count 10000 10000
                }
                # creating that big hash, increased used_memory, so the relative frag goes down
                set expected_frag 1.3
            }

            # add a mass of string keys
            set count 0
            for {set j 0} {$j < 500000} {incr j} {
                $rd setrange $j 150 a

                incr count
                discard_replies_every $rd $count 10000 10000
            }
            assert_equal [r dbsize] 500016

            # create some fragmentation
            set count 0
            for {set j 0} {$j < 500000} {incr j 2} {
                $rd del $j

                incr count
                discard_replies_every $rd $count 10000 10000
            }
            assert_equal [r dbsize] 250016

            # start defrag
            after 120 ;# serverCron only updates the info once in 100ms
            set frag [s allocator_frag_ratio]
            if {$::verbose} {
                puts "frag $frag"
            }
            assert {$frag >= $expected_frag}
            r config set latency-monitor-threshold 5
            r latency reset

            set digest [debug_digest]
            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
                # wait for the active defrag to start working (decision once a second)
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # wait for the active defrag to stop working
                wait_for_defrag_stop 500 100 1.1

                # test the fragmentation is lower
                after 120 ;# serverCron only updates the info once in 100ms
                set frag [s allocator_frag_ratio]
                set max_latency 0
                foreach event [r latency latest] {
                    lassign $event eventname time latency max
                    if {$eventname == "active-defrag-cycle"} {
                        set max_latency $max
                    }
                }
                if {$::verbose} {
                    puts "frag $frag"
                    set misses [s active_defrag_misses]
                    set hits [s active_defrag_hits]
                    puts "hits: $hits"
                    puts "misses: $misses"
                    puts "max latency $max_latency"
                    puts [r latency latest]
                    puts [r latency history active-defrag-cycle]
                }
                # due to high fragmentation, 100hz, and active-defrag-cycle-max set to 75,
                # we expect max latency to be not much higher than 7.5ms but due to rare slowness threshold is set higher
                if {!$::no_latency} {
                    assert {$max_latency <= 30}
                }
            }
            # verify the data isn't corrupted or changed
            set newdigest [debug_digest]
            assert {$digest eq $newdigest}
            r save ;# saving an rdb iterates over all the data / pointers
        } {OK}

        test "Active defrag pubsub: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 1500kb
            r config set maxmemory 0

            # Interleave two disposable allocations with each pair of channel
            # subscriptions. This leaves enough holes even with bucket overhead.
            set n 50000
            set dummy_channel "[string repeat x 400]"
            set rd [redis_deferring_client]
            set rd_pubsub [redis_deferring_client]
            for {set j 0} {$j < $n} {incr j} {
                set channel_name "$dummy_channel[format "%06d" $j]"
                $rd_pubsub subscribe $channel_name
                $rd_pubsub read ; # Discard subscribe replies
                $rd_pubsub ssubscribe $channel_name
                $rd_pubsub read ; # Discard ssubscribe replies
                # Pub/Sub clients are handled in the main thread, so their memory is
                # allocated there. Using the SETBIT command avoids the main thread
                # referencing argv from IO threads.
                $rd setbit k$j [expr {[string length $channel_name] * 8}] 1
                $rd read ; # Discard set replies
                $rd setbit spare$j [expr {[string length $channel_name] * 8}] 1
                $rd read
            }

            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_lessthan [s allocator_frag_ratio] 1.05

            # Delete all the keys to create fragmentation
            # Use batching to avoid TCP deadlock
            set batch_size 1000
            for {set j 0} {$j < $n} {incr j} {
                $rd del k$j
                $rd del spare$j
                if {($j + 1) % $batch_size == 0} {
                    for {set i 0} {$i < 2 * $batch_size} {incr i} {
                        $rd read
                    }
                }
            }
            set remaining [expr {2 * ($n % $batch_size)}]
            for {set j 0} {$j < $remaining} {incr j} { $rd read }
            if {$type eq "cluster"} {
                $rd config resetstat
                $rd read ; # Discard config resetstat reply
            }
            $rd close
            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_morethan [s allocator_frag_ratio] 1.35

            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
            
                # wait for the active defrag to start working (decision once a second)
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # wait for the active defrag to stop working
                wait_for_defrag_stop 500 100 1.05

                # test the fragmentation is lower
                after 120 ;# serverCron only updates the info once in 100ms
                if {$::verbose} {
                    puts "used [s allocator_allocated]"
                    puts "rss [s allocator_active]"
                    puts "frag [s allocator_frag_ratio]"
                    puts "frag_bytes [s allocator_frag_bytes]"
                }
            }

            # Publishes some message to all the pubsub clients to make sure that
            # we didn't break the data structure.
            for {set j 0} {$j < $n} {incr j} {
                set channel "$dummy_channel[format "%06d" $j]"
                r publish $channel "hello"
                assert_equal "message $channel hello" [$rd_pubsub read] 
                $rd_pubsub unsubscribe $channel
                $rd_pubsub read
                r spublish $channel "hello"
                assert_equal "smessage $channel hello" [$rd_pubsub read] 
                $rd_pubsub sunsubscribe $channel
                $rd_pubsub read
            }
            $rd_pubsub close
        }

        test "Active defrag IDMP streams: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 1500kb
            r config set maxmemory 0

            set n 50000

            # Create the stream first and configure IDMP limits
            r xadd idmpstream * dummy value
            r xcfgset idmpstream idmp-maxsize 10000 ;# Allow 10000 entries per producer

            # Populate memory with interleaving IDMP stream-key pattern of same size
            set dummy_iid "[string repeat x 400]"
            set rd [redis_deferring_client]

            # Use batching to avoid TCP deadlock
            set batch_size 1000
            for {set j 0} {$j < $n} {incr j} {
                set producer_id "producer[expr {$j % 10}]"
                set iid "$dummy_iid[format "%06d" $j]"
                $rd xadd idmpstream IDMP $producer_id $iid * field value
                $rd set k$j $iid

                if {($j + 1) % $batch_size == 0} {
                    for {set i 0} {$i < [expr {$batch_size * 2}]} {incr i} {
                        $rd read
                    }
                }
            }
            # Read remaining responses
            set remaining [expr {($n % $batch_size) * 2}]
            for {set j 0} {$j < $remaining} {incr j} {
                $rd read
            }

            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_lessthan [s allocator_frag_ratio] 1.05

            # Verify IDMP structures were created
            set idmp_info [r xinfo stream idmpstream full]
            set num_producers [dict get $idmp_info pids-tracked]
            set num_entries [dict get $idmp_info iids-tracked]
            assert {$num_producers == 10}
            assert {$num_entries == $n}

            # Delete all the keys to create fragmentation
            for {set j 0} {$j < $n} {incr j} { $rd del k$j }
            for {set j 0} {$j < $n} {incr j} { $rd read } ; # Discard del replies
            if {$type eq "cluster"} {
                $rd config resetstat
                $rd read ; # Discard config resetstat reply
            }
            $rd close
            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_morethan [s allocator_frag_ratio] 1.35

            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
            
                # wait for the active defrag to start working (decision once a second)
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # wait for the active defrag to stop working
                wait_for_defrag_stop 500 100 1.1

                # test the fragmentation is lower
                after 120 ;# serverCron only updates the info once in 100ms
                if {$::verbose} {
                    puts "used [s allocator_allocated]"
                    puts "rss [s allocator_active]"
                    puts "frag [s allocator_frag_ratio]"
                    puts "frag_bytes [s allocator_frag_bytes]"
                }

                # Verify IDMP structures are intact after defrag
                set idmp_info_after [r xinfo stream idmpstream full]
                set num_producers_after [dict get $idmp_info_after pids-tracked]
                set num_entries_after [dict get $idmp_info_after iids-tracked]
                assert {$num_producers_after == 10}
                assert {$num_entries_after == $n}

                # Verify IDMP deduplication still works after defrag
                set original_length [r xlen idmpstream]
                r xadd idmpstream IDMP producer0 "${dummy_iid}000000" * field newvalue
                set new_length [r xlen idmpstream]
                assert {$new_length == $original_length}
            }
        }

        test "Active defrag streams with a populated entries-behind heap: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 500kb
            r config set maxmemory 0
            r config set stream-stats yes

            # One stream with 20000 groups created at a known position, so
            # XGROUP CREATE enrols each in the stream's entries-behind heap,
            # which holds the groups by pointer. Destroying every other group
            # leaves the survivors interleaved with holes of their own size
            # classes, which active defrag moves;
            # streamEntriesBehindGroupMoved() must repoint each moved group's
            # heap entry.
            set n 20000
            for {set j 1} {$j <= 100} {incr j} { r xadd st $j-1 f v }
            # Use batching to avoid TCP deadlock
            set rd [redis_deferring_client]
            for {set j 0} {$j < $n} {incr j} {
                $rd xgroup create st g$j 0 entriesread [expr {$j % 100}]
                if {($j + 1) % 1000 == 0} {
                    for {set i 0} {$i < 1000} {incr i} { $rd read }
                }
            }
            set destroyed 0
            for {set j 1} {$j < $n} {incr j 2} {
                $rd xgroup destroy st g$j
                if {[incr destroyed] % 1000 == 0} {
                    for {set i 0} {$i < 1000} {incr i} { $rd read }
                }
            }
            $rd close
            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_morethan [s allocator_frag_ratio] 1.2

            # The heap is consistent before defrag: the armed validator walks
            # every group and the heap after each command from here on. The
            # digest covers the entries only, so the groups are captured too.
            r debug stream-stats-assert 1
            assert_equal 100 [r xlen st]
            set digest [debug_digest]
            set groups [r xinfo groups st]

            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
                # wait for the active defrag to start working (decision once a second)
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # Wait until the survivors have moved: at least one hit per
                # surviving group. Earlier tests can leave fragmentation this
                # run cannot remove, which keeps defrag cycling, so it is
                # stopped explicitly rather than waited out.
                wait_for_condition 500 100 {
                    [s active_defrag_hits] > $n / 2
                } else {
                    fail "defrag moved [s active_defrag_hits] allocations, fewer than the [expr {$n / 2}] surviving groups"
                }
                r config set activedefrag no
                wait_for_defrag_stop 500 100
                after 120 ;# serverCron only updates the info once in 100ms
                if {$::verbose} {
                    puts "frag [s allocator_frag_ratio]"
                    puts "hits: [s active_defrag_hits]"
                }
            }

            # Only addresses changed, and every survivor is still held where
            # its slot says: XREADGROUP's member check compares the heap entry
            # with the group, and the validator checks all of them after each.
            assert_equal $digest [debug_digest]
            assert_equal $groups [r xinfo groups st]
            for {set j 0} {$j < $n} {incr j 2000} {
                r xreadgroup group g$j c count 1 streams st >
            }
            r save ;# saving an rdb iterates over all the data / pointers
            r debug stream-stats-assert 0
            r config set stream-stats no
        } {OK}

        foreach {eb_container fields n} {eblist 16 3000 ebrax 30 1600 large_ebrax 500 100} {
        test "Active Defrag HFE with $eb_container: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-threshold-lower 7
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 1000kb
            r config set maxmemory 0
            r config set hash-max-listpack-value 512
            r config set hash-max-listpack-entries 10

            # Populate memory with interleaving hash field of same size
            # Interleave reads to avoid TCP deadlock
            set dummy_field "[string repeat x 400]"
            set rd [redis_deferring_client]
            for {set i 0} {$i < $n} {incr i} {
                for {set j 0} {$j < $fields} {incr j} {
                    $rd hset h$i $dummy_field$j v
                    $rd hexpire h$i 9999999 FIELDS 1 $dummy_field$j
                    $rd hset k$i $dummy_field$j v
                    $rd hexpire k$i 9999999 FIELDS 1 $dummy_field$j
                }
                $rd expire h$i 9999999 ;# Ensure expire is updated after kvobj reallocation
                # Read replies for this iteration to avoid TCP deadlock
                for {set j 0} {$j < $fields} {incr j} {
                    $rd read ; # Discard hset replies
                    $rd read ; # Discard hexpire replies
                    $rd read ; # Discard hset replies
                    $rd read ; # Discard hexpire replies
                }
                $rd read ; # Discard expire replies
            }

            # Coverage for listpackex.
            r hset h_lpex $dummy_field v
            r hexpire h_lpex 9999999 FIELDS 1 $dummy_field
            assert_encoding listpackex h_lpex

            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_lessthan [s allocator_frag_ratio] 1.07

            # Delete all the keys to create fragmentation
            for {set i 0} {$i < $n} {incr i} {
                r del k$i
            }
            $rd close
            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_morethan [s allocator_frag_ratio] 1.35

            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
            
                # wait for the active defrag to start working (decision once a second)
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # wait for the active defrag to stop working
                wait_for_defrag_stop 500 100 1.07

                # test the fragmentation is lower
                after 120 ;# serverCron only updates the info once in 100ms
                if {$::verbose} {
                    puts "used [s allocator_allocated]"
                    puts "rss [s allocator_active]"
                    puts "frag [s allocator_frag_ratio]"
                    puts "frag_bytes [s allocator_frag_bytes]"
                }
            }
        }
        } ;# end of foreach

        test "Active defrag for argv retained by the main thread from IO thread: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            set io_threads [lindex [r config get io-threads] 1]
            if {$io_threads == 1} {
                r config set active-defrag-threshold-lower 5
            } else {
                r config set active-defrag-threshold-lower 10
            }
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 1000kb
            r config set maxmemory 0

            # Create some clients so that they are distributed among different io threads.
            set clients {}
            for {set i 0} {$i < 8} {incr i} {
                lappend clients [redis_client]
            }

            # Populate memory with interleaving key pattern of same size
            set dummy "[string repeat x 400]"
            set n 10000
            for {set i 0} {$i < [llength $clients]} {incr i} {
                set rr [lindex $clients $i]
                for {set j 0} {$j < $n} {incr j} {
                    $rr set "k$i-$j" $dummy
                }
            }

            # If io-threads is enable, verify that memory allocation is not from the main thread.
            if {$io_threads != 1} {
                # At least make sure that bin 448 is created in the main thread's arena.
                r set k dummy
                r del k

                # We created 10000 string keys of 400 bytes each for each client, so when the memory
                # allocation for the 448 bin in the main thread is significantly smaller than this,
                # we can conclude that the memory allocation is not coming from it.
                set malloc_stats [r memory malloc-stats]
                if {[regexp {(?s)arenas\[0\]:.*?448[ ]+[\d]+[ ]+([\d]+)[ ]} $malloc_stats - allocated]} {
                    # Ensure the allocation for bin 448 in the main thread’s arena
                    # is far less than 4375k (10000 * 448 bytes).
                    assert_lessthan $allocated 200000
                } else {
                    fail "Failed to get the main thread's malloc stats."
                }
            }

            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_lessthan [s allocator_frag_ratio] 1.05

            # Delete keys with even indices to create fragmentation.
            for {set i 0} {$i < [llength $clients]} {incr i} {
                set rd [lindex $clients $i]
                for {set j 0} {$j < $n} {incr j 2} {
                    $rd del "k$i-$j"
                }
            }
            for {set i 0} {$i < [llength $clients]} {incr i} {
                [lindex $clients $i] close
            }
            if {$type eq "cluster"} {
                r config resetstat
            }

            after 120 ;# serverCron only updates the info once in 100ms
            if {$::verbose} {
                puts "used [s allocator_allocated]"
                puts "rss [s allocator_active]"
                puts "frag [s allocator_frag_ratio]"
                puts "frag_bytes [s allocator_frag_bytes]"
            }
            assert_morethan [s allocator_frag_ratio] 1.35

            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
            
                # wait for the active defrag to start working (decision once a second)
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # wait for the active defrag to stop working
                if {$io_threads == 1} {
                    wait_for_defrag_stop 500 100 1.05
                } else {
                    # TODO: When multithreading is enabled, argv may be created in the io thread
                    # and kept in the main thread, which can cause fragmentation to become worse.
                    wait_for_defrag_stop 500 100 1.1
                }

                # test the fragmentation is lower
                after 120 ;# serverCron only updates the info once in 100ms
                if {$::verbose} {
                    puts "used [s allocator_allocated]"
                    puts "rss [s allocator_active]"
                    puts "frag [s allocator_frag_ratio]"
                    puts "frag_bytes [s allocator_frag_bytes]"
                }
            }
        }

        if {$type eq "standalone"} { ;# skip in cluster mode
        test "Active defrag big list: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-max-scan-fields 1000
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 2mb
            r config set maxmemory 0
            r config set list-max-ziplist-size 1 ;# list of 100k items will have 100k quicklist nodes

            # create big keys with 10k items
            set rd [redis_deferring_client]

            set expected_frag 1.5
            # add a mass of list nodes to two lists (allocations are interlaced)
            set val [string repeat A 500] ;# 1 item of 500 bytes puts us in the 640 bytes bin, which has 32 regs, so high potential for fragmentation
            set elements 100000
            set count 0
            for {set j 0} {$j < $elements} {incr j} {
                $rd lpush biglist1 $val
                $rd lpush biglist2 $val

                incr count
                discard_replies_every $rd $count 1000 2000
            }

            # create some fragmentation
            r del biglist2

            # start defrag
            after 120 ;# serverCron only updates the info once in 100ms
            set frag [s allocator_frag_ratio]
            if {$::verbose} {
                puts "frag $frag"
            }

            assert {$frag >= $expected_frag}
            r config set latency-monitor-threshold 5
            r latency reset

            set digest [debug_digest]
            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
                # wait for the active defrag to start working (decision once a second)
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # wait for the active defrag to stop working
                wait_for_defrag_stop 500 100 1.1

                # test the fragmentation is lower
                after 120 ;# serverCron only updates the info once in 100ms
                set misses [s active_defrag_misses]
                set hits [s active_defrag_hits]
                set frag [s allocator_frag_ratio]
                set max_latency 0
                foreach event [r latency latest] {
                    lassign $event eventname time latency max
                    if {$eventname == "active-defrag-cycle"} {
                        set max_latency $max
                    }
                }
                if {$::verbose} {
                    puts "used [s allocator_allocated]"
                    puts "rss [s allocator_active]"
                    puts "frag_bytes [s allocator_frag_bytes]"
                    puts "frag $frag"
                    puts "misses: $misses"
                    puts "hits: $hits"
                    puts "max latency $max_latency"
                    puts [r latency latest]
                    puts [r latency history active-defrag-cycle]
                    puts [r memory malloc-stats]
                }
                # due to high fragmentation, 100hz, and active-defrag-cycle-max set to 75,
                # we expect max latency to be not much higher than 7.5ms but due to rare slowness threshold is set higher
                if {!$::no_latency} {
                    assert {$max_latency <= 30}
                }

                # in extreme cases of stagnation, we see over 5m misses before the tests aborts with "defrag didn't stop",
                # in normal cases we only see 100k misses out of 100k elements
                assert {$misses < $elements * 2}
            }
            # verify the data isn't corrupted or changed
            set newdigest [debug_digest]
            assert {$digest eq $newdigest}
            r save ;# saving an rdb iterates over all the data / pointers
            r del biglist1 ;# coverage for quicklistBookmarksClear
        } {1}

        test "Active defrag edge case: $type" {
            # there was an edge case in defrag where all the slabs of a certain bin are exact the same
            # % utilization, with the exception of the current slab from which new allocations are made
            # if the current slab is lower in utilization the defragger would have ended up in stagnation,
            # kept running and not move any allocation.
            # this test is more consistent on a fresh server with no history
            start_server {tags {"defrag"} overrides {save ""}} {
                r flushdb
                r config set hz 100
                r config set activedefrag no
                wait_for_defrag_stop 500 100
                r config resetstat
                r config set active-defrag-max-scan-fields 1000
                r config set active-defrag-threshold-lower 5
                r config set active-defrag-cycle-min 65
                r config set active-defrag-cycle-max 75
                r config set active-defrag-ignore-bytes 1mb
                r config set maxmemory 0
                set expected_frag 1.3

                r debug mallctl-str thread.tcache.flush VOID
                # fill the first slab containing 32 regs of 640 bytes.
                for {set j 0} {$j < 32} {incr j} {
                    r setrange "_$j" 600 x
                    r debug mallctl-str thread.tcache.flush VOID
                }

                # add a mass of keys with 600 bytes values, fill the bin of 640 bytes which has 32 regs per slab.
                set rd [redis_deferring_client]
                set keys 640000
                set count 0
                for {set j 0} {$j < $keys} {incr j} {
                    $rd setrange $j 600 x

                    incr count
                    discard_replies_every $rd $count 10000 10000
                }

                # create some fragmentation of 50%
                set sent 0
                for {set j 0} {$j < $keys} {incr j 1} {
                    $rd del $j
                    incr sent
                    incr j 1

                    discard_replies_every $rd $sent 10000 10000
                }

                # create higher fragmentation in the first slab
                for {set j 10} {$j < 32} {incr j} {
                    r del "_$j"
                }

                # start defrag
                after 120 ;# serverCron only updates the info once in 100ms
                set frag [s allocator_frag_ratio]
                if {$::verbose} {
                    puts "frag $frag"
                }

                assert {$frag >= $expected_frag}

                set digest [debug_digest]
                catch {r config set activedefrag yes} e
                if {[r config get activedefrag] eq "activedefrag yes"} {
                    # wait for the active defrag to start working (decision once a second)
                    wait_for_condition 50 100 {
                        [s total_active_defrag_time] ne 0
                    } else {
                        after 120 ;# serverCron only updates the info once in 100ms
                        puts [r info memory]
                        puts [r info stats]
                        puts [r memory malloc-stats]
                        fail "defrag not started."
                    }

                    # wait for the active defrag to stop working
                    wait_for_defrag_stop 500 100 1.1

                    # test the fragmentation is lower
                    after 120 ;# serverCron only updates the info once in 100ms
                    set misses [s active_defrag_misses]
                    set hits [s active_defrag_hits]
                    set frag [s allocator_frag_ratio]
                    if {$::verbose} {
                        puts "frag $frag"
                        puts "hits: $hits"
                        puts "misses: $misses"
                    }
                    assert {$misses < 10000000} ;# when defrag doesn't stop, we have some 30m misses, when it does, we have 2m misses
                }

                # verify the data isn't corrupted or changed
                set newdigest [debug_digest]
                assert {$digest eq $newdigest}
                r save ;# saving an rdb iterates over all the data / pointers
            }
        } ;# standalone
        }
    }

    if {[string match {*jemalloc*} [s mem_allocator]] &&
        [r debug mallctl arenas.page] <= 8192 &&
        $type eq "standalone"} { ;# skip in cluster mode and non-jemalloc
        test "Active defrag arrays: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-max-scan-fields 100
            r config set active-defrag-threshold-lower 1
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 512kb
            r config set maxmemory 0

            # Create two large arrays with interleaved allocations. Indices are
            # one full slice apart so the surviving array is stored as many
            # separate slices and uses superdir mode.
            set rd [redis_deferring_client]
            set payload [string repeat A 500]
            set elements 10000
            set base 8388608
            set count 0
            for {set j 0} {$j < $elements} {incr j} {
                set idx [expr {$base + $j * 4096}]
                $rd arset bigarray1 $idx "a1:$j:$payload"
                $rd arset bigarray2 $idx "a2:$j:$payload"

                incr count
                discard_replies_every $rd $count 1000 2000
            }
            set remaining [expr {($count % 1000) * 2}]
            for {set j 0} {$j < $remaining} {incr j} {
                $rd read
            }

            assert_equal $elements [r arcount bigarray1]
            assert_equal $elements [r arcount bigarray2]
            assert_morethan [dict get [r arinfo bigarray1] directory-size] 0

            # Free one full array to create fragmentation around the surviving
            # array's slices and string allocations.
            r del bigarray2

            after 120 ;# serverCron only updates the info once in 100ms
            r config set latency-monitor-threshold 5
            r latency reset

            set digest [debug_digest]
            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # This test only needs to verify that active defrag reached the
                # array and processed it without corrupting the value. We do
                # not require the allocator to fully converge to a no-fragmentation
                # state on every platform.
                wait_for_condition 500 100 {
                    [s active_defrag_key_hits] + [s active_defrag_key_misses] > 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "array defrag did not touch the key."
                }

                r config set activedefrag no
                wait_for_defrag_stop 500 100
            }

            # Verify the array stayed intact after active defrag touched it.
            assert_equal $elements [r arcount bigarray1]
            assert_equal "a1:0:$payload" [r arget bigarray1 $base]
            assert_equal "a1:1234:$payload" [r arget bigarray1 [expr {$base + 1234 * 4096}]]
            assert_equal "a1:2999:$payload" [r arget bigarray1 [expr {$base + 2999 * 4096}]]
            assert_equal $digest [debug_digest]
            assert_equal OK [r save] ;# Iterates all pointers again after defrag.
            expr 1
        } {1}

        test "Active defrag Roaring bitmaps: $type" {
            r flushdb
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-max-scan-fields 100
            r config set active-defrag-threshold-lower 1
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 512kb
            r config set maxmemory 0

            # Build a template bitmap with array, bitset, and run containers,
            # then COPY it under many names. Every copy creates fresh container
            # allocations, so consecutive keys interleave inside the same
            # jemalloc size classes and deleting every other key later produces
            # real fragmentation there.
            r config set bitmap-default-roaring yes
            set rd [redis_deferring_client]
            # This counter spans all three construction batches. Each drain at
            # a 1000-command boundary consumes any remainder from the prior batch.
            set count 0
            for {set j 0} {$j < 50} {incr j} {
                for {set b 0} {$b < 64} {incr b} {
                    $rd setbit bitmap:template [expr {$j * 65536 + $b * 97}] 1
                    incr count
                    discard_replies_every $rd $count 1000 1000
                }
            }

            # More than 4096 alternating values force a BITSET container.
            for {set b 0} {$b < 4100} {incr b} {
                $rd setbit bitmap:template [expr {50 * 65536 + $b * 2}] 1
                incr count
                discard_replies_every $rd $count 1000 1000
            }

            # SETBIT keeps these consecutive bits in a second BITSET container.
            # The DUMP/RESTORE below goes through RDB loading, which turns it
            # into a compact RUN container.
            for {set b 0} {$b < 4100} {incr b} {
                $rd setbit bitmap:template [expr {51 * 65536 + $b}] 1
                incr count
                discard_replies_every $rd $count 1000 1000
            }
            for {set j 0} {$j < [expr {$count % 1000}]} {incr j} {
                $rd read
            }
            $rd ping
            assert_equal PONG [$rd read] ;# Proves no SETBIT replies remain queued.
            r config set bitmap-default-roaring no
            assert_equal bitmap [r type bitmap:template]
            assert_equal 11400 [r bitcount bitmap:template]
            set template_usage [r memory usage bitmap:template]

            set template_payload [r dump bitmap:template]
            r restore bitmap:template 0 $template_payload replace
            assert_equal 11400 [r bitcount bitmap:template]
            # Replacing the 8 KiB BITSET with a RUN container is the only
            # load-time change that frees more than 8 KiB here (trimming the
            # container index frees less), so the copies below hold all three
            # container types.
            set restored_usage [r memory usage bitmap:template]
            assert_lessthan $restored_usage [expr {$template_usage - 8192}] \
                "restored_usage=$restored_usage template_usage=$template_usage"
            # GET returns WRONGTYPE on a native bitmap, so snapshot the baseline
            # bytes with DEBUG BITMAP-RAW for the post-defrag content checks.
            set template_raw [r debug bitmap-raw bitmap:template]

            set frag_keys 400
            for {set k 0} {$k < $frag_keys} {incr k} {
                $rd copy bitmap:template bitmap:frag:$k
                incr count
                discard_replies_every $rd $count 100 100
            }
            for {set j 0} {$j < [expr {$count % 100}]} {incr j} {
                $rd read
            }

            # Build the big bitmap that exercises the incremental defrag path.
            # Its first two containers are BITSET and RUN, followed by 2000
            # ARRAY containers, so its first incremental batch covers every
            # container type. The 52-container frag keys defrag in one shot.
            set containers 2000
            set bigcount 0

            for {set b 0} {$b < 4100} {incr b} {
                $rd setbit bigbitmap1 [expr {$b * 2}] 1
                incr bigcount
                discard_replies_every $rd $bigcount 1000 1000
            }
            for {set b 0} {$b < 4100} {incr b} {
                $rd setbit bigbitmap1 [expr {65536 + $b}] 1
                incr bigcount
                discard_replies_every $rd $bigcount 1000 1000
            }
            for {set j 0} {$j < $containers} {incr j} {
                for {set b 0} {$b < 16} {incr b} {
                    $rd setbit bigbitmap1 [expr {($j + 2) * 65536 + $b * 97}] 1
                    incr bigcount
                    discard_replies_every $rd $bigcount 1000 1000
                }
            }
            for {set j 0} {$j < [expr {$bigcount % 1000}]} {incr j} {
                $rd read
            }

            set expected_bits [expr {$containers * 16 + 8200}]
            assert_equal $expected_bits [r bitcount bigbitmap1]
            set expected_raw [r get bigbitmap1]

            convert_string_bitmap_to_roaring r bigbitmap1
            assert_equal bitmap [r type bigbitmap1]

            # Free every other copied bitmap to punch holes into the
            # container size classes.
            for {set k 1} {$k < $frag_keys} {incr k 2} {
                $rd del bitmap:frag:$k
                incr count
                discard_replies_every $rd $count 100 100
            }
            for {set j 0} {$j < [expr {$count % 100}]} {incr j} {
                $rd read
            }

            after 120 ;# serverCron only updates the info once in 100ms
            r config set latency-monitor-threshold 5
            r latency reset

            set digest [debug_digest]
            catch {r config set activedefrag yes} e
            if {[r config get activedefrag] eq "activedefrag yes"} {
                wait_for_condition 50 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "defrag not started."
                }

                # This test only needs to verify that active defrag walked the
                # bitmap containers without corrupting the value. We do not
                # require the allocator to fully converge to a
                # no-fragmentation state on every platform.
                # The initial scan can queue the large key without walking its
                # containers. A second attempt guarantees either a mixed key's
                # one-shot walk or the large key's first incremental batch.
                wait_for_condition 500 100 {
                    [s active_defrag_key_hits] + [s active_defrag_key_misses] > 1
                } else {
                    after 120 ;# serverCron only updates the info once in 100ms
                    puts [r info memory]
                    puts [r info stats]
                    puts [r memory malloc-stats]
                    fail "bitmap defrag did not touch the key."
                }

                r config set activedefrag no
                wait_for_defrag_stop 500 100
            }

            # Verify the bitmaps stayed intact after active defrag touched
            # them using representation-independent content checks.
            assert_equal bitmap [r type bigbitmap1]
            assert_equal bitmap-roaring [r object encoding bigbitmap1]
            assert_equal $expected_raw [r debug bitmap-raw bigbitmap1]
            assert_equal bitmap [r type bitmap:frag:0]
            assert_equal $template_raw [r debug bitmap-raw bitmap:frag:0]
            assert_equal $digest [debug_digest]
            assert_equal OK [r save] ;# Iterates all pointers again after defrag.
        }

        test "Active defrag walks a large Roaring bitmap incrementally: $type" {
            r flushall
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-max-scan-fields 100
            r config set active-defrag-threshold-lower 1
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 1
            r config set maxmemory 0

            # Interleave the containers of two bitmaps, with one set bit per
            # 2^16-bit chunk and so one sparse ARRAY container per chunk, then
            # delete one of them to leave holes around the other's containers.
            r config set bitmap-default-roaring yes
            set containers 1000
            set rd [redis_deferring_client]
            set count 0
            for {set j 0} {$j < $containers} {incr j} {
                set offset [expr {$j * 65536 + $j % 97}]
                $rd setbit bigbitmap1 $offset 1
                $rd setbit bigbitmap2 $offset 1
                incr count
                discard_replies_every $rd $count 500 1000
            }
            set remaining [expr {($count % 500) * 2}]
            for {set j 0} {$j < $remaining} {incr j} {
                $rd read
            }
            $rd close
            r config set bitmap-default-roaring no
            assert_equal 1 [r del bigbitmap2]
            # Return the freed containers from the thread cache to their slabs.
            r debug mallctl-str thread.tcache.flush VOID
            assert_equal bitmap-roaring [r object encoding bigbitmap1]
            assert_equal $containers [r bitcount bigbitmap1]
            set digest [debug_digest_value bigbitmap1]

            set cycles [run_complete_defrag_cycles]
            if {$cycles > 0} {
                # bigbitmap1 has more containers than active-defrag-max-scan-fields,
                # so every cycle counts one key step for the main scan that queues
                # it, then one defragLater() step per batch of up to 128 containers
                # walked by bitroarDefragIncremental(). Each walk checks every
                # container and its value array. Whether jemalloc moves one depends
                # on its bin's average utilization, so count checks (a hit or a
                # miss each) rather than relocations.
                set batches [expr {($containers + 127) / 128}]
                assert_equal [expr {$cycles * (1 + $batches)}] \
                    [expr {[s active_defrag_key_hits] + [s active_defrag_key_misses]}]
                assert_morethan_equal \
                    [expr {[s active_defrag_hits] + [s active_defrag_misses]}] \
                    [expr {$cycles * 2 * $containers}]
            }

            assert_equal bitmap-roaring [r object encoding bigbitmap1]
            assert_equal $containers [r bitcount bigbitmap1]
            assert_equal $digest [debug_digest_value bigbitmap1]
            assert_equal OK [r save] ;# Iterates all pointers again after defrag.
        }

        test "Active defrag check-cache: skip path when below threshold: $type" {
            # threshold-lower=99 and ignore-bytes=1gb guarantee the cached
            # value is below both skip conditions every tick, so defrag
            # never engages and the cache is consumed each cron tick.
            r flushdb
            r config set hz 100
            r config set activedefrag yes
            r config set active-defrag-threshold-lower 99
            r config set active-defrag-ignore-bytes 1gb

            set stats1 [r debug defrag-frag-cache-stats]
            regexp {defrag_frag_cache_hits:(\d+)} $stats1 -> hits1

            wait_for_condition 50 100 {
                [regexp {defrag_frag_cache_hits:(\d+)} [r debug defrag-frag-cache-stats] -> hits2]
                && $hits2 > $hits1
            } else {
                fail "defrag_frag_cache_hits did not advance"
            }
        }
    }

    if {[string match {*jemalloc*} [s mem_allocator]] &&
        [r debug mallctl arenas.page] <= 8192 &&
        $type eq "standalone"} { ;# skip in cluster mode and non-jemalloc
        # Active defrag relocates the per-key allocations of template-encoded
        # hashes (the value listpack for template-listpack, the array and its
        # value strings for template-array) without touching the shared template.
        # Fragment many template hashes, run active defrag, and assert the data is
        # byte-identical afterwards (debug digest) and the keys still resolve.
        test "Active defrag template-encoded hashes: $type" {
            r flushall
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 100kb
            r config set maxmemory 0
            # Field count drives the encoding: the 3-field template stays
            # template-listpack, the 40-field template becomes template-array.
            r config set hash-max-listpack-entries 16

            # Two shared templates: small -> template-listpack, big -> template-array.
            set big_fields {}
            for {set f 0} {$f < 40} {incr f} { lappend big_fields field_[format %02d $f] }
            set bigval [string repeat x 80]

            set n 20000
            # HIMPORT fieldsets are per-client, so prepare on the same
            # (deferring) connection that issues the HIMPORT SETs.
            set rd [redis_deferring_client]
            $rd himport prepare small a b c       ; $rd read
            $rd himport prepare big {*}$big_fields ; $rd read
            set batch 200
            for {set j 0} {$j < $n} {incr j} {
                if {$j % 2 == 0} {
                    $rd himport set k:$j small v${j}a v${j}b v${j}c
                } else {
                    set vals {}
                    for {set f 0} {$f < 40} {incr f} { lappend vals $bigval }
                    $rd himport set k:$j big {*}$vals
                }
                discard_replies_every $rd [expr {$j + 1}] $batch $batch
            }
            for {set j 0} {$j < [expr {$n % $batch}]} {incr j} { $rd read }

            assert_equal template-listpack [r object encoding k:0]
            assert_equal template-array    [r object encoding k:1]

            # Fragment: delete half the keys (both encodings), leaving holes
            # around the surviving template-listpack and template-array keys.
            set deleted 0
            for {set j 0} {$j < $n} {incr j} {
                if {($j % 4) < 2} { $rd del k:$j; incr deleted }
            }
            for {set j 0} {$j < $deleted} {incr j} { $rd read }
            $rd close

            after 120
            if {$::verbose} { puts "frag before defrag: [s allocator_frag_ratio]" }
            assert_morethan [s allocator_frag_ratio] 1.4

            set digest [debug_digest]
            catch {r config set activedefrag yes}
            if {[r config get activedefrag] eq "activedefrag yes"} {
                wait_for_condition 100 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    fail "defrag not started."
                }
                # test the fragmentation is lower
                wait_for_defrag_stop 500 100 1.1
            }

            # Data byte-identical after defrag moved the allocations.
            assert_equal $digest [debug_digest]
            # Survivors of both encodings still resolve (k:2 small, k:3 big).
            assert_equal template-listpack [r object encoding k:2]
            assert_equal template-array    [r object encoding k:3]
            assert_equal v2a    [r hget k:2 a]
            assert_equal $bigval [r hget k:3 field_00]
            assert_equal $bigval [r hget k:3 field_39]
            r save ;# iterate over all data / pointers
        } {OK}

        # The test above fragments per-key values (two shared templates). Here
        # every key has its own template, so deleting half the keys frees half the
        # templates, leaving holes around the survivors; active defrag relocates
        # the surviving templates and the hashes stay intact.
        test "Active defrag hash template registry: $type" {
            r flushall
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-threshold-lower 5
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 1mb

            r config set maxmemory 0
            r config set hash-min-template-entries 0

            # Extra plain keys grow the heap, so the small leftover that
            # defrag cannot move stays below the 1.1 ratio target.
            populate 5000 filler: 1024

            # Many distinct templates with long field names, fragmenting the
            # registry's per-template allocations (struct, field array + strings,
            # by_fields entries) - all relocatable.
            set pad [string repeat _ 2000]
            set n 1000
            set rd [redis_deferring_client]
            set batch 200
            set cmds 0
            for {set j 0} {$j < $n} {incr j} {
                $rd himport prepare fs$j a$j$pad b$j$pad c$j$pad ; incr cmds
                $rd himport set k:$j fs$j v${j}a v${j}b v${j}c   ; incr cmds
                discard_replies_every $rd $cmds $batch $batch
            }
            $rd close
            assert {[s hash_templates] >= $n}

            # 9000 more templates: enough id chunks (>64) that the id-chunk
            # defrag stage reaches its budget check.
            set rd [redis_deferring_client]
            set cmds 0
            for {set j 0} {$j < 9000} {incr j} {
                $rd himport prepare bs$j x$j y$j z$j ; incr cmds
                $rd himport set bk:$j bs$j 1 2 3     ; incr cmds
                discard_replies_every $rd $cmds $batch $batch
            }
            $rd close

            # RESTORE caches small template's fields listpack
            set rd [redis_deferring_client]
            for {set j 0} {$j < 200} {incr j} {
                $rd himport prepare lpfs$j a$j b$j c$j
                $rd himport set lpk:$j lpfs$j v1 v2 v3
            }
            for {set j 0} {$j < 400} {incr j} { $rd read }
            $rd close
            for {set j 0} {$j < 200} {incr j} { r restore lpc:$j 0 [r dump lpk:$j] }

            # Fragment: delete every other key so its template (and long field-name
            # strings) is freed, leaving holes around the survivors.
            set rd [redis_deferring_client]
            set deleted 0
            for {set j 0} {$j < $n} {incr j 2} { $rd del k:$j; incr deleted }
            for {set j 0} {$j < 200} {incr j 2} { $rd del lpk:$j lpc:$j; incr deleted }
            for {set j 0} {$j < 9000} {incr j 2} { $rd del bk:$j; incr deleted }
            for {set rc 0} {$rc < $deleted} {incr rc} { $rd read }
            $rd close
            wait_for_condition 300 100 {
                [s hash_templates] <= [expr {$n / 2 + 4500 + 150}]
            } else { fail "templates not drained ([s hash_templates])" }

            after 120
            if {$::verbose} { puts "registry frag before defrag: [s allocator_frag_ratio]" }
            assert_morethan [s allocator_frag_ratio] 1.1

            # Touch the cached blobs again (RESTORE looks them up)
            for {set j 1} {$j < 200} {incr j 2} { r restore lpc:$j 0 [r dump lpk:$j] replace }
            set lpdump [r dump lpc:1]

            set digest [debug_digest]
            catch {r config set activedefrag yes}
            if {[r config get activedefrag] eq "activedefrag yes"} {
                wait_for_condition 100 100 {
                    [s total_active_defrag_time] ne 0
                } else {
                    fail "defrag not started."
                }
                # test the fragmentation is lower
                wait_for_defrag_stop 500 100 1.1
            }

            # Validate: the data survived the moves and every relocated
            # registry reference still resolves.
            assert_equal $digest [debug_digest]
            assert_equal v1a [r hget k:1 a1$pad]
            assert_equal v1 [r hget lpc:1 a1]
            # After relocation, re-preparing an existing field set still finds its
            # template instead of creating a new one.
            set nt [s hash_templates]
            r himport prepare chk a1$pad b1$pad c1$pad
            assert_equal $nt [s hash_templates]
            # RESTORE probe
            r restore lpchk 0 $lpdump
            assert_equal $nt [s hash_templates]
            assert_equal v1 [r hget lpchk a1]
            r save ;# iterate over all data / pointers
        } {OK}

        # A wide template's field names cannot be relocated in one go: a scan
        # visit is cut by the clock (one slice never fits 100000 names) and
        # the next defrag cycle resumes from the position saved on the
        # template.
        test "Active defrag resumes a wide template across cycles: $type" {
            r flushall
            r config set hz 100
            r config set activedefrag no
            wait_for_defrag_stop 500 100
            r config resetstat
            r config set active-defrag-threshold-lower 1
            r config set active-defrag-cycle-min 65
            r config set active-defrag-cycle-max 75
            r config set active-defrag-ignore-bytes 100kb
            r config set hash-min-template-entries 0

            set wide_pad [string repeat _ 60]
            set wide_fields {}
            for {set f 0} {$f < 100000} {incr f} {
                lappend wide_fields wf[format %05d $f]$wide_pad
            }
            r himport prepare wide {*}$wide_fields
            r himport set wide:1 wide {*}[lrepeat 100000 wv]

            # Fragment: templates with long field names, half of them deleted,
            # so defrag has cycles to run.
            set pad [string repeat _ 2000]
            set rd [redis_deferring_client]
            for {set j 0} {$j < 300} {incr j} {
                $rd himport prepare wfs$j a$j$pad b$j$pad c$j$pad
                $rd himport set wk:$j wfs$j 1 2 3
            }
            for {set j 0} {$j < 600} {incr j} { $rd read }
            $rd close
            set rd [redis_deferring_client]
            for {set j 0} {$j < 300} {incr j 2} { $rd del wk:$j }
            for {set j 0} {$j < 150} {incr j} { $rd read }
            $rd close

            set digest [debug_digest]
            catch {r config set activedefrag yes}
            if {[r config get activedefrag] eq "activedefrag yes"} {
                # Two completed cycles: the first visit of the wide template
                # gets cut, the next one resumes it. The +1 covers the ms
                # rounding of the two INFO fields.
                for {set cycle 0} {$cycle < 2} {incr cycle} {
                    set completed [expr {[s total_active_defrag_time] - [s current_active_defrag_time]}]
                    wait_for_condition 500 100 {
                        [s total_active_defrag_time] - [s current_active_defrag_time] > $completed + 1
                    } else { fail "no defrag cycle" }
                }
                r config set activedefrag no
                wait_for_defrag_stop 500 100
            }

            assert_equal $digest [debug_digest]
            assert_equal wv [r hget wide:1 wf00000$wide_pad]
            assert_equal wv [r hget wide:1 wf99999$wide_pad]
            r save ;# iterate over all data / pointers
        } {OK}
    }
    }

    test "Active defrag can't be triggered during replicaof database flush. See issue #14267" {
        start_server {tags {"repl"} overrides {save ""}} {
            set master_host [srv 0 host]
            set master_port [srv 0 port]

            start_server {overrides {save ""}} {
                set replica [srv 0 client]
                set rd [redis_deferring_client 0]

                $replica config set hz 100
                $replica config set activedefrag no
                $replica config set active-defrag-threshold-lower 5
                $replica config set active-defrag-cycle-min 65
                $replica config set active-defrag-cycle-max 75
                $replica config set active-defrag-ignore-bytes 2mb

                # add a mass of string keys
                set count 0
                for {set j 0} {$j < 500000} {incr j} {
                    $rd setrange $j 150 a

                    incr count
                    discard_replies_every $rd $count 10000 10000
                }
                assert_equal [$replica dbsize] 500000

                # create some fragmentation
                set count 0
                for {set j 0} {$j < 500000} {incr j 2} {
                    $rd del $j

                    incr count
                    discard_replies_every $rd $count 10000 10000
                }
                $rd close
                assert_equal [$replica dbsize] 250000

                catch {$replica config set activedefrag yes} e
                if {[$replica config get activedefrag] eq "activedefrag yes"} {
                    # Start replication sync which will flush the replica's database,
                    # then enable defrag to run concurrently with the database flush.
                    $replica replicaof $master_host $master_port

                    # wait for the active defrag to start working (decision once a second)
                    wait_for_condition 50 100 {
                        [s total_active_defrag_time] ne 0
                    } else {
                        after 120 ;# serverCron only updates the info once in 100ms
                        puts [$replica info memory]
                        puts [$replica info stats]
                        puts [$replica memory malloc-stats]
                        fail "defrag not started."
                    }

                    wait_for_sync $replica

                    # wait for the active defrag to stop working (db has been emptied during replication sync)
                    wait_for_defrag_stop 500 100
                    assert_equal [$replica dbsize] 0
                }
            }
        }
    } {} {defrag external:skip tsan:skip debug_defrag:skip cluster}

    start_server {tags {"defrag external:skip tsan:skip debug_defrag:skip standalone needs:debug"} overrides {save ""}} {
        if {[string match {*jemalloc*} [s mem_allocator]] && [r debug mallctl arenas.page] <= 8192} {
            test "Active defrag sparse slabs" {
                r config set hz 100
                r config set activedefrag no
                r config set active-defrag-threshold-lower 5
                r config set active-defrag-cycle-min 65
                r config set active-defrag-cycle-max 75
                r config set active-defrag-ignore-bytes 2mb
                r config set maxmemory 0

                # Fill a few hundred slabs with values of the same size, then
                # delete most of them, leaving less than one value per slab.
                # The values that are left are more than what fits in one slab,
                # but far too few to fill the slabs they are spread over.
                set n 64000
                set keep_every 300
                set val [string repeat x 80]
                set rd [redis_deferring_client]
                for {set j 0} {$j < $n} {incr j} {
                    $rd set k$j $val
                    discard_replies_every $rd [expr {$j + 1}] 1000 1000
                }
                set deleted 0
                for {set j 0} {$j < $n} {incr j} {
                    if {$j % $keep_every == 0} continue
                    $rd del k$j
                    incr deleted
                    discard_replies_every $rd $deleted 1000 1000
                }
                for {set j 0} {$j < $deleted % 1000} {incr j} { $rd read }
                $rd close
                set digest [debug_digest]

                after 120 ;# serverCron only updates the info once in 100ms
                if {$::verbose} {
                    puts "used [s allocator_allocated]"
                    puts "rss [s allocator_active]"
                    puts "frag [s allocator_frag_ratio]"
                    puts "frag_bytes [s allocator_frag_bytes]"
                }
                assert_morethan [s allocator_frag_bytes] [expr {3 * 1024 * 1024}]

                catch {r config set activedefrag yes} e
                if {[r config get activedefrag] eq "activedefrag yes"} {
                    # wait for the active defrag to start working (decision once a second).
                    # The dataset is small enough for a whole cycle to take less than
                    # a millisecond, so look at the hits rather than at the time.
                    wait_for_condition 50 100 {
                        [s active_defrag_hits] ne 0
                    } else {
                        after 120 ;# serverCron only updates the info once in 100ms
                        puts [r info memory]
                        puts [r info stats]
                        puts [r memory malloc-stats]
                        fail "defrag not started."
                    }

                    # wait for the active defrag to stop working
                    wait_for_defrag_stop 500 100

                    after 120 ;# serverCron only updates the info once in 100ms
                    if {$::verbose} {
                        puts "used [s allocator_allocated]"
                        puts "rss [s allocator_active]"
                        puts "frag [s allocator_frag_ratio]"
                        puts "frag_bytes [s allocator_frag_bytes]"
                    }
                    assert_lessthan [s allocator_frag_bytes] [expr {2 * 1024 * 1024}]
                }
                # verify the data isn't corrupted or changed
                assert_equal $digest [debug_digest]
            } {} {needs:debug}
        }
    }

    start_cluster 1 0 {tags {"defrag external:skip tsan:skip debug_defrag:skip cluster needs:debug"} overrides {appendonly yes auto-aof-rewrite-percentage 0 save "" loglevel notice}} {
        test_active_defrag "cluster"
    }

    start_server {tags {"defrag external:skip tsan:skip debug_defrag:skip standalone needs:debug"} overrides {appendonly yes auto-aof-rewrite-percentage 0 save "" loglevel notice}} {
        test_active_defrag "standalone"
    }
} ;# run_solo
