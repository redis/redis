# The primary of a replica changes while the replica applies a full sync. If the
# replica has received everything it needs, it must finish the full sync first,
# and then connect to the new primary.

# Start a full sync of node $replica with node 0, and return while the replica
# is loading the RDB, or streaming the accumulated buffer to the db. Each of the
# 50 keys, and then each 16kb of the buffer, takes 100ms until the test changes
# key-load-delay.
proc start_slow_full_sync {replica rdbchannel diskless_load phase} {
    populate 50 "{06S}key" 1000
    R $replica config set repl-diskless-load $diskless_load
    R $replica config set key-load-delay 100000
    R $replica cluster replicate [R 0 cluster myid]
    wait_for_condition 100 100 {
        [s -$replica loading] eq 1 || [s -$replica async_loading] eq 1
    } else {
        fail "Replica didn't start loading the RDB"
    }

    # Write during the load. With rdb channel replication the replica buffers
    # the writes, so it doesn't matter that they are larger than the backlog.
    populate [expr {$rdbchannel ? 3000 : 10}] "{06S}new" 1000
    if {$rdbchannel} {
        wait_for_condition 100 50 {
            [s -$replica total_net_repl_input_bytes] > 3000000
        } else {
            fail "Replica didn't receive the writes"
        }
    }

    if {$phase eq "streaming the buffer"} {
        wait_for_log_messages -$replica {"*Starting to stream replication buffer*"} 0 1000 10
    }
}

# Node 1 takes the place of node 0, and node 2 follows node 1.
proc change_primary {} {
    R 1 cluster failover takeover
    wait_for_condition 100 50 {
        [s -2 master_port] eq [srv -1 port]
    } else {
        fail "Node 2 didn't follow node 1"
    }
}

proc wait_for_sync_with_new_primary {} {
    wait_for_condition 100 100 {
        [s -2 master_link_status] eq {up} && [s -1 connected_slaves] == 1
    } else {
        fail "Node 2 didn't sync with node 1"
    }
    wait_for_ofs_sync [Rn 1] [Rn 2]
    assert_equal [R 1 debug digest] [R 2 debug digest]
}

proc test_primary_change {rdbchannel phase} {
    test "Primary changes while $phase - rdbchannel=$rdbchannel" {
        start_slow_full_sync 2 $rdbchannel disabled $phase
        wait_for_ofs_sync [Rn 0] [Rn 1]

        # Node 0 forgets node 1, so it doesn't notice the change and still
        # accepts writes. Node 2 must not apply them, or it needs another full
        # sync. It drops PINGs, as the ones from node 0 would make it forget
        # node 1 too.
        R 2 debug drop-cluster-packet-filter 0
        R 0 cluster forget [R 1 cluster myid]
        change_primary
        R 0 set "{06S}lost" 1

        # Node 2 isn't connected to node 1 until it has applied everything.
        if {$rdbchannel && $phase eq "loading the RDB"} {
            R 2 config set key-load-delay 20000
            wait_for_log_messages -2 {"*Starting to stream replication buffer*"} 0 1000 10
        }
        assert_equal down [s -2 master_link_status]
        assert_equal {} [s -2 master_link_up_since_seconds]
        assert_not_equal connected [lindex [R 2 role] 3]
        if {$phase eq "streaming the buffer"} {
            wait_for_condition 100 50 {
                [s -2 master_link_down_since_seconds] >= 2
            } else {
                fail "Node 2 didn't count the link down time"
            }
            assert_morethan_equal [s -2 total_disconnect_time_sec] 2
        }
        R 2 config set key-load-delay 0

        wait_for_sync_with_new_primary
        if {$phase eq "streaming the buffer"} {
            assert_morethan_equal [s -2 total_disconnect_time_sec] 2
        }
        assert_equal 0 [s -1 sync_full]
        assert_equal 1 [s -2 master_total_sync_attempts]
        verify_log_message -2 "*Will connect to MASTER*" 0
    }
}

proc test_diskless_load {rdbchannel diskless_load} {
    test "Primary changes during a diskless load - rdbchannel=$rdbchannel, diskless-load=$diskless_load" {
        start_slow_full_sync 2 $rdbchannel $diskless_load "loading the RDB"
        wait_for_ofs_sync [Rn 0] [Rn 1]
        pause_process [srv 0 pid]
        change_primary
        # Node 2 must not start a sync with node 1 in the middle of the load.
        after 500
        R 2 config set key-load-delay 0
        wait_for_sync_with_new_primary
        verify_log_message -2 "*Will connect to MASTER*" 0
        assert_equal 1 [s -2 master_current_sync_attempts]
        assert_equal 1 [s -2 master_total_sync_attempts]
        resume_process [srv 0 pid]
    }
}

