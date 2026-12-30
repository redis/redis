if {$::compression} {
    set overrides [list save "" io-threads 4 repl-compression 1 \
        repl-compression-max-latency 100 repl-ping-replica-period 60]
    start_server [list tags {repl external:skip} overrides $overrides] {
        start_server [list overrides $overrides] {
            set master [srv -1 client]
            set replica [srv 0 client]
            $replica replicaof [srv -1 host] [srv -1 port]
            wait_for_sync $replica
            wait_replica_online $master

            test {Idle replication compression does not repeatedly emit empty frames} {
                $master set compression-idle [string repeat x 1024]
                assert_equal 1 [$master wait 1 5000]
                wait_for_ofs_sync $master $replica

                # Let the catch-up flush finish before measuring idle traffic.
                after 300
                $master config resetstat
                set repl_bytes_before [status $master total_net_repl_output_bytes]
                after 500
                set repl_bytes_after [status $master total_net_repl_output_bytes]

                assert_equal $repl_bytes_before $repl_bytes_after
            }

            foreach data_type {compressible random} {
                test "Replication compression stays connected with 100 KiB $data_type values" {
                    set full_before [status $master sync_full]
                    set partial_before [status $master sync_partial_ok]
                    set rd [redis_deferring_client -1]
                    set value [string repeat x 102400]
                    set batches [expr {$data_type eq "compressible" ? 32 : 2}]

                    # Queue a burst of compressed input so the replica fills
                    # its input buffer while still having data to decompress.
                    # Bound the dataset by overwriting the same sixteen keys.
                    pause_process [srv 0 pid]
                    for {set batch 0} {$batch < $batches} {incr batch} {
                        for {set i 0} {$i < 16} {incr i} {
                            if {$data_type eq "random"} {
                                set value [randstring 102400 102400 binary]
                            }
                            $rd set compression-large-$i $value
                        }
                        for {set i 0} {$i < 16} {incr i} {
                            assert_equal OK [$rd read]
                        }
                    }
                    resume_process [srv 0 pid]
                    $rd wait 1 10000
                    set acknowledged [$rd read]
                    $rd close
                    assert_equal 1 $acknowledged
                    wait_for_ofs_sync $master $replica
                    assert_equal $full_before [status $master sync_full]
                    assert_equal $partial_before [status $master sync_partial_ok]
                    assert_equal [$master debug digest] [$replica debug digest]
                } {} {external:skip}
            }
        }
    }
    # The shared overrides enable compression and four IO threads on both servers.
    # Use separate RDB and command channels so writes can accumulate on the replica
    # while the snapshot is transferred. Delay each saved key to leave time for
    # the test's SET, and suppress periodic PINGs that could add unrelated bytes.
    start_server [list tags {repl external:skip} overrides [concat $overrides {
        repl-rdb-channel yes repl-diskless-sync yes
        rdb-key-save-delay 5000 repl-ping-replica-period 3600
    }]] {
        set master [srv 0 client]
        # These keys belong to the snapshot and make its save delay long enough
        # for the later SET to be sent over the command channel during full sync.
        populate 100 accounting-snapshot: 1000
        # Load the RDB directly from its connection and service network events
        # frequently, allowing the replica to buffer the separate command stream.
        start_server [list overrides [concat $overrides {
            repl-rdb-channel yes repl-diskless-load flushdb
            loading-process-events-interval-bytes 1024
        }]] {
            set replica [srv 0 client]
            test "Full sync reports decompressed replication buffer bytes" {
                $replica replicaof [srv -1 host] [srv -1 port]
                # Wait until the snapshot has started, so the SET below is sent
                # as buffered replication data rather than included in the RDB.
                wait_for_condition 500 10 {
                    [string match "*state=send_bulk_and_stream*" [status $master slave0]]
                } else {
                    fail "replication stream did not start"
                }
                # The master’s replication offset is a byte counter measured before compression,
                # so "offset after SET − offset before SET" gives the complete bytes sent.
                set before [status $master master_repl_offset]
                $master set accounting-payload [string repeat x 4096]
                set after [status $master master_repl_offset]
                set expected [expr {$after - $before}]

                # The completion message reports ctx->applied_offset. It should
                # count decoded bytes passed to the parser, not compressed bytes
                # consumed from the source buffer.
                set line [lindex [wait_for_log_messages 0 {
                    "*Successfully streamed replication buffer into the db*"
                } 0 1000 10] 0]
                # applied holds the value of `ctx.applied_offset`.
                assert [regexp {\(([0-9]+) bytes in total\)} $line -> applied]
                # the applied_offset should match the total bytes sent from the master.
                assert_equal $expected $applied
            }
        }
    }
}

# One master with two replicas. The first replica uses the server configuration
# of the test run, which enables replication compression. The second replica has
# io-threads 1, so it never negotiates compression. The master then has one
# replica with compression and one replica without it.
if {$::compression} {
start_server {tags {"repl network external:skip"}} {
start_server {} {
start_server {overrides {io-threads 1}} {
    set master [srv -2 client]
    set master_host [srv -2 host]
    set master_port [srv -2 port]
    set master_pid [srv -2 pid]
    set replica1 [srv -1 client]
    set replica2 [srv 0 client]

    $replica1 replicaof $master_host $master_port
    $replica2 replicaof $master_host $master_port
    wait_for_sync $replica1
    wait_for_sync $replica2
    wait_for_condition 100 100 {
        [string match "*state=online*" [status $master slave0]] &&
        [string match "*state=online*" [status $master slave1]]
    } else {
        fail "replicas are not online"
    }

    test "Mixed replicas: one replica uses compression and one does not" {
        wait_for_log_messages -1 {"*Master agreed to compression level*"} 0 100 100
        wait_for_log_messages 0 {"*Not requesting replication compression from master*"} 0 100 100
    }

    # Assert that no replica lost its link since the counters were read.
    proc assert_replicas_stay_connected {master replica1 replica2 full partial} {
        wait_for_ofs_sync $master $replica1
        wait_for_ofs_sync $master $replica2
        assert_equal $full [status $master sync_full]
        assert_equal $partial [status $master sync_partial_ok]
        assert_equal up [status $replica1 master_link_status]
        assert_equal up [status $replica2 master_link_status]
        set digest [$master debug digest]
        assert_equal $digest [$replica1 debug digest]
        assert_equal $digest [$replica2 debug digest]
    }

    test "Mixed replicas: more than 1 MB of writes in one event loop" {
        set full [status $master sync_full]
        set partial [status $master sync_partial_ok]

        # The master sleeps while 150 clients send one 15000-byte SET each,
        # so it reads all of them in one event loop iteration.
        set clients {}
        for {set i 0} {$i < 150} {incr i} {
            lappend clients [redis_deferring_client -2]
        }
        set blocker [redis_deferring_client -2]
        $blocker debug sleep 1
        after 200
        set value [string repeat x 15000]
        set i 0
        foreach c $clients {
            $c set burst:$i $value
            incr i
        }
        $blocker read
        foreach c $clients {
            assert_equal OK [$c read]
            $c close
        }
        $blocker close

        assert_replicas_stay_connected $master $replica1 $replica2 $full $partial
    }

    test "Mixed replicas: eviction" {
        set full [status $master sync_full]
        set partial [status $master sync_partial_ok]

        # Only small keys in the dataset, so that the eviction deletes many keys.
        $master flushall
        $master config set maxmemory-policy allkeys-lru
        for {set i 0} {$i < 3000} {incr i} {
            $master set evict:$i [string repeat x 1000]
        }
        wait_for_ofs_sync $master $replica1
        wait_for_ofs_sync $master $replica2
        set evicted [status $master evicted_keys]
        # The limit is 2 MB below the used memory, so the master evicts about
        # 2000 keys. It continues the eviction from the event loop while the
        # replicas receive the deletions.
        $master config set maxmemory [expr {[status $master used_memory] - 2000000}]
        for {set i 0} {$i < 50} {incr i} {
            $master set trigger:$i x
        }
        wait_for_condition 100 50 {
            [status $master evicted_keys] - $evicted >= 1000
        } else {
            fail "master did not evict keys"
        }
        $master config set maxmemory 0

        assert_replicas_stay_connected $master $replica1 $replica2 $full $partial
    }

    test "Mixed replicas: shutdown with pending writes" {
        # One write with 400 SET commands and SHUTDOWN, so the master has
        # replication data to send when it shuts down.
        set rd [redis_deferring_client -2]
        set buf ""
        set value [string repeat y 1000]
        for {set i 0} {$i < 400} {incr i} {
            append buf [format_command set shutdown:$i $value]
        }
        append buf [format_command shutdown nosave now]
        $rd write $buf
        $rd flush
        wait_for_condition 100 100 {
            ![process_is_alive $master_pid]
        } else {
            fail "master did not shut down"
        }
        catch {$rd close}
        # A replica reports the lost link after it read all that the master sent.
        wait_for_condition 100 100 {
            [status $replica1 master_link_status] eq "down" &&
            [status $replica2 master_link_status] eq "down"
        } else {
            fail "replicas did not detect the master shutdown"
        }
        assert_equal 0 [count_log_message -1 "decompress error"]
        assert_equal 0 [count_log_message 0 "decompress error"]
    }
}
}
}
}