proc test_diskless_load_hung_primary {} {
    test "Primary hangs and changes during a diskless load of a huge value" {
        # Slot 0 comes first in the RDB. Its keys take 3 seconds to load, and
        # node 2 processes no events before it has read a part of the huge value.
        populate 50 "{06S}key" 1000
        R 0 set huge [string repeat A 20000000]
        R 2 config set repl-diskless-load flushdb
        R 2 config set key-load-delay 60000
        R 2 config set loading-process-events-interval-bytes 100000
        wait_for_ofs_sync [Rn 0] [Rn 1]
        set sent [s 0 total_net_repl_output_bytes]
        R 2 cluster replicate [R 0 cluster myid]

        # Node 0 hangs when it has sent only a part of the value, and node 1
        # takes its place. Node 2 must not wait for the rest of the value.
        wait_for_condition 500 10 {
            [s 0 total_net_repl_output_bytes] > $sent + 1000000
        } else {
            fail "Node 0 didn't send a part of the value"
        }
        pause_process [srv 0 pid]
        R 1 cluster failover takeover
        set start [clock seconds]
        wait_for_sync_with_new_primary
        assert_lessthan [expr {[clock seconds] - $start}] 30
        resume_process [srv 0 pid]
    }
}

proc test_link_down_time {} {
    test "Link down time is right if the primary changes twice during a full sync" {
        # Node 2 loses the link with node 0, and needs a full sync.
        R 2 cluster replicate [R 0 cluster myid]
        wait_for_condition 100 50 {
            [s -2 master_link_status] eq {up}
        } else {
            fail "Node 2 didn't sync with node 0"
        }
        populate 50 "{06S}key" 1000
        R 2 config set key-load-delay 200000
        R 0 debug change-repl-id
        set start [clock seconds]
        R 0 client kill type replica
        wait_for_condition 100 50 {
            [s -2 loading] eq 1 && [s -2 master_link_down_since_seconds] >= 2 &&
            [s -1 master_link_status] eq {up}
        } else {
            fail "Node 2 didn't start loading the RDB"
        }

        # During the load it is the time since the link went down.
        change_primary
        assert_morethan_equal [s -2 master_link_down_since_seconds] 2
        after 2000
        wait_for_condition 100 50 {
            [s 0 master_link_status] eq {up}
        } else {
            fail "Node 0 didn't sync with node 1"
        }
        R 0 cluster failover takeover
        wait_for_condition 100 50 {
            [s -2 master_port] eq [srv 0 port]
        } else {
            fail "Node 2 didn't follow node 0"
        }

        # Node 0 hangs, so node 2 can't connect to it when the load ends. Then it
        # is the time since the first change, as node 2 has the data until then.
        pause_process [srv 0 pid]
        set total [s -2 total_disconnect_time_sec]
        R 2 config set key-load-delay 0
        wait_for_condition 100 50 {
            [s -2 loading] eq 0
        } else {
            fail "Node 2 didn't finish the load"
        }
        assert_equal down [s -2 master_link_status]
        assert_morethan_equal [s -2 master_link_down_since_seconds] 2
        assert_morethan_equal [s -2 total_disconnect_time_sec] $total
        resume_process [srv 0 pid]
        wait_for_condition 100 100 {
            [s -2 master_link_status] eq {up}
        } else {
            fail "Node 2 didn't sync with node 0"
        }

        # The total has all of the time once.
        set elapsed [expr {[clock seconds] - $start}]
        assert_morethan_equal [s -2 total_disconnect_time_sec] [expr {$elapsed - 2}]
        assert_lessthan_equal [s -2 total_disconnect_time_sec] [expr {$elapsed + 1}]
    }
}

proc test_debug_reload {} {
    test "Primary changes during DEBUG RELOAD while receiving the RDB" {
        populate 50 "{06S}key" 1000
        R 2 cluster replicate [R 0 cluster myid]
        wait_for_condition 100 50 {
            [s -2 master_link_status] eq {up}
        } else {
            fail "Node 2 didn't sync with node 0"
        }

        # Node 0 sends the next RDB slowly.
        R 0 config set rdb-key-save-delay 200000
        R 0 debug change-repl-id
        R 2 client kill type master
        wait_for_condition 100 50 {
            [s -2 master_sync_in_progress] eq 1 && [s -2 loading] eq 0
        } else {
            fail "Node 2 isn't receiving the RDB"
        }
        R 2 config set key-load-delay 60000
        set rd [redis_deferring_client -2]
        $rd debug reload
        wait_for_condition 100 50 {
            [s -2 loading] eq 1
        } else {
            fail "Node 2 didn't start the reload"
        }

        # Node 2 isn't applying this sync yet, so it cancels it.
        pause_process [srv 0 pid]
        change_primary
        R 2 config set key-load-delay 0
        assert_equal OK [$rd read]
        wait_for_sync_with_new_primary
        assert_equal 0 [count_log_message -2 "Will connect to MASTER"]
        $rd close
        resume_process [srv 0 pid]
    }
}

proc test_shard_change {rdbchannel phase} {
    test "Replica moved to another shard while $phase drops the old data - rdbchannel=$rdbchannel" {
        start_slow_full_sync 4 $rdbchannel disabled $phase

        # Node 1 takes the only slot of node 0, so nodes 0 and 4 become replicas
        # of node 1. It doesn't start a full sync with them for now.
        R 1 config set repl-diskless-sync-delay 1000
        R 1 cluster setslot 0 importing [R 0 cluster myid]
        R 1 cluster setslot 0 node [R 1 cluster myid]
        wait_for_condition 100 50 {
            [s -4 master_port] eq [srv -1 port]
        } else {
            fail "Node 4 didn't follow node 1"
        }

        # Node 1 fails. Node 4 only has the data of node 0, so it can't take the
        # place of node 1.
        pause_process [srv -1 pid]
        R 4 config set key-load-delay 0
        wait_for_log_messages -4 {
            "*Currently unable to failover: Disconnected from master for longer than allowed*"
            "*Start of election*"
        } 0 1000 50
        assert_equal 0 [count_log_message -4 "Start of election"]

        resume_process [srv -1 pid]
        R 1 config set repl-diskless-sync-delay 0
        wait_for_condition 100 100 {
            [s -4 master_link_status] eq {up} && [s -1 connected_slaves] == 2
        } else {
            fail "Node 4 didn't sync with node 1"
        }
        wait_for_ofs_sync [Rn 1] [Rn 4]
        assert_equal [R 1 debug digest] [R 4 debug digest]
        verify_log_message -4 "*Will connect to MASTER*" 0
    }
}

# Node 0 only has slot 0, the other primaries have the rest.
proc one_slot_allocation {masters} {
    R 0 cluster addslots 0
    R 1 cluster addslotsrange 1 5000
    R 2 cluster addslotsrange 5001 10000
    R 3 cluster addslotsrange 10001 16383
}

set options {tags {external:skip cluster} overrides {
    repl-backlog-size 256kb rdbcompression no loading-process-events-interval-bytes 1024
}}

foreach {rdbchannel phase} {
    no  "loading the RDB"
    yes "loading the RDB"
    yes "streaming the buffer"
} {
    dict set options overrides repl-rdb-channel $rdbchannel
    # Node 2 is an empty primary until the test makes it a replica.
    start_cluster 1 1 $options [list test_primary_change $rdbchannel $phase] \
        continuous_slot_allocation default_replica_allocation 3
}

foreach {rdbchannel diskless_load} {
    no  flushdb
    yes swapdb
} {
    dict set options overrides repl-rdb-channel $rdbchannel
    start_cluster 1 1 $options [list test_diskless_load $rdbchannel $diskless_load] \
        continuous_slot_allocation default_replica_allocation 3
}

dict set options overrides repl-rdb-channel no
foreach test {test_diskless_load_hung_primary test_link_down_time test_debug_reload} {
    start_cluster 1 1 $options $test continuous_slot_allocation default_replica_allocation 3
}

dict set options overrides cluster-node-timeout 1000
foreach {rdbchannel phase} {
    no  "loading the RDB"
    yes "loading the RDB"
    yes "streaming the buffer"
} {
    dict set options overrides repl-rdb-channel $rdbchannel
    # Node 4 is an empty primary until the test makes it a replica.
    start_cluster 4 0 $options [list test_shard_change $rdbchannel $phase] \
        one_slot_allocation default_replica_allocation 5
}
