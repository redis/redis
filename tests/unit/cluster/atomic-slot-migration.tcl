set ::slot_prefixes [dict create \
    0 "{06S}" \
    1 "{Qi}" \
    2 "{5L5}" \
    3 "{4Iu}" \
    4 "{4gY}" \
    5 "{460}" \
    6 "{1Y7}" \
    7 "{1LV}" \
    101 "{1j2}" \
    102 "{75V}" \
    103 "{bno}" \
    5462 "{450}"\
    5463 "{4dY}"\
    6000 "{4L7}" \
    6001 "{4YV}" \
    6002 "{0bx}" \
    6003 "{AJ}" \
    6004 "{of}" \
    16383 "{6ZJ}" \
]

# Helper functions
proc get_port {node_id} {
    if {$::tls} {
        return [lindex [R $node_id config get tls-port] 1]
    } else {
        return [lindex [R $node_id config get port] 1]
    }
}

# return the prefix for the given slot
proc slot_prefix {slot} {
    return [dict get $::slot_prefixes $slot]
}

# return a key for the given slot
proc slot_key {slot {suffix ""}} {
    return "[slot_prefix $slot]$suffix"
}

# Populate a slot with keys
# TODO: Consider merging with populate()
proc populate_slot {num args} {
    # Default values
    set prefix "key:"
    set size 3
    set idx 0
    set prints false
    set expires 0
    set slot -1

    # Parse named arguments
    foreach {key value} $args {
        switch -- $key {
            -prefix { set prefix $value }
            -size { set size $value }
            -idx { set idx $value }
            -prints { set prints $value }
            -expires { set expires $value }
            -slot { set slot $value }
            default { error "Unknown option: $key" }
        }
    }

    # If slot is specified, use slot prefix from table
    if {$slot >= 0} {
        if {[dict exists $::slot_prefixes $slot]} {
            set prefix [dict get $::slot_prefixes $slot]
        } else {
            error "Slot $slot not supported in slot_prefixes table, add it manually"
        }
    }

    R $idx deferred 1
    if {$num > 16} {set pipeline 16} else {set pipeline $num}
    set val [string repeat A $size]
    for {set j 0} {$j < $pipeline} {incr j} {
        if {$expires > 0} {
            R $idx set $prefix$j $val ex $expires
        } else {
            R $idx set $prefix$j $val
        }
        if {$prints} {puts $j}
    }
    for {} {$j < $num} {incr j} {
        if {$expires > 0} {
            R $idx set $prefix$j $val ex $expires
        } else {
            R $idx set $prefix$j $val
        }
        R $idx read
        if {$prints} {puts $j}
    }
    for {set j 0} {$j < $pipeline} {incr j} {
        R $idx read
        if {$prints} {puts $j}
    }
    R $idx deferred 0
}

proc failover_and_wait_for_done {node_id {failover_arg ""}} {
    set max_attempts 5
    for {set attempt 1} {$attempt <= $max_attempts} {incr attempt} {
        if {$failover_arg eq ""} {
            R $node_id cluster failover
        } else {
            R $node_id cluster failover $failover_arg
        }

        set completed 1
        wait_for_condition 1000 10 {
            [string match "*master*" [R $node_id role]]
        } else {
            set completed 0
        }

        if {$completed} {
            wait_for_cluster_propagation
            return
        }
    }
    fail "Failover did not complete after $max_attempts attempts for node $node_id"
}

# Return 1 if the given node owns every slot in the range, from that node's own
# view of the cluster. CLUSTER SLOTS reports one range per owner, so a node that
# owns the whole range covers it with a single entry.
proc node_owns_slots {node_id start_slot end_slot} {
    set myid [R $node_id cluster myid]
    foreach range [R $node_id cluster slots] {
        lassign $range start end node
        if {[lindex $node 2] eq $myid && $start <= $start_slot && $end_slot <= $end} {
            return 1
        }
    }
    return 0
}

# Move a slot range to a node, unless it owns all of it already. A range split
# across owners is left to the server, which rejects the import with "slots
# belong to different source nodes".
proc ensure_node_owns_slots {node_id start_slot end_slot} {
    if {![node_owns_slots $node_id $start_slot $end_slot]} {
        set task_id [R $node_id CLUSTER MIGRATION IMPORT $start_slot $end_slot]
        wait_for_condition 1000 10 {
            [string match {*completed*} [migration_status $node_id $task_id state]]
        } else {
            fail "could not move slots $start_slot-$end_slot to node $node_id -
                 ([migration_status $node_id $task_id state]
                  [migration_status $node_id $task_id last_error])"
        }
    }
    # $node_id reaching "completed" only reflects its own view; wait for the source to
    # settle and the topology change to propagate cluster-wide before callers rely on it.
    wait_for_asm_done
}

proc migration_status {node_id task_id field} {
    set status [R $node_id CLUSTER MIGRATION STATUS ID $task_id]

    # STATUS ID returns single task, so get first element
    if {[llength $status] == 0} {
        return ""
    }

    set task_status [lindex $status 0]
    set field_value ""

    # Parse the key-value pairs in the task
    for {set i 0} {$i < [llength $task_status]} {incr i 2} {
        set key [lindex $task_status $i]
        set value [lindex $task_status [expr $i + 1]]

        if {$key eq $field} {
            set field_value $value
            break
        }
    }

    return $field_value
}

# Setup slot migration test with keys and delay, then start migration
# Returns the task_id for the migration
proc setup_slot_migration_with_delay {src_node dst_node start_slot end_slot {keys 2} {delay 1000000}} {
    # This populates the range on src_node and imports it to dst_node, so the
    # range has to be on src_node to begin with.
    ensure_node_owns_slots $src_node $start_slot $end_slot

    # Two keys on the start slot
    populate_slot $keys -idx $src_node -slot $start_slot

    # we set a delay to ensure migration takes time for testing,
    # with default parameters, two keys cost 2s to save
    R $src_node config set rdb-key-save-delay $delay

    # migrate slot range from src_node to dst_node
    set task_id [R $dst_node CLUSTER MIGRATION IMPORT $start_slot $end_slot]
    wait_for_condition 2000 10 {
        [string match {*send-bulk-and-stream*} [migration_status $src_node $task_id state]]
    } else {
        fail "ASM task did not start"
    }

    return $task_id
}

# Helper function to clear module internal event logs
proc clear_module_event_log {} {
    for {set i 0} {$i < $::cluster_master_nodes + $::cluster_replica_nodes} {incr i} {
        R $i asm.clear_event_log
    }
}

proc reset_default_trim_method {} {
    for {set i 0} {$i < $::cluster_master_nodes + $::cluster_replica_nodes} {incr i} {
        R $i debug asm-trim-method default
    }
}

# Return an INFO `streams` per-cgroup histogram (e.g. stream_distrib_cgroups_pel) for a
# node's db (e.g. "1=1,4=1"), or "" if absent.
proc stream_cgroups_hist {node_id metric {dbnum 0}} {
    foreach line [split [R $node_id info streams] "\n"] {
        set line [string trim $line "\r"]
        if {[regexp "^db${dbnum}_${metric}:(.*)$" $line -> val]} { return $val }
    }
    return ""
}
proc stream_pel_hist {node_id {dbnum 0}} { return [stream_cgroups_hist $node_id stream_distrib_cgroups_pel $dbnum] }

start_cluster 3 3 {tags {external:skip cluster} overrides {cluster-node-timeout 60000 cluster-allow-replica-migration no}} {
    foreach trim_method {"active" "bg"} {
        test "Simple slot migration (trim method: $trim_method)" {
            R 0 debug asm-trim-method $trim_method
            R 3 debug asm-trim-method $trim_method

            set slot0_key [slot_key 0 mykey]
            R 0 set $slot0_key "a"
            set slot1_key [slot_key 1 mykey]
            R 0 set $slot1_key "b"
            set slot101_key [slot_key 101 mykey]
            R 0 set $slot101_key "c"
            # Exercise both command-format (string) and RESTORE (small list) migration.
            R 0 bless set $slot0_key no-evict
            set protected_list [slot_key 0 protected-list]
            R 0 rpush $protected_list a b
            R 0 bless set $protected_list no-evict
            # 4 keys cost 4s to save
            R 0 config set rdb-key-save-delay 1000000

            # load a function
            R 0 function load {#!lua name=test1
                    redis.register_function('test1', function() return 'hello1' end)
            }

            # migrate slot 0-100 to R 1
            set task_id [R 1 CLUSTER MIGRATION IMPORT 0 100]
            # migration is start, and in accumulating buffer stage
            wait_for_condition 1000 50 {
                [string match {*send-bulk-and-stream*} [migration_status 0 $task_id state]] &&
                [string match {*accumulate-buffer*} [migration_status 1 $task_id state]]
            } else {
                fail "ASM task did not start"
            }

            # append 99 times during migration
            for {set i 0} {$i < 99} {incr i} {
                R 0 multi
                R 0 append $slot0_key "a"
                R 0 exec
                R 0 append $slot1_key "b"
                R 0 append $slot101_key "c"
            }

            # wait until migration of 0-100 successful
            wait_for_asm_done

            # verify task state became completed
            assert_equal "completed" [migration_status 0 $task_id state]
            assert_equal "completed" [migration_status 1 $task_id state]

            # the appended 99 times should also be migrated
            assert_equal [string repeat a 100] [R 1 get $slot0_key]
            assert_equal [string repeat b 100] [R 1 get $slot1_key]

            # function should be migrated
            assert_equal [R 0 function dump] [R 1 function dump]
            # the slave should also get the data
            wait_for_ofs_sync [Rn 1] [Rn 4]

            R 4 readonly
            assert_equal [string repeat a 100] [R 4 get $slot0_key]
            assert_equal [string repeat b 100] [R 4 get $slot1_key]
            assert_equal [R 0 function dump] [R 4 function dump]

            foreach node {1 4} {
                assert_equal {NO-EVICT} [R $node bless get $slot0_key]
                assert_equal {NO-EVICT} [R $node bless get $protected_list]
                assert_equal {} [R $node bless get $slot1_key]
                assert_equal {a b} [R $node lrange $protected_list 0 -1]
                assert_equal 2 [llength [lindex [R $node bless scan 0 no-evict] 1]]
            }

            # verify key that was not in the slot range is not migrated
            assert_equal [string repeat c 100] [R 0 get $slot101_key]
            # verify changes in replica
            wait_for_ofs_sync [Rn 0] [Rn 3]
            R 3 readonly
            assert_equal [string repeat c 100] [R 3 get $slot101_key]

            # cleanup
            R 0 config set rdb-key-save-delay 0
            R 0 flushall
            R 0 function flush
            R 1 flushall
            R 1 function flush
            R 0 CLUSTER MIGRATION IMPORT 0 100
            wait_for_asm_done
        }
    }

}

# Skip most of the tests when running under valgrind since it is hard to
# stabilize tests under valgrind.
if {!$::valgrind} {
start_cluster 3 3 {tags {external:skip cluster} overrides {cluster-node-timeout 60000 cluster-allow-replica-migration no}} {
    test "Test CLUSTER MIGRATION IMPORT input validation" {
        # invalid arguments
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION IMPORT}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION IMPORT 100}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION IMPORT 100 200 300}
        assert_error {*unknown argument*} {R 0 CLUSTER MIGRATION UNKNOWN 1 2}

        # invalid slot range
        assert_error {*greater than end slot number*} {R 0 CLUSTER MIGRATION IMPORT 200 100}
        assert_error {*greater than end slot number*} {R 0 CLUSTER MIGRATION IMPORT 100 200 201 150}
        assert_error {*out of range slot*} {R 0 CLUSTER MIGRATION IMPORT 17000 18000}
        assert_error {*out of range slot*} {R 0 CLUSTER MIGRATION IMPORT 14000 18000}
        assert_error {*out of range slot*} {R 0 CLUSTER MIGRATION IMPORT 0 16384}
        assert_error {*out of range slot*} {R 0 CLUSTER MIGRATION IMPORT 0 -1}
        assert_error {*out of range slot*} {R 0 CLUSTER MIGRATION IMPORT -1 2}
        assert_error {*out of range slot*} {R 0 CLUSTER MIGRATION IMPORT -2 -1}
        assert_error {*out of range slot*} {R 0 CLUSTER MIGRATION IMPORT 10 a}
        assert_error {*out of range slot*} {R 0 CLUSTER MIGRATION IMPORT sd sd}
        assert_error {*already the owner of the slot*} {R 0 CLUSTER MIGRATION IMPORT 100 200}
    }

    test "Test CLUSTER MIGRATION CANCEL input validation" {
        # invalid arguments
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION CANCEL}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION CANCEL ID}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION CANCEL ID 12345 EXTRAARG}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION CANCEL ALL EXTRAARG}
        assert_error {*unknown argument*} {R 0 CLUSTER MIGRATION CANCEL UNKNOWNARG}
        assert_error {*unknown argument*} {R 0 CLUSTER MIGRATION CANCEL abc def}
        # empty string id should not cancel any task
        assert_equal 0 [R 0 CLUSTER MIGRATION CANCEL ID ""]
    }

    test "Test CLUSTER MIGRATION STATUS input validation" {
        # invalid arguments
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION STATUS}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION STATUS ID}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION STATUS ID id EXTRAARG}
        assert_error {*wrong number of arguments*} {R 0 CLUSTER MIGRATION STATUS ALL EXTRAARG}
        assert_error {*unknown argument*} {R 0 CLUSTER MIGRATION STATUS ABC DEF}
        assert_error {*unknown argument*} {R 0 CLUSTER MIGRATION STATUS UNKNOWNARG}
        # empty string id should not list any task
        assert_equal {} [R 0 CLUSTER MIGRATION STATUS ID ""]
    }

    test "Test TRIMSLOTS input validation" {
        # Wrong number of arguments
        assert_error {*wrong number of arguments*} {R 0 TRIMSLOTS}
        assert_error {*wrong number of arguments*} {R 0 TRIMSLOTS RANGES}
        assert_error {*wrong number of arguments*} {R 0 TRIMSLOTS RANGES 1}
        assert_error {*wrong number of arguments*} {R 0 TRIMSLOTS RANGES 2 100}
        assert_error {*wrong number of arguments*} {R 0 TRIMSLOTS RANGES 17000 1}
        assert_error {*wrong number of arguments*} {R 0 TRIMSLOTS RANGES abc}

        # Missing ranges argument
        assert_error {*missing ranges argument*} {R 0 TRIMSLOTS UNKNOWN 1 100 200}

        # Invalid number of ranges
        assert_error {*invalid number of ranges*} {R 0 TRIMSLOTS RANGES 0 1 1}
        assert_error {*invalid number of ranges*} {R 0 TRIMSLOTS RANGES -1 2 2}
        assert_error {*invalid number of ranges*} {R 0 TRIMSLOTS RANGES 17000 1 2}
        assert_error {*invalid number of ranges*} {R 0 TRIMSLOTS RANGES 2 100 200 300}

        # Invalid slot numbers
        assert_error {*out of range slot*} {R 0 TRIMSLOTS RANGES 1 -1 0}
        assert_error {*out of range slot*} {R 0 TRIMSLOTS RANGES 1 -2 -1}
        assert_error {*out of range slot*} {R 0 TRIMSLOTS RANGES 1 0 16384}
        assert_error {*out of range slot*} {R 0 TRIMSLOTS RANGES 1 abc def}
        assert_error {*out of range slot*} {R 0 TRIMSLOTS RANGES 1 100 abc}

        # Start slot greater than end slot
        assert_error {*greater than end slot number*} {R 0 TRIMSLOTS RANGES 1 200 100}
    }

    test "Test IMPORT not allowed on replica" {
        assert_error {* not allowed on replica*} {R 4 CLUSTER MIGRATION IMPORT 100 200}
    }

    test "Test IMPORT not allowed during manual migration" {
        set dst_id [R 1 CLUSTER MYID]

        # Set a slot to IMPORTING
        R 0 CLUSTER SETSLOT 15000 IMPORTING $dst_id
        assert_error {*must be STABLE to start*slot migration*} {R 0 CLUSTER MIGRATION IMPORT 100 200}
        # Revert the change
        R 0 CLUSTER SETSLOT 15000 STABLE

        # Same test with setting a slot to MIGRATING
        R 0 CLUSTER SETSLOT 5000 MIGRATING $dst_id
        assert_error {*must be STABLE to start*slot migration*} {R 0 CLUSTER MIGRATION IMPORT 100 200}
        # Revert the change
        R 0 CLUSTER SETSLOT 5000 STABLE
    }

    test "Test IMPORT not allowed if the node is already the owner" {
        assert_error {*already the owner of the slot*} {R 0 CLUSTER MIGRATION IMPORT 100 100}
    }

    test "Test IMPORT not allowed for a slot without an owner" {
        # Slot will have no owner
        R 0 CLUSTER DELSLOTS 5000

        assert_error {*slot has no owner: 5000*} {R 0 CLUSTER MIGRATION IMPORT 5000 5000}

        # Revert the change
        R 0 CLUSTER ADDSLOTS 5000
    }

    test "Test IMPORT not allowed if slot ranges belong to different nodes" {
        assert_error {*slots belong to different source nodes*} {R 0 CLUSTER MIGRATION IMPORT 7000 15000}
        assert_error {*slots belong to different source nodes*} {R 0 CLUSTER MIGRATION IMPORT 7000 8000 14000 15000}
    }

    test "Test IMPORT not allowed if slot is given multiple times" {
        assert_error {*Slot*specified multiple times*} {R 0 CLUSTER MIGRATION IMPORT 7000 8000 8000 9000}
        assert_error {*Slot*specified multiple times*} {R 0 CLUSTER MIGRATION IMPORT 7000 8000 7900 9000}
    }

    test "Test CLUSTER MIGRATION STATUS ALL lists all tasks" {
        # Create 3 completed tasks
        R 0 CLUSTER MIGRATION IMPORT 7000 7001
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 7002 7003
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 7004 7005
        wait_for_asm_done

        # Get node IDs for verification
        set node0_id [R 0 cluster myid]
        set node1_id [R 1 cluster myid]

        # Verify CLUSTER MIGRATION STATUS ALL reply from both nodes
        foreach node_idx {0 1} {
            set tasks [R $node_idx CLUSTER MIGRATION STATUS ALL]
            assert_equal 3 [llength $tasks]

            for {set i 0} {$i < 3} {incr i} {
                set task [lindex $tasks $i]

                # Verify field order
                set expected_fields {id slots source dest operation state
                                    last_error retries create_time start_time
                                    end_time write_pause_ms phase snapshot_progress_perc
                                    incremental_progress_perc snapshot_total_keys
                                    snapshot_processed_keys incremental_lag_bytes}
                for {set j 0} {$j < [llength $expected_fields]} {incr j} {
                    set expected_field [lindex $expected_fields $j]
                    set actual_field [lindex $task [expr $j * 2]]
                    assert_equal $expected_field $actual_field
                }

                # Verify basic fields
                assert_equal "completed" [dict get $task state]
                assert_equal "" [dict get $task last_error]
                assert_equal 0 [dict get $task retries]
                assert {[dict get $task write_pause_ms] >= 0}

                # Verify operation based on node
                if {$node_idx == 0} {
                    assert_equal "import" [dict get $task operation]
                } else {
                    assert_equal "migrate" [dict get $task operation]
                }

                # Verify node IDs (all tasks: node1 -> node0)
                assert_equal $node1_id [dict get $task source]
                assert_equal $node0_id [dict get $task dest]

                # Verify timestamps exist and are reasonable
                set create_time [dict get $task create_time]
                set start_time [dict get $task start_time]
                set end_time [dict get $task end_time]
                assert {$create_time > 0}
                assert {$start_time >= $create_time}
                assert {$end_time >= $start_time}

                # Verify specific slot ranges for each task
                set slots [dict get $task slots]
                if {$i == 0} {
                    assert_equal "7004-7005" $slots
                } elseif {$i == 1} {
                    assert_equal "7002-7003" $slots
                } elseif {$i == 2} {
                    assert_equal "7000-7001" $slots
                }
            }
        }

        # cleanup
        R 1 CLUSTER MIGRATION IMPORT 7000 7005
        wait_for_asm_done
    }

    test "Test IMPORT not allowed if there is an overlapping import" {
        # Let slot migration take long time, so that we can test overlapping import
        R 1 config set rdb-key-save-delay 1000000
        R 1 set tag22273 tag22273 ;# slot hash is 7000
        R 1 set tag9283 tag9283 ;# slot hash is 8000

        set task_id [R 0 CLUSTER MIGRATION IMPORT 7000 8000]
        assert_error {*overlapping import exists*} {R 0 CLUSTER MIGRATION IMPORT 8000 9000}
        assert_error {*overlapping import exists*} {R 0 CLUSTER MIGRATION IMPORT 7500 8500}
        assert_error {*overlapping import exists*} {R 0 CLUSTER MIGRATION IMPORT 6000 7000}
        assert_error {*overlapping import exists*} {R 0 CLUSTER MIGRATION IMPORT 6500 7500}

        wait_for_condition 1000 50 {
            [string match {*completed*} [migration_status 0 $task_id state]] &&
            [string match {*completed*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not start"
        }
        assert_equal "tag22273" [R 0 get tag22273]
        assert_equal "tag9283" [R 0 get tag9283]
        R 1 config set rdb-key-save-delay 0

        # revert the migration
        R 1 CLUSTER MIGRATION IMPORT 7000 8000
        wait_for_asm_done
    }

    test "Test IMPORT with unsorted and adjacent ranges" {
        # Redis should sort and merge adjacent ranges
        # Adjacent means: prev.end + 1 == next.start
        # e.g. 7000-7001 7002-7003 7004-7005  =>  7000-7005

        # Test with adjacent ranges
        set task_id [R 0 CLUSTER MIGRATION IMPORT 7000 7001 7002 7100]
        wait_for_asm_done
        # verify migration is successfully completed on both nodes
        assert_equal "completed" [migration_status 0 $task_id state]
        assert_equal "completed" [migration_status 1 $task_id state]
        # verify slot ranges are merged correctly
        assert_equal "7000-7100" [migration_status 0 $task_id slots]
        assert_equal "7000-7100" [migration_status 1 $task_id slots]

        # Test with unsorted and adjacent ranges
        set task_id [R 1 CLUSTER MIGRATION IMPORT 7050 7051 7010 7049 7000 7005]
        wait_for_asm_done
        # verify migration is successfully completed on both nodes
        assert_equal "completed" [migration_status 0 $task_id state]
        assert_equal "completed" [migration_status 1 $task_id state]
        # verify slot ranges are merged correctly
        assert_equal "7000-7005 7010-7051" [migration_status 0 $task_id slots]
        assert_equal "7000-7005 7010-7051" [migration_status 1 $task_id slots]

        # Another test with unsorted and adjacent ranges
        set task_id [R 1 CLUSTER MIGRATION IMPORT 7007 7007 7008 7009 7006 7006]
        wait_for_asm_done
        # verify migration is successfully completed on both nodes
        assert_equal "completed" [migration_status 0 $task_id state]
        assert_equal "completed" [migration_status 1 $task_id state]
        # verify slot ranges are merged correctly
        assert_equal "7006-7009" [migration_status 0 $task_id slots]
        assert_equal "7006-7009" [migration_status 1 $task_id slots]
    }

    test "Simple slot migration with write load" {
        # Perform slot migration while traffic is on and verify data consistency.
        # Trimming is disabled on source nodes so, we can compare the dbs after
        # migration via DEBUG DIGEST to ensure no data loss during migration.
        # Steps:
        # 1. Disable trimming on both nodes
        # 2. Populate slot 0 on node-0 and slot 6000 on node-1
        # 2. Start write traffic on both nodes
        # 3. Migrate slot 0 from node-0 to node-1
        # 4. Migrate slot 6000 from node-1 to node-0
        # 5. Stop write traffic, verify db's are identical.

        # This test runs slowly under the thread sanitizer.
        #  1. Increase the lag threshold from the default 1 MB to 10 MB to let the destination catch up easily.
        #  2. Increase the write pause timeout from the default 10s to 60s so the source can wait longer.
        set prev_config_lag [lindex [R 0 config get cluster-slot-migration-handoff-max-lag-bytes] 1]
        R 0 config set cluster-slot-migration-handoff-max-lag-bytes 10mb
        R 1 config set cluster-slot-migration-handoff-max-lag-bytes 10mb
        set prev_config_timeout [lindex [R 0 config get cluster-slot-migration-write-pause-timeout] 1]
        R 0 config set cluster-slot-migration-write-pause-timeout 60000
        R 1 config set cluster-slot-migration-write-pause-timeout 60000

        R 0 flushall
        R 0 debug asm-trim-method none
        populate_slot 10000 -idx 0 -slot 0

        R 1 flushall
        R 1 debug asm-trim-method none
        populate_slot 10000 -idx 1 -slot 6000

        # Start write traffic on node-0 (ignore_error_reply=1 tolerates MOVED/ASK
        # replies while slots are being migrated).
        set port [get_port 0]
        set key [slot_key 0 mykey]
        set load_handle0 [start_write_load "127.0.0.1" $port 100 $key 0 5 1]

        # Start write traffic on node-1 (ignore_error_reply=1 for migration redirects).
        set port [get_port 1]
        set key [slot_key 6000 mykey]
        set load_handle1 [start_write_load "127.0.0.1" $port 100 $key 0 5 1]

        # Migrate keys
        R 1 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 6000 6100
        wait_for_asm_done

        stop_write_load $load_handle0
        stop_write_load $load_handle1

        # verify data
        assert_morethan [R 0 dbsize] 0
        assert_equal [R 0 debug digest] [R 1 debug digest]

        # cleanup
        R 0 config set cluster-slot-migration-handoff-max-lag-bytes $prev_config_lag
        R 0 config set cluster-slot-migration-write-pause-timeout $prev_config_timeout
        R 0 debug asm-trim-method default
        R 0 flushall
        R 1 config set cluster-slot-migration-handoff-max-lag-bytes $prev_config_lag
        R 1 config set cluster-slot-migration-write-pause-timeout $prev_config_timeout
        R 1 debug asm-trim-method default
        R 1 flushall

        R 1 CLUSTER MIGRATION IMPORT 6000 6100
        wait_for_asm_done
    }

    test "Verify expire time is migrated correctly" {
        ensure_node_owns_slots 1 0 100
        R 0 flushall
        R 1 flushall

        set string_key [slot_key 0 string_key]
        set list_key [slot_key 0 list_key]
        set hash_key [slot_key 0 hash_key]
        set stream_key [slot_key 0 stream_key]

        for {set i 0} {$i < 20} {incr i} {
            R 1 hset $hash_key $i $i
            R 1 xadd $stream_key * item $i
        }
        for {set i 0} {$i < 2000} {incr i} {
            R 1 lpush $list_key $i
        }

        # set expire time of some keys
        R 1 set $string_key "a" EX 1000
        R 1 EXPIRE $list_key 1000
        R 1 EXPIRE $hash_key 1000

        # migrate slot 0-100 to R 0
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done

        # check expire times are migrated correctly
        assert_range [R 0 ttl $string_key] 900 1000
        assert_range [R 0 ttl $list_key] 900 1000
        assert_range [R 0 ttl $hash_key] 900 1000
        assert_equal -1 [R 0 ttl $stream_key]

        # cleanup
        R 0 flushall
        R 1 flushall
        R 1 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
    }

    test "MSETEX on the source during slot migration reaches the destination" {
        R 0 flushall
        R 1 flushall

        # The save delay keeps the snapshot going while the commands below
        # are executed, so they travel in the incremental stream.
        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        set key1 [slot_key 0 msetex1]
        set key2 [slot_key 0 msetex2]
        set key3 [slot_key 0 msetex3]
        assert_equal 1 [R 0 msetex 1 $key1 a]
        assert_equal 1 [R 0 msetex 2 $key2 b $key3 c EX 1000]

        wait_for_asm_done
        R 0 config set rdb-key-save-delay 0

        assert_equal a [R 1 get $key1]
        assert_equal b [R 1 get $key2]
        assert_equal c [R 1 get $key3]
        assert_range [R 1 ttl $key3] 900 1000

        # cleanup
        R 1 flushall
    }

    test "Slot migration with complex data types can work well" {
        ensure_node_owns_slots 1 0 100
        R 0 flushall
        R 1 flushall

        set list_key [slot_key 0 list_key]
        set set_key [slot_key 0 set_key]
        set zset_key [slot_key 0 zset_key]
        set hash_key [slot_key 0 hash_key]
        set stream_key [slot_key 0 stream_key]

        # generate big keys for each data type
        for {set i 0} {$i < 1000} {incr i} {
            R 1 lpush $list_key $i
            R 1 sadd $set_key $i
            R 1 zadd $zset_key $i $i
            R 1 hset $hash_key $i $i
            R 1 xadd $stream_key * item $i
        }

        # migrate slot 0-100 to R 0
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        # check the data on destination node is correct
        assert_equal 1000 [R 0 llen $list_key]
        assert_equal 1000 [R 0 scard $set_key]
        assert_equal 1000 [R 0 zcard $zset_key]
        assert_equal 1000 [R 0 hlen $hash_key]
        assert_equal 1000 [R 0 xlen $stream_key]
        # migrate slot 0-100 to R 1
        R 1 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
    }

    test "Slot migration preserves template-encoded hashes" {
        ensure_node_owns_slots 1 0 100
        R 0 flushall
        R 1 flushall
        R 0 config set hash-min-template-entries 0
        R 1 config set hash-min-template-entries 0
        
        # key with template-listpack encoding
        set lp_key [slot_key 0 htmpllp]
        R 1 himport prepare fieldset1 name email age
        R 1 himport set $lp_key fieldset1 alice alice@example.com 25
        assert_equal {template-listpack} [R 1 object encoding $lp_key]
        
        # key with template-array encoding
        set ar_key [slot_key 0 htmplar]
        R 1 himport prepare fieldset2 f1 f2 f3
        R 1 himport set $ar_key fieldset2 v1 [string repeat x 100] v3
        assert_equal {template-array} [R 1 object encoding $ar_key]
        R 1 himport discardall
        
        # verify templates exist on source master and replica
        wait_for_condition 50 100 {
            [S 1 hash_templates] == 2 && [S 1 hash_template_keys] == 2 &&
            [S 4 hash_templates] == 2 && [S 4 hash_template_keys] == 2
        } else {
            fail "templates not propagated"
        }

        # migrate slot 0-100 to R 0 and verify both encodings/data survive
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done

        # verify the encoding and data of template-listpack
        assert_equal {template-listpack} [R 0 object encoding $lp_key]
        assert_equal {age 25 name alice email alice@example.com} [R 0 hgetall $lp_key]

        # verify the encoding and data of template-array
        assert_equal {template-array} [R 0 object encoding $ar_key]
        assert_equal "f1 v1 f2 [string repeat x 100] f3 v3" [R 0 hgetall $ar_key]

        # Both templates rebuilt on the dest.
        assert_equal 2 [S 0 hash_templates]

        # verify keys do not exist on source master and replica
        wait_for_condition 50 100 {
            [R 1 dbsize] == 0 && [R 4 dbsize] == 0 &&
            [S 1 hash_templates] == 0 && [S 1 hash_template_keys] == 0 &&
            [S 4 hash_templates] == 0 && [S 4 hash_template_keys] == 0
        } else {
            fail "templates not drained"
        }

        # migrate slot 0-100 back to R 1
        R 1 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
    }

    proc asm_basic_error_handling_test {operation channel all_states} {
        ensure_node_owns_slots 1 0 100

        foreach state $all_states {
            if {$::verbose} { puts "Testing $operation $channel channel with state: $state"}

            # For states that need incremental data streaming, set a longer delay
            set streaming_states [list "streaming-buffer" "accumulate-buffer" "send-bulk-and-stream" "send-stream"]
            if {$state in $streaming_states} {
                R 1 config set rdb-key-save-delay 1000000
            }

            # Let the destination node take time to stream buffer, so the source node will handle
            # slot snapshot child process exit, and then enter "send-stream" state.
            if {$state == "send-stream"} {
                R 0 config set key-load-delay 100000
            }

            # Start the slot 0 write load on the R 1
            set slot0_key [slot_key 0 mykey]
            set load_handle [start_write_load "127.0.0.1" [get_port 1] 100 $slot0_key 500]

            # clear old fail points and set the new fail point
            assert_equal {OK} [R 0 debug asm-failpoint "" ""]
            assert_equal {OK} [R 1 debug asm-failpoint "" ""]
            if {$operation eq "import"} {
                assert_equal {OK} [R 0 debug asm-failpoint "import-$channel-channel" $state]
            } elseif {$operation eq "migrate"} {
                assert_equal {OK} [R 1 debug asm-failpoint "migrate-$channel-channel" $state]
            } else {
                fail "Unknown operation: $operation"
            }

            # Start the migration
            set task_id [R 0 CLUSTER MIGRATION IMPORT 0 100]

            # The task should be failed due to the fail point
            wait_for_condition 2000 10 {
                [string match -nocase "*$channel*${state}*" [migration_status 0 $task_id last_error]] ||
                [string match -nocase "*$channel*${state}*" [migration_status 1 $task_id last_error]]
            } else {
                fail "ASM task did not fail with expected error -
                     (dst: [migration_status 0 $task_id last_error]
                      src: [migration_status 1 $task_id last_error]
                      expected: $channel $state)"
            }
            stop_write_load $load_handle

            # Cancel the task
            R 0 CLUSTER MIGRATION CANCEL ID $task_id
            R 1 CLUSTER MIGRATION CANCEL ID $task_id

            R 1 config set rdb-key-save-delay 0
            R 0 config set key-load-delay 0
        }
    }

    test "Destination node main channel basic error-handling tests " {
        set all_states [list \
            "connecting" \
            "auth-reply" \
            "handshake-reply" \
            "syncslots-reply" \
            "accumulate-buffer" \
            "streaming-buffer" \
            "wait-stream-eof" \
        ]
        asm_basic_error_handling_test "import" "main" $all_states
    }

    test "Destination node rdb channel basic error-handling tests" {
        set all_states [list \
            "connecting" \
            "auth-reply" \
            "rdbchannel-reply" \
            "rdbchannel-transfer" \
        ]
        asm_basic_error_handling_test "import" "rdb" $all_states
    }

    test "Source node main channel basic error-handling tests " {
        set all_states [list \
            "wait-rdbchannel" \
            "send-bulk-and-stream" \
            "send-stream" \
            "handoff" \
        ]
        asm_basic_error_handling_test "migrate" "main" $all_states
    }

    test "Source node rdb channel basic error-handling tests" {
        set all_states [list \
            "wait-bgsave-start" \
            "send-bulk-and-stream" \
        ]
        asm_basic_error_handling_test "migrate" "rdb" $all_states
    }

    test "Migration will be successful after fail points are cleared" {
        ensure_node_owns_slots 1 0 100
        R 0 flushall
        R 1 flushall
        set slot0_key [slot_key 0 mykey]
        set slot1_key [slot_key 1 mykey]
        R 1 set $slot0_key "a"
        R 1 set $slot1_key "b"

        # we set a delay to write incremental data
        R 1 config set rdb-key-save-delay 1000000

        # Start slot 0 write load on R1. ignore_error_reply=1 tolerates MOVED/ASK
        # replies that can appear while slot 0 is being migrated.
        set load_handle [start_write_load "127.0.0.1" [get_port 1] 100 $slot0_key 0 0 1]

        # Clear all fail points
        assert_equal {OK} [R 0 debug asm-failpoint "" ""]
        assert_equal {OK} [R 1 debug asm-failpoint "" ""]

        # Start the migration
        set task_id [R 0 CLUSTER MIGRATION IMPORT 0 100]

        # Wait for the migration to complete
        wait_for_asm_done

        stop_write_load $load_handle

        # Verify the data is migrated, slot 0 and 1 should belong to R 1
        # slot 0 key should be changed by the write load
        assert_not_equal "a" [R 0 get $slot0_key]
        assert_equal "b" [R 0 get $slot1_key]
        R 1 config set rdb-key-save-delay 0
    }

    test "Client output buffer limit is reached on source side" {
        R 0 flushall
        R 1 flushall
        set r1_pid [S 1 process_id]
        R 1 debug repl-pause on-streaming-repl-buf

        # Set a small output buffer limit to trigger the error
        R 0 config set client-output-buffer-limit "replica 4mb 0 0"
        # ASM output buffer limits apply even when the backlog size is larger.
        R 0 config set repl-backlog-size 100mb

        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        # some write traffic is to have chance to enter streaming buffer state
        set slot0_key [slot_key 0 mykey]
        R 0 set $slot0_key "a"

        # after 3 second, the slots snapshot (costs 2s to generate) should be transferred,
        # then start streaming buffer
        after 3000

        set loglines [count_log_lines 0]

        # Start the slot 0 write load on the R 0
        set load_handle [start_write_load "127.0.0.1" [get_port 0] 100 $slot0_key 1000]

        # verify the metric is accessible, it is transient, will be reset on disconnect
        assert {[S 0 mem_cluster_slot_migration_output_buffer] >= 0}

        # After some time, the client output buffer limit should be reached
        wait_for_log_messages 0 {"*Client * closed * for overcoming of output buffer limits.*"} $loglines 1000 10
        wait_for_condition 1000 10 {
            [string match {*send*stream*} [migration_status 0 $task_id last_error]]
        } else {
            fail "ASM task did not fail as expected"
        }

        stop_write_load $load_handle

        # Reset configurations
        R 0 config set client-output-buffer-limit "replica 0 0 0"
        R 0 config set rdb-key-save-delay 0

        # resume server and clear pause point
        resume_process $r1_pid
        R 1 debug repl-pause clear

        # Wait for the migration to complete
        wait_for_asm_done
    }

    test "Full sync buffer limit is reached on destination side" {
        # Set a small replication buffer limit to trigger the error
        R 0 config set replica-full-sync-buffer-limit 1mb

        # start migration from 1 to 0, cost 4s to transfer slots snapshot
        set task_id [setup_slot_migration_with_delay 1 0 0 100 2 2000000]
        set loglines [count_log_lines 0]

        # Create some traffic on slot 0
        populate_slot 100 -idx 1 -slot 0 -size 100000

        # After some time, slots sync buffer limit should be reached, but migration would not fail
        # since the buffer will be accumulated on source side from now.
        wait_for_log_messages 0 {"*Slots sync buffer limit has been reached*"} $loglines 1000 10

        # verify the peak value, should be greater than 1mb
        assert {[S 0 mem_cluster_slot_migration_input_buffer_peak] > 1000000}
        # verify the metric is accessible, it is transient, will be reset on disconnect
        assert {[S 0 mem_cluster_slot_migration_input_buffer] >= 0}

        wait_for_asm_done

        # Reset configurations
        R 0 config set replica-full-sync-buffer-limit 0
        R 1 config set rdb-key-save-delay 0
        R 1 cluster migration import 0 100
        wait_for_asm_done
    }

    test "Expired key is not deleted and SCAN/KEYS/RANDOMKEY/CLUSTER GETKEYSINSLOT filter keys in importing slots" {
        ensure_node_owns_slots 1 0 100
        set slot0_key [slot_key 0 mykey]
        set slot1_key [slot_key 1 mykey]
        set slot2_key [slot_key 2 mykey]
        R 1 flushall
        R 0 flushall

        # we set a delay to write incremental data
        R 1 config set rdb-key-save-delay 1000000

        # set expire time 2s. Generating slot snapshot will 3s, so these
        # three keys will be expired after slot snapshot is transferred
        R 1 setex $slot0_key 2 "a"
        R 1 setex $slot1_key 2 "b"
        R 1 hset $slot2_key "f1" "1"
        R 1 expire $slot2_key 2
        R 1 hexpire $slot2_key 2 FIELDS 1 "f1"

        set task_id [R 0 CLUSTER MIGRATION IMPORT 0 100]
        wait_for_condition 2000 10 {
            [string match {*send-bulk-and-stream*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not start"
        }

        # update expire time during migration
        R 1 setex $slot0_key 100 "a"
        R 1 expire $slot1_key 80
        R 1 expire $slot2_key 60
        R 1 hincrbyfloat $slot2_key "f1" 1
        R 1 hexpire $slot2_key 60 FIELDS 1 "f1"

        # after 2s, at least a key should be transferred, and should not be deleted
        # due to expired, neither active nor lazy expiration (SCAN) takes effect,
        # Besides SCAN/KEYS/RANDOMKEY/CLUSTER GETKEYSINSLOT command can not find them
        after 2000
        R 3 readonly
        foreach id {0 3} { ;# 0 is the master, 3 is the replica
            assert_equal {0 {}} [R $id scan 0 count 10]
            assert_equal {} [R $id keys "*"]
            assert_equal {} [R $id keys "{06S}*"]
            assert_equal {} [R $id randomkey]
            assert_equal {} [R $id cluster getkeysinslot 0 100]
            assert_equal [R $id cluster countkeysinslot 0] 0
            assert_equal [R $id dbsize] 0

            # but we can see the number of keys is increased in INFO KEYSPACE
            assert {[scan [regexp -inline {keys\=([\d]*)} [R $id info keyspace]] keys=%d] >= 1}
            assert {[scan [regexp -inline {expires\=([\d]*)} [R $id info keyspace]] expires=%d] >= 1}
        }

        wait_for_asm_done

        wait_for_ofs_sync [Rn 0] [Rn 3]

        foreach id {0 3} { ;# 0 is the master, 3 is the replica
            # verify the keys are valid
            assert_range [R $id ttl $slot0_key] 90 100
            assert_range [R $id ttl $slot1_key] 70 80
            assert_range [R $id ttl $slot2_key] 50 60
            assert_range [R $id httl $slot2_key FIELDS 1 "f1"] 50 60

            # KEYS/SCAN/RANDOMKEY/CLUSTER GETKEYSINSLOT will find the keys after migration
            assert_equal [list 0 [list $slot0_key $slot1_key $slot2_key]] [R $id scan 0 count 10]
            assert_equal [list $slot0_key $slot1_key $slot2_key] [R $id keys "*"]
            assert_equal [list $slot0_key] [R $id keys "{06S}*"]
            assert_not_equal {} [R $id randomkey]
            assert_equal [list $slot0_key] [R $id cluster getkeysinslot 0 100]

            # INFO KEYSPACE/DBSIZE/CLUSTER COUNTKEYSINSLOT will also reflect the keys
            assert_equal 3 [scan [regexp -inline {keys\=([\d]*)} [R $id info keyspace]] keys=%d]
            assert_equal 3 [scan [regexp -inline {expires\=([\d]*)} [R $id info keyspace]] expires=%d]
            assert_equal 1 [scan [regexp -inline {subexpiry\=([\d]*)} [R $id info keyspace]] subexpiry=%d]
            assert_equal 3 [R $id dbsize]
            assert_equal 1 [R $id cluster countkeysinslot 0]
        }

        # update expire time to 10ms, after some time, the keys should be deleted due to
        # active expiration
        R 0 pexpire $slot0_key 10
        R 0 pexpire $slot1_key 10
        R 0 hpexpire $slot2_key 10 FIELDS 1 "f1" ;# the last field is expired, the key will be deleted
        wait_for_condition 100 50 {
            [scan [regexp -inline {keys\=([\d]*)} [R 0 info keyspace]] keys=%d] == {} &&
            [scan [regexp -inline {keys\=([\d]*)} [R 3 info keyspace]] keys=%d] == {}
        } else {
            fail "keys did not expire"
        }

        R 1 config set rdb-key-save-delay 0
    }

    test "BLESS SCAN filters keys in importing slots and BLESS changes during migration are applied" {
        ensure_node_owns_slots 1 0 100
        R 1 flushall
        R 0 flushall

        # Slots are sent in order at one key per second, so the blessed keys go
        # first and the 5 keys in slot 3 keep the snapshot running past the 5s
        # wait below, which makes sure BLESS SCAN runs while the import is on.
        set k0 [slot_key 0 bless]
        set k1 [slot_key 1 bless]
        set k2 [slot_key 2 bless]
        foreach k [list $k0 $k1 $k2] { R 1 set $k v }
        R 1 bless set $k0 no-evict
        R 1 bless set $k1 no-evict
        populate_slot 5 -idx 1 -slot 3
        set task_id [setup_slot_migration_with_delay 1 0 0 100 0]

        # changed after the snapshot started, so they reach node 0 via the incremental stream
        R 1 bless clear $k1 no-evict
        R 1 bless set $k2 no-evict

        # an imported blessed key is in the index, but BLESS SCAN can't find it yet
        # on the master (0) or the replica (3)
        wait_for_condition 100 50 {
            [S 0 blessed_keys] >= 1 && [S 3 blessed_keys] >= 1
        } else {
            fail "no blessed key imported"
        }
        R 3 readonly
        assert_equal {0 {}} [R 0 bless scan 0 no-evict]
        assert_equal {0 {}} [R 3 bless scan 0 no-evict]

        wait_for_asm_done
        wait_for_ofs_sync [Rn 0] [Rn 3]
        foreach id {0 3} {
            assert_equal {NO-EVICT} [R $id bless get $k0]
            assert_equal {} [R $id bless get $k1]
            assert_equal {NO-EVICT} [R $id bless get $k2]
            assert_equal [lsort [list $k0 $k2]] [lsort [lindex [R $id bless scan 0 no-evict] 1]]
            assert_equal 2 [S $id blessed_keys]
        }

        R 1 config set rdb-key-save-delay 0
    }

    test "Set member expiration is not applied by the ASM import stream" {
        ensure_node_owns_slots 1 0 100
        set key [slot_key 0 myset]
        R 0 flushall
        R 1 flushall

        # Nobody expires "a" by itself, so only the import stream could.
        foreach id {0 1 3} { R $id debug set-active-expire 0 }

        # "a" has a TTL that has not elapsed on the source yet.
        R 1 sadd $key a b
        R 1 spexpire $key 3000 MEMBERS 1 a

        # A slow snapshot, so that the commands below are only buffered on the
        # destination until the snapshot is loaded, by which time the TTL of "a"
        # in the snapshot has elapsed there.
        R 1 set [slot_key 0 other] x
        R 1 config set rdb-key-save-delay 3000000
        set task_id [R 0 CLUSTER MIGRATION IMPORT 0 100]
        wait_for_condition 2000 10 {
            [string match {*send-bulk-and-stream*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not start"
        }

        # On the source "a" has not expired yet, so it is still persisted. The
        # stream carries the SADD and the SPERSIST.
        R 1 sadd $key c
        assert_equal {1} [R 1 spersist $key MEMBERS 1 a]
        after 3500
        R 1 config set rdb-key-save-delay 0

        # The destination replays the SADD when the TTL of "a" in the snapshot
        # has elapsed. It must not expire "a" (and propagate an SREM for it that
        # the source never sent), or the SPERSIST that follows cannot restore it:
        # the import client is a master client, although the destination is not
        # a replica.
        wait_for_asm_done
        wait_for_ofs_sync [Rn 0] [Rn 3]

        R 3 readonly
        foreach id {0 3} {
            assert_equal {a b c} [lsort [R $id smembers $key]]
            assert_equal {-1} [R $id sttl $key MEMBERS 1 a]
        }

        foreach id {0 1 3} { R $id debug set-active-expire 1 }
    }

    test "Eviction does not evict keys in importing slots" {
        set slot0_key [slot_key 0 mykey]
        set slot1_key [slot_key 1 mykey]
        set slot2_key [slot_key 2 mykey]
        set slot5462_key [slot_key 5462 mykey]
        set slot5463_key [slot_key 5463 mykey]
        R 1 flushall
        R 0 flushall

        # we set a delay to write incremental data
        R 0 config set rdb-key-save-delay 1000000

        set 1k_str [string repeat "a" 1024]
        set 1m_str [string repeat "a" 1048576]

        # set two keys to be evicted
        R 1 set $slot5462_key $1k_str
        R 1 set $slot5463_key $1k_str

        # set maxmemory to 200kb more than current used memory,
        # redis should evict some keys if importing some big keys
        set r1_mem_used [S 1 used_memory]
        set r1_max_mem [expr {$r1_mem_used + 200*1024}]
        R 1 config set maxmemory $r1_max_mem
        R 1 config set maxmemory-policy allkeys-lru

        # set 3 keys to be migrated
        R 0 set $slot0_key $1m_str
        R 0 set $slot1_key $1m_str
        R 0 set $slot2_key $1m_str

        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 100]
        wait_for_condition 2000 10 {
            [string match {*send-bulk-and-stream*} [migration_status 0 $task_id state]]
        } else {
            fail "ASM task did not start"
        }

        # after 2.2s, at least two keys should be transferred, they should not be evicted
        # but other keys (slot5462_key and slot5463_key) should be evicted
        after 2200
        for {set j 0} {$j < 100} {incr j} { R 1 ping } ;# trigger eviction
        assert_equal 0 [R 1 exists $slot5462_key]
        assert_equal 0 [R 1 exists $slot5463_key]
        assert {[scan [regexp -inline {keys\=([\d]*)} [R 1 info keyspace]] keys=%d] >= 2}

        # current used memory should be more than the maxmemory, since the big keys that
        # belong importing slots can not be evicted.
        set r1_mem_used  [S 1 used_memory]
        assert {$r1_mem_used > $r1_max_mem + 1024*1024}

        wait_for_asm_done

        # after migration, these big keys should be evicted
        for {set j 0} {$j < 100} {incr j} { R 1 ping } ;# trigger eviction
        assert_equal {} [scan [regexp -inline {expires\=([\d]*)} [R 1 info keyspace]] expires=%d]
    }

    test "Failover will cancel slot migration tasks" {
        # migrate slot 0-100 from 1 to 0
        set task_id [setup_slot_migration_with_delay 1 0 0 100]

        # FAILOVER happens on the destination node, instance #3 become master, #0 become slave
        failover_and_wait_for_done 3

        # the old master will cancel the importing task, and the migrating task on
        # the source node will be failed
        wait_for_condition 1000 50 {
            [string match {*canceled*} [migration_status 0 $task_id state]] &&
            [string match {*failover*} [migration_status 0 $task_id last_error]] &&
            [string match {*failed*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not cancel"
        }

        # We can restart ASM tasks on new master, migrate slot 0-100 from 1 to 3
        R 1 config set rdb-key-save-delay 0
        set task_id [R 3 CLUSTER MIGRATION IMPORT 0 100]
        wait_for_asm_done

        # migrate slot 0-100 from 3 to 1
        set task_id [setup_slot_migration_with_delay 3 1 0 100]

        # FAILOVER happens on the source node, instance #3 become slave, #0 become master
        failover_and_wait_for_done 0

        # the old master will cancel the migrating task, but the destination node will
        # retry the importing task, and then succeed.
        wait_for_condition 1000 50 {
            [string match {*canceled*} [migration_status 3 $task_id state]]
        } else {
            fail "ASM task did not cancel"
        }
        wait_for_asm_done
    }

    test "Flush-like command can cancel slot migration task" {
        # flushall, flushdb
        foreach flushcmd {flushall flushdb} {
            # start slot migration from 1 to 0
            set task_id [setup_slot_migration_with_delay 1 0 0 100]

            if {$::verbose} { puts "Testing flush command: $flushcmd"}
            R 0 $flushcmd

            # flush-like will cancel the task
            wait_for_condition 1000 50 {
                [string match {*canceled*} [migration_status 0 $task_id state]]
            } else {
                fail "ASM task did not cancel"
            }
        }

        R 1 config set rdb-key-save-delay 0
        R 0 cluster migration import 0 100
        wait_for_asm_done
    }

    test "CLUSTER SETSLOT command when there is a slot migration task" {
        # Setup slot migration test from node 0 to node 1
        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        # Cluster SETSLOT command is not allowed when there is a slot migration task
        # on the slot. #0 and #1 are having migration task now.
        foreach instance {0 1} {     
            set node_id [R $instance cluster myid]

            catch {R $instance cluster setslot 0 migrating $node_id} err
            assert_match {*in an active atomic slot migration*} $err

            catch {R $instance cluster setslot 0 importing $node_id} err
            assert_match {*in an active atomic slot migration*} $err

            catch {R $instance cluster setslot 0 stable} err
            assert_match {*in an active atomic slot migration*} $err

            catch {R $instance cluster setslot 0 node $node_id} err
            assert_match {*in an active atomic slot migration*} $err
        }

        # CLUSTER SETSLOT on other node will cancel the migration task, we update
        # the owner of slot 0 (that is migrating from #0 to #1) to #2 on #2, we
        # bump the config epoch to make sure the change can update #0 and #1
        # slot configuration, so #0 and #1 will cancel the migration task.
        # BTW, if config epoch is not bumped, the slot config of #2 may be
        # updated by #0 and #1.
        R 2 cluster bumpepoch
        R 2 cluster setslot 0 node [R 2 cluster myid]
        wait_for_condition 1000 50 {
            [string match {*canceled*} [migration_status 0 $task_id state]] &&
            [string match {*slots configuration updated*} [migration_status 0 $task_id last_error]] &&
            [string match {*canceled*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not cancel"
        }

        # set slot 0 back to #0
        R 0 cluster bumpepoch
        R 0 cluster setslot 0 node [R 0 cluster myid]
        wait_for_cluster_propagation
        wait_for_cluster_state "ok"
    }

    test "CLUSTER DELSLOTSRANGE command cancels a slot migration task" {
        # start slot migration from 0 to 1
        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        R 0 cluster delslotsrange 0 100
        wait_for_condition 1000 50 {
            [string match {*canceled*} [migration_status 0 $task_id state]] &&
            [string match {*slots configuration updated*} [migration_status 0 $task_id last_error]] &&
            [string match {*failed*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not cancel"
        }
        R 1 cluster migration cancel id $task_id

        # add the slots back
        R 0 cluster addslotsrange 0 100
        wait_for_cluster_propagation
        wait_for_cluster_state "ok"
    }

    # NOTE: this test needs more than 60s, maybe you can skip when testing
    test "CLUSTER FORGET command cancels a slot migration task" {
        R 0 config set rdb-key-save-delay 0
        # Migrate all slot on #0 to #1, so we can forget #0
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 5461]
        wait_for_asm_done

        # start slot migration from 1 to 0
        set task_id [setup_slot_migration_with_delay 1 0 0 5461]

        # Forget #0 on #1, the migration task on #1 will be canceled due to node deleted,
        # and the importing task on #0 will be failed
        R 1 cluster forget [R 0 cluster myid]
        wait_for_condition 1000 50 {
            [string match {*canceled*} [migration_status 1 $task_id state]] &&
            [string match {*node deleted*} [migration_status 1 $task_id last_error]] &&
            [string match {*failed*} [migration_status 0 $task_id state]]
        } else {
            fail "ASM task did not cancel"
        }

        # Add #0 back into cluster
        # NOTE: this will cost 60s to let #0 join the cluster since
        # other nodes add #0 into black list for 60s after FORGET.
        R 1 config set rdb-key-save-delay 0
        R 1 cluster meet "127.0.0.1" [lindex [R 0 config get port] 1]

        # the importing task on #0 will be retried, and eventually succeed
        # since now #0 is back in the cluster
        wait_for_condition 3000 50 {
            [string match {*completed*} [migration_status 0 $task_id state]] &&
            [string match {*completed*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not finish"
        }

        # make sure #0 is completely back to the cluster
        wait_for_cluster_propagation
        wait_for_cluster_state "ok"
    }

    test "CLIENT PAUSE can cancel slot migration task" {
        # start slot migration from 0 to 1
        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        # CLIENT PAUSE happens on the destination node, #1 will cancel the importing task
        R 1 client pause 100000 write ;# pause 100s
        wait_for_condition 1000 50 {
            [string match {*canceled*} [migration_status 1 $task_id state]] &&
            [string match {*client pause*} [migration_status 1 $task_id last_error]]
        } else {
            fail "ASM task did not cancel"
        }

        # start task again
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 100]
        after 200 ;# give some time to have chance to schedule the task
        # the task should not start since server is paused
        assert {[string match {*none*} [migration_status 1 $task_id state]]}

        # unpause the server, the task should start
        R 1 client unpause
        wait_for_asm_done

        # migrate back to original node #0
        R 0 config set rdb-key-save-delay 0
        R 1 config set rdb-key-save-delay 0
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
    }

    test "Server shutdown can cancel slot migration task, exit with success" {
        # start slot migration from 0 to 1
        setup_slot_migration_with_delay 0 1 0 100

        set loglines [count_log_lines -1]

        # Shutdown the server, it should cancel the migration task
        restart_server -1 true false true nosave

        wait_for_log_messages -1 {"*Cancelled due to server shutdown*"} $loglines 100 100

        wait_for_cluster_propagation
        wait_for_cluster_state "ok"
    }

    test "Cancel import task when streaming buffer into db" {
        # set a delay to have time to cancel import task that is streaming buf to db
        R 1 config set key-load-delay 50000
        # start slot migration from 0 to 1
        set task_id [setup_slot_migration_with_delay 0 1 0 100 5]

        # start the slot 0 write load on the node 0
        set slot0_key [slot_key 0 mykey]
        set load_handle [start_write_load "127.0.0.1" [get_port 0] 100 $slot0_key 500]

        # wait for entering streaming buffer state
        wait_for_condition 1000 10 {
            [string match {*streaming-buffer*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not enter streaming buffer state"
        }
        stop_write_load $load_handle

        # cancel the import task on #1, the destination node works fine
        R 1 cluster migration cancel id $task_id
        assert_match {*canceled*} [migration_status 1 $task_id state]

        # reset config
        R 0 config set key-load-delay 0
        R 1 config set key-load-delay 0
    }

    test "Cancel import task trims the imported keys from the BLESS index" {
        ensure_node_owns_slots 1 0 100
        R 1 flushall
        R 0 flushall

        # a blessed key in a slot node 0 owns, which the trim must not touch
        set own_key [slot_key 101 bless]
        R 0 set $own_key v
        R 0 bless set $own_key no-evict
        set overhead [dict get [dict get [R 0 memory stats] db.0] overhead.hashtable.blessed]

        set keys [list [slot_key 0 bless] [slot_key 1 bless] [slot_key 2 bless]]
        foreach k $keys {
            R 1 set $k v
            R 1 bless set $k no-evict
        }
        # Slots are sent in order at one key per second, so these 5 keys in
        # slot 3 keep the snapshot running past the 5s wait below and the
        # migration can't complete before the cancel.
        populate_slot 5 -idx 1 -slot 3
        set task_id [setup_slot_migration_with_delay 1 0 0 100 0]

        wait_for_condition 100 50 {
            [S 0 blessed_keys] >= 2 && [S 3 blessed_keys] >= 2
        } else {
            fail "no blessed key imported"
        }
        R 0 cluster migration cancel id $task_id
        assert_match {*canceled*} [migration_status 0 $task_id state]
        R 1 cluster migration cancel id $task_id

        foreach id {0 3} { ;# 0 is the master, 3 is the replica
            wait_for_condition 100 50 {
                [S $id blessed_keys] == 1
            } else {
                fail "node $id has [S $id blessed_keys] blessed keys after the cancel"
            }
        }
        assert_equal $overhead [dict get [dict get [R 0 memory stats] db.0] overhead.hashtable.blessed]
        R 3 readonly
        assert_equal {NO-EVICT} [R 3 bless get $own_key]

        # the source keeps its keys and their flags
        foreach k $keys { assert_equal {NO-EVICT} [R 1 bless get $k] }
        assert_equal 3 [S 1 blessed_keys]

        R 1 config set rdb-key-save-delay 0
        wait_for_asm_done
    }

    test "Destination node main channel timeout when waiting stream EOF" {
        set task_id [setup_slot_migration_with_delay 0 1 0 100]
        R 1 config set repl-timeout 5

        # pause the source node to make EOF wait timeout. Do not pause
        # the child process, so it can deliver slot snapshot to destination
        set r0_process_id [S 0 process_id]
        pause_process $r0_process_id

        # the destination node will fail after 7s, 5s for EOF wait and 2s for slot snapshot
        wait_for_condition 1000 20 {
            [string match {*failed*} [migration_status 1 $task_id state]] &&
            [string match {*Main channel*Connection timeout*wait-stream-eof*} \
                [migration_status 1 $task_id last_error]]
        } else {
            fail "ASM task did not fail"
        }

        # resume the source node
        resume_process $r0_process_id

        # After the source node is resumed, the task on source node may receive
        # ACKs from destination and consider the task is stream-done. In this case,
        # the task on source node will be failed after several seconds
        if {[string match {*stream-done*} [migration_status 0 $task_id state]]} {
            wait_for_condition 1000 20 {
                [string match {*failed*} [migration_status 0 $task_id state]] &&
                [string match {*Write pause timeout*} [migration_status 0 $task_id last_error]]
            } else {
                fail "ASM task did not fail"
            }
        }

        R 1 config set repl-timeout 60
        R 0 cluster migration cancel id $task_id
        R 1 cluster migration cancel id $task_id
    }

    test "Destination node rdb channel timeout when transferring slots snapshot" {
        # cost 10s to transfer each key
        set task_id [setup_slot_migration_with_delay 0 1 0 100 2 10000000]
        R 1 config set repl-timeout 3

        # the destination node will fail after 3s
        wait_for_condition 1000 20 {
            [string match {*failed*} [migration_status 1 $task_id state]] &&
            [string match {*RDB channel*Connection timeout*rdbchannel-transfer*} \
                [migration_status 1 $task_id last_error]]
        } else {
            fail "ASM task did not fail"
        }

        R 1 config set repl-timeout 60
        R 0 cluster migration cancel id $task_id
        R 1 cluster migration cancel id $task_id
    }

    test "Source node rdb channel timeout when transferring slots snapshot" {
        set r1_pid [S 1 process_id]
        R 0 flushall
        R 0 config set save ""
        # generate several large keys, make sure the memory usage is more than
        # socket buffer size, so the rdb channel will block and timeout if
        # no data is received by destination.
        set val [string repeat "a" 102400] ;# 100kb
        for {set i 0} {$i < 1000} {incr i} {
            set key [slot_key 0 "key$i"]
            R 0 set $key $val
        }
        R 0 config set repl-timeout 3 ;# 3s for rdb channel timeout
        R 0 config set rdb-key-save-delay 10000 ;# 1000 keys cost 10s to save

        # start migration from #0 to #1
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 100]
        wait_for_condition 1000 20 {
            [string match {*send-bulk-and-stream*} [migration_status 0 $task_id state]]
        } else {
            fail "ASM task did not start"
        }

        # pause the destination node to make rdb channel timeout
        pause_process $r1_pid

        # the source node will fail, the rdb child process can not
        # write data to destination, so it will timeout
        wait_for_condition 1000 30 {
            [string match {*failed*} [migration_status 0 $task_id state]] &&
            [string match {*RDB channel*Failed to send slots snapshot*} \
                [migration_status 0 $task_id last_error]]
        } else {
            fail "ASM task did not fail"
        }
        resume_process $r1_pid

        R 0 config set repl-timeout 60
        R 0 cluster migration cancel id $task_id
        R 1 cluster migration cancel id $task_id
    }

    test "Source node main channel timeout when sending incremental stream" {
        R 0 flushall
        R 0 config set repl-timeout 2   ;# 2s for main channel timeout

        set r1_pid [S 1 process_id]
        # in order to have time to pause the destination node
        R 1 config set key-load-delay 50000 ;# 50ms each 16k data

        # start migration from #0 to #1
        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        # Create 200 keys of 16k size traffic on slot 0, streaming buffer need 10s (200*50ms)
        populate_slot 200 -idx 0 -slot 0 -size 16384

        # wait for streaming buffer state, then pause the destination node
        wait_for_condition 1000 20 {
            [string match {*streaming-buffer*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not stream buffer, state: [migration_status 1 $task_id state]"
        }
        pause_process $r1_pid

        # Start the slot 0 write load on the R 0
        set load_handle [start_write_load "127.0.0.1" [get_port 0] 100 [slot_key 0 mykey] 500]

        # the source node will fail after several seconds (including the time
        # to fill the socket buffer of source node), the main channel can not
        # write data to destination since the destination is paused
        wait_for_condition 1000 30 {
            [string match {*failed*} [migration_status 0 $task_id state]] &&
            [string match {*Main channel*Connection timeout*} \
                [migration_status 0 $task_id last_error]]
        } else {
            fail "ASM task did not fail"
        }
        stop_write_load $load_handle
        resume_process $r1_pid

        R 0 config set repl-timeout 60
        R 1 config set key-load-delay 0
        R 0 cluster migration cancel id $task_id
        R 1 cluster migration cancel id $task_id
        R 0 flushall
    }

    test "Source write pause timeout" {
        set prev_config_lag [lindex [R 0 config get cluster-slot-migration-handoff-max-lag-bytes] 1]

        # set timeout to 0, so the task will fail immediately when checking timeout
        R 0 config set cluster-slot-migration-write-pause-timeout 0
        # The destination cron will be paused before migration starts. Increase the
        # lag threshold so its first ACK can enter handoff under TSan's slower timing.
        R 0 config set cluster-slot-migration-handoff-max-lag-bytes 100mb
        R 1 debug asm-failpoint "import-main-channel" "takeover"
        R 1 debug pause-cron 1 ;# prevent retrying the failed import task

        # start migration from node 0 to 1
        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        # start the slot 0 write load on the node 0
        set slot0_key [slot_key 0 mykey]
        set load_handle [start_write_load "127.0.0.1" [get_port 0] 100 $slot0_key]

        # node 0 will fail due to write pause timeout
        wait_for_condition 2000 10 {
            [string match {*failed*} [migration_status 0 $task_id state]] &&
            [string match {*Write pause timeout*} \
                [migration_status 0 $task_id last_error]]
        } else {
            fail "ASM task did not fail: source=[migration_status 0 $task_id state], destination=[migration_status 1 $task_id state]"
        }

        stop_write_load $load_handle

        # reset config
        R 0 config set cluster-slot-migration-write-pause-timeout 10000
        R 0 config set cluster-slot-migration-handoff-max-lag-bytes $prev_config_lag
        R 0 cluster migration cancel id $task_id
        R 1 cluster migration cancel id $task_id
        R 1 debug asm-failpoint "" ""
        R 1 debug pause-cron 0
    }

    test "Source write pause timeout runs before STREAM-EOF" {
        # hold the task right before the handoff, so we can expire the write
        # pause while it is still waiting to send STREAM-EOF
        R 0 debug asm-failpoint "migrate-main-channel" "handoff-prep"

        # do not take over the slots, so a STREAM-EOF sent by mistake leaves
        # the source in the stream-eof state instead of completing the task
        R 1 debug asm-failpoint "import-main-channel" "takeover"

        # start migration from node 0 to 1
        set task_id [setup_slot_migration_with_delay 0 1 0 100]
        wait_for_condition 2000 10 {
            [string match {*send-stream*} [migration_status 0 $task_id state]] &&
            [string match {*wait-stream-eof*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not reach the pre-handoff states"
        }

        # pause the source cron so it cannot enforce the timeout first, then
        # expire the timeout and release the handoff while rejecting retries
        R 0 debug pause-cron 1
        R 0 config set cluster-slot-migration-write-pause-timeout 0
        R 0 debug asm-failpoint "migrate-main-channel" "none"

        # node 0 must fail while still in handoff, without handing the slots over
        wait_for_condition 2000 10 {
            [string match {*failed*} [migration_status 0 $task_id state]] &&
            [string match {*Write pause timeout*state: handoff*} \
                [migration_status 0 $task_id last_error]]
        } else {
            fail "ASM task did not leave handoff: [migration_status 0 $task_id state]"
        }

        # reset config
        R 0 config set cluster-slot-migration-write-pause-timeout 10000
        R 0 cluster migration cancel id $task_id
        R 1 cluster migration cancel id $task_id
        R 0 debug asm-failpoint "" ""
        R 1 debug asm-failpoint "" ""
        R 0 debug pause-cron 0
    }

    test "Sync buffer drain timeout" {
        # set a fail point to avoid the source node to enter handoff prep state
        # to test the sync buffer drain timeout
        R 0 debug asm-failpoint "migrate-main-channel" "handoff-prep"
        R 0 config set cluster-slot-migration-sync-buffer-drain-timeout 5000

        set r1_pid [S 1 process_id]
        set loglines [count_log_lines -1]

        # start migration from node 0 to 1
        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        # start the slot 0 write load on the node 0
        set slot0_key [slot_key 0 mykey]
        set load_handle [start_write_load "127.0.0.1" [get_port 0] 100 $slot0_key]

        # wait for entering streaming buffer state
        wait_for_condition 1000 10 {
            [string match {*wait-stream-eof*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not enter wait-stream-eof state"
        }

        # Node 1 reports that the buffer is applied once its replica has it.
        wait_for_log_messages -1 {"*a replica caught up*"} $loglines 1000 10

        pause_process $r1_pid ;# avoid the destination to apply commands

        # node 0 will fail since sync buffer drain timeout
        wait_for_condition 2000 10 {
            [string match {*failed*} [migration_status 0 $task_id state]] &&
            [string match {*Sync buffer drain timeout*} \
                [migration_status 0 $task_id last_error]]
        } else {
            fail "ASM task did not fail"
        }

        stop_write_load $load_handle
        resume_process $r1_pid

        # reset config
        R 0 config set cluster-slot-migration-sync-buffer-drain-timeout 60000
        R 0 debug asm-failpoint "" ""
        R 0 cluster migration cancel id $task_id
        R 1 cluster migration cancel id $task_id
    }

    test "Cluster implementation cannot start migrate task temporarily" {
        # Inject a fail point to make the source node not ready
        R 0 debug asm-failpoint "migrate-main-channel" "none"

        # start migration from node 0 to 1
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 100]

        # verify source node replies SYNCSLOTS with -NOTREADY
        set loglines [count_log_lines -1]
        wait_for_log_messages -1 {"*Source node replied to SYNCSLOTS SYNC with -NOTREADY, will retry later*"} $loglines 100 100

        # clear the fail point and verify the task is completed
        R 0 debug asm-failpoint "" ""
        wait_for_asm_done
        assert_equal "completed" [migration_status 0 $task_id state]
        assert_equal "completed" [migration_status 1 $task_id state]

        # cleanup
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
    }
}

start_cluster 3 3 {tags {external:skip cluster} overrides {cluster-node-timeout 60000 cluster-allow-replica-migration no}} {
    foreach trim_method {"active" "bg"} {
        test "Slot trim updates stream_distrib_cgroups_pel histogram (trim method: $trim_method)" {
            R 0 debug asm-trim-method $trim_method
            R 0 flushall
            R 1 flushall
            R 0 config set stream-stats yes
            R 1 config set stream-stats yes

            # Streams in slots migrated away (0-100) and one that stays (101).
            # Each has a group with a partial read, giving distinct PEL bins:
            #   key   entries read -> PEL
            #   s0    4       1       1
            #   s1    8       4       4
            #   s101  2       1       1
            set s0 [slot_key 0 strm]
            set s1 [slot_key 1 strm]
            set s101 [slot_key 101 strm]
            foreach {key n r} [list $s0 4 1 $s1 8 4 $s101 2 1] {
                for {set i 1} {$i <= $n} {incr i} { R 0 xadd $key $i-1 f v }
                R 0 xgroup create $key g 0
                R 0 xreadgroup group g c count $r streams $key >
            }
            assert_equal "1=2,4=1" [stream_pel_hist 0]     ;# PEL 1,4,1

            # Migrate slots 0-100 to R 1; slot 101 stays on R 0.
            R 1 CLUSTER MIGRATION IMPORT 0 100
            wait_for_asm_done

            # Trimming the migrated slots frees their stream keys (and groups) --
            # with the bg method off-thread, bypassing streamKeyRemoved -- so
            # R 0's histogram must drop to just the slot-101 group.
            wait_for_condition 1000 50 {
                [stream_pel_hist 0] eq "1=1"
            } else {
                fail "R0 histogram not trimmed: pel=[stream_pel_hist 0]"
            }

            # The importing node counts the migrated groups as they load.
            assert_equal "1=1,4=1" [stream_pel_hist 1]

            # cleanup: flush and migrate the slots back to R 0.
            R 0 flushall
            R 1 flushall
            R 0 CLUSTER MIGRATION IMPORT 0 100
            wait_for_asm_done
            R 0 config set stream-stats no
            R 1 config set stream-stats no
        }
    }

    # A background trim tallies its histogram delta on the BIO thread against
    # the generation it was scheduled for. A synchronous FLUSH empties the
    # kvstore in place, zeroing the histograms without changing the kvstore
    # identity, and does not cancel a trim already handed to BIO. Without the
    # generation check that trim's stale delta would be subtracted from samples
    # created after the FLUSH. The replacement group is put in the same PEL bin
    # as the trimmed one so a stale subtraction removes the fresh sample rather
    # than merely driving an empty bin negative; the keysizes rows are checked
    # the same way. Timing-dependent by design: the trim must still be in flight
    # when the FLUSH lands.
    # Timing-dependent by design and too slow to be reliable under the thread
    # sanitizer, hence tsan:skip.
    test "Slot bg-trim delta is not applied when a sync FLUSH resets the histogram" {
        R 0 debug asm-trim-method bg
        R 0 flushall
        R 1 flushall
        R 0 config set stream-stats yes

        # Create a group in a slot that will be migrated. Give it one pending entry
        # so its PEL histogram contribution is in bin "1".
        set mig [slot_key 3 strm]
        for {set i 1} {$i <= 3} {incr i} { R 0 xadd $mig $i-1 f v }
        R 0 xgroup create $mig g 0
        R 0 xreadgroup group g c count 1 streams $mig >
        assert_equal "1=1" [stream_pel_hist 0]

        # Keep the background trim busy long enough to cross the synchronous
        # FLUSH: one hash with many fields gives the BIO thread a long free
        # while the keyspace stays tiny, so builds that re-verify the keysizes
        # histograms after every command (DEBUG_ASSERT_KEYSPACE) are not slowed.
        set filler [slot_key 3 bighash]
        for {set chunk 0} {$chunk < 40} {incr chunk} {
            set args {}
            for {set i 0} {$i < 10000} {incr i} {
                lappend args f[expr {$chunk * 10000 + $i}] v
            }
            R 0 hset $filler {*}$args
        }

        set freed_before [getInfoProperty [R 0 info memory] lazyfreed_objects]
        R 1 CLUSTER MIGRATION IMPORT 0 100

        # Wait until the background trim has been handed to the BIO thread:
        # lazyfree_pending_objects is raised on the main thread at schedule and
        # drops back to zero once the detached slot has been freed. That window
        # is the few tens of milliseconds spent freeing the filler, so poll
        # every 5 ms, but allow seconds for the migration before it: on
        # instrumented builds shipping the filler alone exceeds a second. Also
        # stop once lazyfreed_objects has advanced, i.e. the free already
        # finished: the check after the FLUSH then reports the missed window.
        wait_for_condition 2000 5 {
            [getInfoProperty [R 0 info memory] lazyfree_pending_objects] > 0 ||
            [getInfoProperty [R 0 info memory] lazyfreed_objects] > $freed_before
        } else {
            fail "background trim did not start"
        }

        # MULTI forces FLUSHALL SYNC to run synchronously, in place.
        R 0 multi
        R 0 flushall sync
        R 0 exec

        # The BIO thread must still be freeing the trimmed slot after the
        # histogram reset. Otherwise the completion callback did not span the
        # reset and this run would not exercise the bug.
        assert {[getInfoProperty [R 0 info memory] lazyfree_pending_objects] > 0}

        # Add a fresh group in the same PEL bin that the stale delta would
        # decrement.
        set keep [slot_key 101 strm]
        for {set i 1} {$i <= 3} {incr i} {
            R 0 xadd $keep $i-1 f v
        }
        R 0 xgroup create $keep g 0
        R 0 xreadgroup group g c count 1 streams $keep >
        assert_equal "1=1" [stream_pel_hist 0]

        # Wait for the BIO thread to finish freeing the trimmed slot, then give
        # the main thread time to run the completion callback that performs the
        # epoch check. There is no observable for the callback itself; a late
        # callback could only hide the bug, never fail a correct build.
        wait_for_condition 1000 10 {
            [getInfoProperty [R 0 info memory] lazyfree_pending_objects] == 0
        } else {
            fail "background trim did not finish"
        }
        after 100

        assert_equal "1=1" [stream_pel_hist 0]
        # Same for INFO keysizes: the fresh 3-entry stream is the only key, so the
        # hashes row (the trimmed 400k-field filler) must stay absent and the
        # streams row must still hold the fresh sample, bin "2" for 3 entries.
        assert_equal {} [getInfoProperty [R 0 info keysizes] db0_distrib_hashes_sizes]
        assert_equal "2=1" [getInfoProperty [R 0 info keysizes] db0_distrib_streams_items]

        # Cleanup: flush and migrate the slots back to R 0.
        R 0 flushall
        R 1 flushall
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        R 0 config set stream-stats no
        # Disabled: the rows are hidden. Also the test's last command: the
        # tags argument below needs an expected result, and {} means the body
        # must return an empty string, which this assertion does.
        assert_equal "" [stream_pel_hist 0]
    } {} {tsan:skip}

    test "Test bgtrim after a successful migration" {
        R 0 debug asm-trim-method bg
        R 3 debug asm-trim-method bg
        R 0 CONFIG RESETSTAT
        R 3 CONFIG RESETSTAT

        R 0 flushall
        # Fill slot 0
        populate_slot 1000 -idx 0 -slot 0
        # Fill slot 1 with keys that have TTL
        populate_slot 1000 -idx 0 -slot 1 -prefix "expirekey" -expires 100
        # HFE key on slot 2
        set slot2_hfekey [slot_key 2 hfekey]
        R 0 HSETEX $slot2_hfekey EX 10 FIELDS 1 f1 v1

        # Fill slot 101, these keys won't be migrated
        populate_slot 1000 -idx 0 -slot 101
        # Fill slot 102 with keys that have TTL
        populate_slot 1000 -idx 0 -slot 102 -prefix "expirekey" -expires 100
        # HFE key on slot 103
        set slot103_hfekey [slot_key 103 hfekey]
        R 0 HSETEX $slot103_hfekey EX 10 FIELDS 1 f1 v1

        # migrate slot 0 to node-1
        R 1 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done

        # Verify the data is migrated
        wait_for_ofs_sync [Rn 0] [Rn 3]
        assert_equal 2001 [R 0 dbsize]
        assert_equal 2001 [R 3 dbsize]
        wait_for_ofs_sync [Rn 1] [Rn 4]
        assert_equal 2001 [R 1 dbsize]
        assert_equal 2001 [R 4 dbsize]

        # Verify the keys are trimmed lazily
        wait_for_condition 1000 10 {
            [S 0 lazyfreed_objects] == 2001 &&
            [S 3 lazyfreed_objects] == 2001
        } else {
            puts "lazyfreed_objects: [S 0 lazyfreed_objects] [S 3 lazyfreed_objects]"
            fail "Background trim did not happen"
        }

        # Cleanup
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        R 0 flushall
        R 0 debug asm-trim-method default
        R 3 debug asm-trim-method default
    }

    test "Test bgtrim after a failed migration" {
        R 0 debug asm-trim-method bg
        R 3 debug asm-trim-method bg
        R 1 CONFIG RESETSTAT
        R 4 CONFIG RESETSTAT

        # Fill slot 0 on node-0 and migrate it to node-1 (with some delay)
        R 0 flushall
        set task_id [setup_slot_migration_with_delay 0 1 0 100 10000 1000]
        after 1000 ;# wait some time so that some keys are moved

        # Fail the migration
        R 1 CLUSTER MIGRATION CANCEL ID $task_id
        wait_for_asm_done

        # Verify the data is not migrated
        assert_equal 10000 [R 0 dbsize]
        assert_equal 10000 [R 3 dbsize]

        # Verify the keys are trimmed lazily after a failed import on dest side.
        wait_for_condition 1000 20 {
            [R 1 dbsize] == 0 &&
            [R 4 dbsize] == 0 &&
            [S 1 lazyfreed_objects] > 0 &&
            [S 4 lazyfreed_objects] > 0
        } else {
            fail "Background trim did not happen"
        }

        # Cleanup
        wait_for_asm_done
        R 0 flushall
        R 0 debug asm-trim-method default
        R 3 debug asm-trim-method default
    }

    test "Test bgtrim unblocks stream client" {
        # Two clients waiting for data on two different streams which are in
        # different slots. We are going to migrate one slot, which will unblock
        # the client. The other client should still be blocked.
        R 0 debug asm-trim-method bg

        set key0 [slot_key 0 mystream]
        set key1 [slot_key 1 mystream]

        # First client waits on slot-0 key
        R 0 DEL $key0
        R 0 XADD $key0 666 f v
        R 0 XGROUP CREATE $key0 mygroup $
        set rd0 [redis_deferring_client]
        $rd0 XREADGROUP GROUP mygroup Alice BLOCK 0 STREAMS $key0 ">"
        wait_for_blocked_clients_count 1

        # Second client waits on slot-1 key
        R 0 DEL $key1
        R 0 XADD $key1 666 f v
        R 0 XGROUP CREATE $key1 mygroup $
        set rd1 [redis_deferring_client]
        $rd1 XREADGROUP GROUP mygroup Alice BLOCK 0 STREAMS $key1 ">"
        wait_for_blocked_clients_count 2

        # Migrate slot 0
        R 1 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done

        # First client should get MOVED error
        assert_error "*MOVED*" {$rd0 read}
        $rd0 close

        # Second client should operate normally
        R 0 XADD $key1 667 f v
        set res [$rd1 read]
        assert_equal [lindex $res 0 1 0] {667-0 {f v}}
        $rd1 close

        # cleanup
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
        R 0 flushall
        R 0 debug asm-trim-method default
    }

    test "Test bgtrim touches watched keys" {
        R 0 debug asm-trim-method bg

        # bgtrim should touch watched keys on migrated slots
        set key0 [slot_key 0 key]
        R 0 set $key0 30
        R 0 watch $key0
        R 1 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
        R 0 multi
        R 0 ping
        assert_equal {} [R 0 exec]

        # bgtrim should not touch watched keys on other slots
        set key2 [slot_key 2 key]
        R 0 set $key2 30
        R 0 watch $key2
        R 1 CLUSTER MIGRATION IMPORT 1 1
        wait_for_asm_done
        R 0 multi
        R 0 ping
        assert_equal PONG [R 0 exec]

        # cleanup
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 0 1
        wait_for_asm_done
        R 0 flushall
        R 0 debug asm-trim-method default
    }

    test {Test bgtrim IDMP: disjoint ranges with in-range gap + far-slot; dedup on dest and source} {
        # One IMPORT with two non-adjacent slot ranges (union trim). Slot between the ranges and a
        # far slot stay on the source; migrated keys move to the dest. Exercises slotRangeArray
        # membership + IDMP correctness (stream_idmp_keys vs one bg trim batch).
        R 0 debug asm-trim-method bg
        R 0 flushall

        set k0 [slot_key 0 idmp]
        set k1 [slot_key 1 idmp]
        set k2 [slot_key 2 idmp]
        set k4 [slot_key 4 idmp]
        set k5 [slot_key 5 idmp]
        set k6 [slot_key 6 idmp]
        set k101 [slot_key 101 idmp]

        foreach k [list $k0 $k1 $k2 $k4 $k5 $k6 $k101] {
            R 0 XADD $k IDMP p1 "init" * field "init"
            R 0 XCFGSET $k IDMP-DURATION 86400
        }

        set id0 [R 0 XADD $k0 IDMP p1 "r0" * field v0]
        set id1 [R 0 XADD $k1 IDMP p1 "r1" * field v1]
        set id2 [R 0 XADD $k2 IDMP p1 "r2" * field v2]
        set id4 [R 0 XADD $k4 IDMP p1 "r4" * field v4]
        set id5 [R 0 XADD $k5 IDMP p1 "r5" * field v5]
        set id6 [R 0 XADD $k6 IDMP p1 "r6" * field v6]
        set id101 [R 0 XADD $k101 IDMP p1 "r101" * field v101]

        foreach k [list $k0 $k1 $k2 $k4 $k5 $k6 $k101] {
            assert_equal 1 [dict get [R 0 XINFO STREAM $k] pids-tracked]
        }

        # Migrate [0-2] and [5-6] in a single IMPORT; slot 4 and 101 are outside both ranges.
        # After migration, trimmed slots are owned by node 1: use R 1 for those keys (R 0 replies MOVED).
        R 1 CLUSTER MIGRATION IMPORT 0 2 5 6
        wait_for_asm_done

        wait_for_condition 1000 10 {
            [R 1 EXISTS $k0] == 1 && [R 1 EXISTS $k1] == 1 && [R 1 EXISTS $k2] == 1 &&
            [R 1 EXISTS $k5] == 1 && [R 1 EXISTS $k6] == 1 &&
            [R 0 EXISTS $k4] == 1 && [R 0 EXISTS $k101] == 1
        } else {
            fail "Migrated streams missing on destination or survivors missing on source"
        }

        foreach k [list $k0 $k1 $k2 $k5 $k6] {
            assert_equal 1 [dict get [R 1 XINFO STREAM $k] pids-tracked]
        }
        assert_equal $id0 [R 1 XADD $k0 IDMP p1 "r0" * field dup]
        assert_equal $id1 [R 1 XADD $k1 IDMP p1 "r1" * field dup]
        assert_equal $id2 [R 1 XADD $k2 IDMP p1 "r2" * field dup]
        assert_equal $id5 [R 1 XADD $k5 IDMP p1 "r5" * field dup]
        assert_equal $id6 [R 1 XADD $k6 IDMP p1 "r6" * field dup]

        assert_equal 1 [dict get [R 0 XINFO STREAM $k4] pids-tracked]
        assert_equal 1 [dict get [R 0 XINFO STREAM $k101] pids-tracked]
        assert_equal $id4 [R 0 XADD $k4 IDMP p1 "r4" * field dup]
        assert_equal $id101 [R 0 XADD $k101 IDMP p1 "r101" * field dup]

        # cleanup
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 0 2 5 6
        wait_for_asm_done
        R 0 flushall
        R 0 debug asm-trim-method default
    }

    test {Test bgtrim IDMP: many streams; outer ranges migrated, inner + high slots kept} {
        # Many IDMP entries across the shard; only outer slot ranges migrate so most keys stay on
        # the source — selective trim vs a large stream_idmp_keys dict (same multi-range ASM path).
        R 0 debug asm-trim-method bg
        R 0 flushall

        set keys {}
        foreach slot {0 1 2 3 4 5 6 7 101 102 103} {
            lappend keys [slot_key $slot idmp]
        }

        foreach k $keys {
            R 0 XADD $k IDMP p1 "init" * field "init"
            R 0 XCFGSET $k IDMP-DURATION 86400
            R 0 XADD $k IDMP p1 "req" * field v1
            assert_equal 1 [dict get [R 0 XINFO STREAM $k] pids-tracked]
        }

        # Single IMPORT: ranges [0-1] and [6-7]; slots 2-5 and 101-103 are not trimmed on source.
        R 1 CLUSTER MIGRATION IMPORT 0 1 6 7
        wait_for_asm_done

        set kept_slots {2 3 4 5 101 102 103}
        # Trimmed slots are served by node 1 after migration; survivors stay on node 0.
        # wait_for_condition body must be a single expr (no foreach/set).
        wait_for_condition 1000 10 {
            [R 1 EXISTS [slot_key 0 idmp]] == 1 && [R 1 EXISTS [slot_key 1 idmp]] == 1 &&
            [R 1 EXISTS [slot_key 6 idmp]] == 1 && [R 1 EXISTS [slot_key 7 idmp]] == 1 &&
            [R 0 EXISTS [slot_key 2 idmp]] == 1 && [R 0 EXISTS [slot_key 3 idmp]] == 1 &&
            [R 0 EXISTS [slot_key 4 idmp]] == 1 && [R 0 EXISTS [slot_key 5 idmp]] == 1 &&
            [R 0 EXISTS [slot_key 101 idmp]] == 1 && [R 0 EXISTS [slot_key 102 idmp]] == 1 &&
            [R 0 EXISTS [slot_key 103 idmp]] == 1
        } else {
            fail "Selective IDMP trim did not match migrated slot ranges"
        }

        foreach slot $kept_slots {
            set k [slot_key $slot idmp]
            assert_equal 1 [dict get [R 0 XINFO STREAM $k] pids-tracked]
            R 0 XADD $k IDMP p1 "after_trim" * field x
        }

        # cleanup
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 0 1 6 7
        wait_for_asm_done
        R 0 flushall
        R 0 debug asm-trim-method default
    }

    test "Test bgtrim after a FAILOVER on destination side" {
        R 1 debug asm-trim-method bg
        R 4 debug asm-trim-method bg

        set loglines [count_log_lines -4]

        # Fill slot 0 on node-0 and migrate it to node-1 (with some delay)
        R 0 flushall
        set task_id [setup_slot_migration_with_delay 0 1 0 100 10000 1000]
        after 1000 ;# wait some time so that some keys are moved

        # Trigger a failover with force to simulate unreachable master and
        # verify unowned keys are trimmed once replica becomes master.
        failover_and_wait_for_done 4 force
        wait_for_log_messages -4 {"*Detected keys in slots that do not belong*Scheduling trim*"} $loglines 1000 10
        wait_for_condition 1000 10 {
            [R 1 dbsize] == 0 &&
            [R 4 dbsize] == 0
        } else {
            fail "Background trim did not happen"
        }

        # cleanup
        wait_for_cluster_propagation
        failover_and_wait_for_done 1
        R 0 config set rdb-key-save-delay 0
        R 1 debug asm-trim-method default
        R 4 debug asm-trim-method default
        wait_for_asm_done
    }

    test "CLUSTER SETSLOT is not allowed if there is a pending trim job" {
        R 0 debug asm-trim-method bg
        R 3 debug asm-trim-method bg

        # Fill slot 0 on node-0 and migrate it to node-1 (with some delay)
        R 0 flushall
        set task_id [setup_slot_migration_with_delay 0 1 0 100 10000 1000]

        # Pause will cancel the task and there will be a pending trim job
        # until writes are allowed again.
        R 1 client pause 100000 write ;# pause 100s
        wait_for_asm_done

        # CLUSTER SETSLOT is not allowed if there is a pending trim job.
        assert_error {*There is a pending trim job for slot 0*} {R 1 CLUSTER SETSLOT 0 STABLE}

        # Unpause the server, trim will be triggered and SETSLOT will be allowed
        R 1 client unpause
        R 1 CLUSTER SETSLOT 0 STABLE
    }
}

start_cluster 3 3 {tags {external:skip cluster} overrides {cluster-node-timeout 60000 cluster-allow-replica-migration no save ""}} {
    test "Test active trim after a successful migration" {
        R 0 debug asm-trim-method active
        R 3 debug asm-trim-method active
        populate_slot 500 -slot 0
        populate_slot 500 -slot 1
        populate_slot 500 -slot 3
        populate_slot 500 -slot 4

        # Migrate 1500 keys
        R 1 CLUSTER MIGRATION IMPORT 0 1 3 3
        wait_for_asm_done

        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_current_job_trimmed] == 1500 &&
            [CI 3 cluster_slot_migration_active_trim_running] == 0 &&
            [CI 3 cluster_slot_migration_active_trim_current_job_trimmed] == 1500
        } else {
            fail "trim failed"
        }

        assert_equal 1500 [CI 0 cluster_slot_migration_active_trim_current_job_keys]
        assert_equal 1500 [CI 3 cluster_slot_migration_active_trim_current_job_keys]

        assert_equal 500 [R 0 dbsize]
        assert_equal 500 [R 3 dbsize]
        assert_equal 1500 [R 1 dbsize]
        assert_equal 1500 [R 4 dbsize]
        assert_equal 0 [R 0 cluster countkeysinslot 0]
        assert_equal 0 [R 0 cluster countkeysinslot 1]
        assert_equal 0 [R 0 cluster countkeysinslot 3]
        assert_equal 500 [R 0 cluster countkeysinslot 4]

        # cleanup
        R 0 debug asm-trim-method default
        R 3 debug asm-trim-method default
        R 0 CLUSTER MIGRATION IMPORT 0 1 3 3
        wait_for_asm_done
        R 0 flushall
        R 1 flushall
    }

    test "Test multiple active trim jobs can be scheduled" {
        # Active trim will be scheduled but it won't run
        R 0 debug asm-trim-method active -1
        R 3 debug asm-trim-method active -1

        populate_slot 500 -slot 0
        populate_slot 500 -slot 1
        populate_slot 500 -slot 3
        populate_slot 500 -slot 4

        # Migrate 1500 keys
        R 1 CLUSTER MIGRATION IMPORT 0 1
        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 1 &&
            [CI 3 cluster_slot_migration_active_trim_running] == 1
        } else {
            fail "migrate failed"
        }

        # Migrate another slot and verify there are two trim tasks on the source
        R 1 CLUSTER MIGRATION IMPORT 3 3
        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 2 &&
            [CI 3 cluster_slot_migration_active_trim_running] == 2
        } else {
            fail "migrate failed"
        }

        # Enabled active trim and wait until it is completed.
        R 0 debug asm-trim-method active 0
        R 3 debug asm-trim-method active 0
        wait_for_asm_done

        assert_equal 500 [R 0 dbsize]
        assert_equal 500 [R 3 dbsize]
        assert_equal 0 [R 0 cluster countkeysinslot 0]
        assert_equal 0 [R 0 cluster countkeysinslot 1]
        assert_equal 0 [R 0 cluster countkeysinslot 3]
        assert_equal 500 [R 0 cluster countkeysinslot 4]

        # cleanup
        R 0 debug asm-trim-method default
        R 3 debug asm-trim-method default
        R 0 CLUSTER MIGRATION IMPORT 0 1 3 3
        wait_for_asm_done
        R 0 flushall
        R 1 flushall
    }

    test "Test active-trim clears partially imported keys on cancel" {
        R 1 debug asm-trim-method active
        R 4 debug asm-trim-method active

        # Rdb delivery will take 10 seconds
        R 0 config set rdb-key-save-delay 10000
        populate_slot 250 -slot 0
        populate_slot 250 -slot 1
        populate_slot 250 -slot 3
        populate_slot 250 -slot 4

        R 1 CLUSTER MIGRATION IMPORT 0 100
        after 2000
        R 1 CLUSTER MIGRATION CANCEL ALL
        wait_for_asm_done

        assert_morethan [CI 1 cluster_slot_migration_active_trim_current_job_keys] 0
        assert_morethan [CI 4 cluster_slot_migration_active_trim_current_job_trimmed] 0

        assert_equal 1000 [R 0 dbsize]
        assert_equal 1000 [R 3 dbsize]
        assert_equal 0 [R 1 dbsize]
        assert_equal 0 [R 4 dbsize]

        # Cleanup
        R 1 debug asm-trim-method default
        R 4 debug asm-trim-method default
        R 0 config set rdb-key-save-delay 0
    }

    test "Test active-trim clears partially imported keys on failover" {
        R 1 debug asm-trim-method active
        R 4 debug asm-trim-method active

        # Rdb delivery will take 10 seconds
        R 0 config set rdb-key-save-delay 10000

        populate_slot 250 -slot 0
        populate_slot 250 -slot 1
        populate_slot 250 -slot 3
        populate_slot 250 -slot 4

        set prev_trim_started_1 [CI 1 cluster_slot_migration_stats_active_trim_started]
        set prev_trim_started_4 [CI 4 cluster_slot_migration_stats_active_trim_started]

        R 1 CLUSTER MIGRATION IMPORT 0 100
        after 2000
        failover_and_wait_for_done 4
        wait_for_asm_done

        # Verify there is at least one trim job started
        assert_morethan [CI 1 cluster_slot_migration_stats_active_trim_started] $prev_trim_started_1
        assert_morethan [CI 4 cluster_slot_migration_stats_active_trim_started] $prev_trim_started_4

        assert_equal 1000 [R 0 dbsize]
        assert_equal 1000 [R 3 dbsize]
        assert_equal 0 [R 1 dbsize]
        assert_equal 0 [R 4 dbsize]

        # Cleanup
        failover_and_wait_for_done 1
        R 1 debug asm-trim-method default
        R 4 debug asm-trim-method default
        R 0 config set rdb-key-save-delay 0
        R 0 flushall
        R 1 flushall
    }

    test "Test import task does not start if active trim is in progress for the same slots" {
        # Active trim will be scheduled but it won't run
        R 0 flushall
        R 1 flushall
        R 0 debug asm-trim-method active -1

        populate_slot 500 -slot 0
        populate_slot 500 -slot 1

        # Migrate 1000 keys
        R 1 CLUSTER MIGRATION IMPORT 0 1
        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 1
        } else {
            fail "migrate failed"
        }

        # Try to migrate slots back
        R 0 CLUSTER MIGRATION IMPORT 0 1
        wait_for_log_messages 0 {"*Can not start import task*trim in progress for some of the slots*"} 0 1000 10

        # Enabled active trim and verify slots are imported back
        R 0 debug asm-trim-method active 0
        wait_for_asm_done

        assert_equal 1000 [R 0 dbsize]
        assert_equal 500 [R 0 cluster countkeysinslot 0]
        assert_equal 500 [R 0 cluster countkeysinslot 1]

        # cleanup
        R 0 debug asm-trim-method default
        R 0 flushall
    }

    test "Rdb save during active trim should skip keys in trimmed slots" {
        # Insert some delay to activate trim
        R 0 debug asm-trim-method active 1000
        R 0 config set repl-diskless-sync-delay 0
        R 0 flushall

        populate_slot 5000 -idx 0 -slot 0
        populate_slot 5000 -idx 0 -slot 1
        populate_slot 5000 -idx 0 -slot 2

        # Start migration and wait until trim is in progress
        R 1 CLUSTER MIGRATION IMPORT 0 1
        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 1 &&
            [S 0 rdb_bgsave_in_progress] == 0
        } else {
            puts "[CI 0 cluster_slot_migration_active_tasks]"
            puts "[CI 0 cluster_slot_migration_active_trim_running]"
            fail "trim failed"
        }

        # Trigger save during active trim
        R 0 save
        # Wait until the log contains a "keys skipped" message with a non-zero value
        wait_for_log_messages 0 {"*BGSAVE done, 5000 keys saved, [1-9]* keys skipped*"} 0 1000 10

        restart_server 0 yes no yes nosave
        assert_equal 5000 [R 0 dbsize]
        assert_equal 0 [R 0 cluster countkeysinslot 0]
        assert_equal 0 [R 0 cluster countkeysinslot 1]
        assert_equal 5000 [R 0 cluster countkeysinslot 2]

        # Cleanup
        wait_for_cluster_propagation
        wait_for_cluster_state "ok"
        R 0 flushall
        R 1 flushall
        R 0 save
        R 0 CLUSTER MIGRATION IMPORT 0 1
        wait_for_asm_done
    }

    test "AOF rewrite during active trim should skip keys in trimmed slots" {
        R 0 debug asm-trim-method active 1000
        R 0 config set repl-diskless-sync-delay 0
        R 0 config set aof-use-rdb-preamble no
        R 0 config set appendonly yes
        R 0 config rewrite
        R 0 flushall
        populate_slot 5000 -idx 0 -slot 0
        populate_slot 5000 -idx 0 -slot 1
        populate_slot 5000 -idx 0 -slot 2

        R 1 CLUSTER MIGRATION IMPORT 0 1
        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 1
        } else {
            puts "[CI 0 cluster_slot_migration_active_tasks]"
            puts "[CI 0 cluster_slot_migration_active_trim_running]"
            fail "trim failed"
        }

        wait_for_condition 50 100 {
            [S 0 rdb_bgsave_in_progress] == 0
        } else {
            fail "bgsave is in progress"
        }

        R 0 bgrewriteaof
        # Wait until the log contains a "keys skipped" message with a non-zero value
        wait_for_log_messages 0 {"*AOF rewrite done, [1-9]* keys saved, [1-9]* keys skipped*"} 0 1000 10

        restart_server 0 yes no yes nosave
        assert_equal 5000 [R 0 dbsize]
        assert_equal 0 [R 0 cluster countkeysinslot 0]
        assert_equal 0 [R 0 cluster countkeysinslot 1]
        assert_equal 5000 [R 0 cluster countkeysinslot 2]

        # cleanup
        R 0 config set appendonly no
        R 0 config rewrite
        restart_server 0 yes no yes nosave
        wait_for_cluster_propagation
        wait_for_cluster_state "ok"
        R 0 flushall
        R 1 flushall
        R 0 save
        R 0 CLUSTER MIGRATION IMPORT 0 1
        wait_for_asm_done
    }

    test "Pause actions will stop active trimming" {
        R 0 debug asm-trim-method active 1000
        R 0 config set repl-diskless-sync-delay 0
        R 0 flushall
        populate_slot 10000 -idx 0 -slot 0

        R 1 CLUSTER MIGRATION IMPORT 0 100
        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 1
        } else {
            puts "[CI 0 cluster_slot_migration_active_tasks]"
            puts "[CI 0 cluster_slot_migration_active_trim_running]"
            fail "trim failed"
        }

        # Pause the server and verify no keys are trimmed
        R 0 client pause 100000 write ;# pause 100s
        set prev [CI 0 cluster_slot_migration_active_trim_current_job_trimmed]
        after 1000 ; # wait some time to see if any keys are trimmed
        set curr [CI 0 cluster_slot_migration_active_trim_current_job_trimmed]
        assert_equal $prev $curr

        R 0 client unpause
        R 0 debug asm-trim-method default
        wait_for_asm_done
        assert_equal 0 [R 0 dbsize]

        # revert
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        assert_equal 10000 [R 0 dbsize]
    }

    foreach diskless_load {"disabled" "swapdb" "on-empty-db"} {
        test "Test fullsync cancels active trim (repl-diskless-load $diskless_load)" {
            R 3 debug asm-trim-method active -10
            R 3 config set repl-diskless-load $diskless_load
            R 0 flushall

            R 0 config set repl-diskless-sync-delay 0
            populate_slot 10000 -idx 0 -slot 0

            R 1 CLUSTER MIGRATION IMPORT 0 0
            wait_for_condition 1000 10 {
                [CI 0 cluster_slot_migration_active_tasks] == 0 &&
                [CI 0 cluster_slot_migration_active_trim_running] == 0 &&
                [CI 3 cluster_slot_migration_active_trim_running] == 1
            } else {
                puts "[CI 0 cluster_slot_migration_active_tasks]"
                puts "[CI 0 cluster_slot_migration_active_trim_running]"
                puts "[CI 3 cluster_slot_migration_active_trim_running]"
                fail "trim failed"
            }

            set prev_cancelled [CI 3 cluster_slot_migration_stats_active_trim_cancelled]
            R 0 config set client-output-buffer-limit "replica 1024 0 0"

            # Trigger a fullsync
            populate_slot 1 -idx 0 -size 2000000 -slot 2

            wait_for_condition 1000 10 {
                [CI 3 cluster_slot_migration_active_trim_running] == 0 &&
                [CI 3 cluster_slot_migration_stats_active_trim_cancelled] == $prev_cancelled + 1
            } else {
                puts "[CI 3 cluster_slot_migration_active_trim_running]"
                puts "[CI 3 cluster_slot_migration_stats_active_trim_cancelled]"
                fail "trim failed"
            }

            R 3 debug asm-trim-method active 0
            R 3 config set repl-diskless-load disabled
            R 0 CLUSTER MIGRATION IMPORT 0 0
            wait_for_asm_done
            wait_for_ofs_sync [Rn 0] [Rn 3]
            assert_equal 10001 [R 0 dbsize]
            assert_equal 10001 [R 3 dbsize]
            assert_equal 0 [R 1 dbsize]
            assert_equal 0 [R 4 dbsize]
            R 0 flushall
        }
    }

    test "Test importing slots while active-trim is in progress for the same slots on replica" {
       R 3 debug asm-trim-method active 10000
       R 0 flushall
       populate_slot 10000 -slot 0
       wait_for_ofs_sync [Rn 0] [Rn 3]

       # Wait until active trim is in progress on replica
       R 1 CLUSTER MIGRATION IMPORT 0 100
       wait_for_condition 1000 10 {
           [CI 0 cluster_slot_migration_active_tasks] == 0 &&
           [CI 0 cluster_slot_migration_active_trim_running] == 0 &&
           [CI 3 cluster_slot_migration_active_trim_running] == 1
       } else {
           puts "[CI 0 cluster_slot_migration_active_tasks]"
           puts "[CI 0 cluster_slot_migration_active_trim_running]"
           puts "[CI 3 cluster_slot_migration_active_trim_running]"
           fail "trim failed"
       }

       set loglines [count_log_lines -3]

       # Get slots back
       R 0 CLUSTER MIGRATION IMPORT 0 100
       wait_for_condition 1000 20 {
           [CI 0 cluster_slot_migration_active_tasks] == 1 &&
           [CI 0 cluster_slot_migration_active_trim_running] == 0 &&
           [CI 3 cluster_slot_migration_active_trim_running] == 1
       } else {
           fail "trim failed"
       }

       # Verify replica blocks master until trim is done
       wait_for_log_messages -3 {"*Blocking master client until trim job is done*"} $loglines 1000 30
       R 3 debug asm-trim-method active 0
       wait_for_log_messages -3 {"*Unblocking master client after active trim*"} $loglines 1000 30

       wait_for_asm_done
       wait_for_ofs_sync [Rn 0] [Rn 3]
       assert_equal 10000 [R 0 dbsize]
       assert_equal 10000 [R 3 dbsize]
       assert_equal 0 [R 1 dbsize]
       assert_equal 0 [R 4 dbsize]
    }

    test "TRIMSLOTS should not trim slots that this node is serving" {
        assert_error {*the slot 0 is served by this node*} {R 0 trimslots ranges 1 0 0}
        assert_error {*READONLY*} {R 3 trimslots ranges 1 0 100}
        assert_equal {OK} [R 0 trimslots ranges 1 16383 16383]
        assert_error {*READONLY*} {R 3 trimslots ranges 1 16383 16383}
    }

    test "Trigger multiple active trim jobs at the same time" {
        R 1 debug asm-trim-method active 0
        R 1 flushall

        set prev_trim_done [CI 1 cluster_slot_migration_stats_active_trim_completed]

        R 1 debug populate 1000 [slot_prefix 0] 100
        R 1 debug populate 1000 [slot_prefix 1] 100
        R 1 debug populate 1000 [slot_prefix 2] 100

        R 1 multi
        R 1 trimslots ranges 1 0 0
        R 1 trimslots ranges 1 1 1
        R 1 trimslots ranges 1 2 2
        R 1 exec

        wait_for_condition 1000 10 {
            [CI 1 cluster_slot_migration_stats_active_trim_completed] == $prev_trim_done + 3
        } else {
            fail "active trim failed"
        }

        R 1 flushall
        R 1 debug asm-trim-method default
    }

    test "Restart will clean up unowned slot keys" {
        R 1 flushall

        # generate 1000 keys belonging to slot 0
        R 1 debug populate 1000 [slot_prefix 0] 100
        assert {[scan [regexp -inline {keys\=([\d]*)} [R 1 info keyspace]] keys=%d] >= 1000}

        # restart node-1
        restart_server -1 true false true save
        wait_for_cluster_propagation
        wait_for_cluster_state "ok"

        # Node-1 has no keys since unowned slot 0 keys were cleaned up during restart
        assert {[scan [regexp -inline {keys\=([\d]*)} [R 1 info keyspace]] keys=%d] == {}}

        R 1 flushall
    }

    test "Test active trim is used when client tracking is used" {
        R 0 flushall
        R 1 flushall
        R 0 debug asm-trim-method default
        R 1 debug asm-trim-method default

        set prev_active_trim [CI 0 cluster_slot_migration_stats_active_trim_completed]

        # Setup a tracking client that is redirected to a pubsub client
        set rd_redirection [redis_deferring_client]
        $rd_redirection client id
        set redir_id [$rd_redirection read]
        $rd_redirection subscribe __redis__:invalidate
        $rd_redirection read ; # Consume the SUBSCRIBE reply.

        # setup tracking
        set key0 [slot_key 0 key]
        R 0 CLIENT TRACKING on REDIRECT $redir_id
        R 0 SET $key0 1
        R 0 GET $key0
        R 1 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done

        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_stats_active_trim_completed] == [expr $prev_active_trim + 1]
        } else {
            fail "active trim did not happen"
        }

        # Verify the tracking client received the invalidation message
        set msg [$rd_redirection read]
        set head [lindex $msg 0]

        if {$head eq "message"} {
            # RESP 2
            set got_key [lindex [lindex $msg 2] 0]
        } elseif {$head eq "invalidate"} {
            # RESP 3
            set got_key [lindex $msg 1 0]
        } else {
            fail "unexpected invalidation message: $msg"
        }
        assert_equal $got_key $key0

        # cleanup
        $rd_redirection close
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
        R 0 flushall
    }
}

set testmodule [file normalize tests/modules/atomicslotmigration.so]

start_cluster 3 6 [list tags {external:skip cluster modules} config_lines [list loadmodule $testmodule cluster-node-timeout 60000 cluster-allow-replica-migration no]] {
    test "Module api sanity" {
        R 0 asm.sanity ;# on master
        R 3 asm.sanity ;# on replica
    }

    test "Module replicate cross slot command" {
        set task_id [setup_slot_migration_with_delay 0 1 0 100]
        set listkey [slot_key 0 "asmlist"]
        # replicate cross slot command during migrating
        R 0 asm.lpush_replicate_crossslot_command $listkey "item1"

        # node 0 will fail due to cross slot
        wait_for_condition 2000 10 {
            [string match {*canceled*} [migration_status 0 $task_id state]] &&
            [string match {*cross slot*} [migration_status 0 $task_id last_error]]
        } else {
            fail "ASM task did not fail"
        }
        R 1 CLUSTER MIGRATION CANCEL ID $task_id

        # sanity check if lpush replicated correctly to the replica
        wait_for_ofs_sync [Rn 0] [Rn 3]
        assert_equal {item1} [R 0 lrange $listkey 0 -1]
        R 3 readonly
        assert_equal {item1} [R 3 lrange $listkey 0 -1]
    }

    test "RM_ResetDataset and RM_RdbLoad will cancel slot migration task" {
        # RM_ResetDataset and RM_RdbLoad both flush the whole dataset, so they
        # must cancel any ASM task on that node.
        foreach resetcmd {asm.reset_dataset asm.rdbload} {
            # node 0 is the source (migrate task), node 1 the destination (import task)
            foreach node {0 1} {
                R 0 flushall
                R 1 flushall
                set task_id [setup_slot_migration_with_delay 0 1 0 100]
                assert_equal 1 [CI $node cluster_slot_migration_active_tasks]

                assert_equal "OK" [R $node $resetcmd]
                assert_equal "canceled" [migration_status $node $task_id state]
                assert_equal 0 [CI $node cluster_slot_migration_active_tasks]

                # cleanup
                R 0 config set rdb-key-save-delay 0
                R 0 CLUSTER MIGRATION CANCEL ID $task_id
                R 1 CLUSTER MIGRATION CANCEL ID $task_id
                wait_for_asm_done
            }
        }
    }

    test "Test RM_ClusterCanAccessKeysInSlot" {
        # Test invalid slots
        assert_equal 0 [R 0 asm.cluster_can_access_keys_in_slot -1]
        assert_equal 0 [R 0 asm.cluster_can_access_keys_in_slot 20000]
        assert_equal 0 [R 2 asm.cluster_can_access_keys_in_slot 16384]
        assert_equal 0 [R 5 asm.cluster_can_access_keys_in_slot 16384]

        # Test on a master-replica pair
        assert_equal 1 [R 0 asm.cluster_can_access_keys_in_slot 0]
        assert_equal 1 [R 0 asm.cluster_can_access_keys_in_slot 100]
        assert_equal 1 [R 3 asm.cluster_can_access_keys_in_slot 0]
        assert_equal 1 [R 3 asm.cluster_can_access_keys_in_slot 100]

        # Test on a master-replica pair
        assert_equal 1 [R 2 asm.cluster_can_access_keys_in_slot 16383]
        assert_equal 1 [R 5 asm.cluster_can_access_keys_in_slot 16383]
    }

    test "Test RM_ClusterCanAccessKeysInSlot returns false for unowned slots" {
        # Active trim will be scheduled but it won't run
        R 0 debug asm-trim-method active -1
        R 3 debug asm-trim-method active -1

        setup_slot_migration_with_delay 0 1 0 100 3 1000000

        # Verify importing slots are not local
        assert_equal 0 [R 1 asm.cluster_can_access_keys_in_slot 0]
        assert_equal 0 [R 1 asm.cluster_can_access_keys_in_slot 100]
        assert_equal 0 [R 4 asm.cluster_can_access_keys_in_slot 0]
        assert_equal 0 [R 4 asm.cluster_can_access_keys_in_slot 100]

        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 1 &&
            [CI 3 cluster_slot_migration_active_trim_running] == 1
        } else {
            fail "migrate failed"
        }

        # Wait for config propagation before checking the slot ownership on replica
        wait_for_cluster_propagation

        # Verify slots that are being trimmed are not local
        assert_equal 0 [R 0 asm.cluster_can_access_keys_in_slot 0]
        assert_equal 0 [R 0 asm.cluster_can_access_keys_in_slot 100]
        assert_equal 0 [R 3 asm.cluster_can_access_keys_in_slot 0]
        assert_equal 0 [R 3 asm.cluster_can_access_keys_in_slot 100]

        # Enabled active trim and wait until it is completed.
        R 0 debug asm-trim-method active 0
        R 3 debug asm-trim-method active 0
        wait_for_asm_done
        wait_for_ofs_sync [Rn 0] [Rn 3]

        # Verify slots are local after migration
        assert_equal 1 [R 1 asm.cluster_can_access_keys_in_slot 0]
        assert_equal 1 [R 1 asm.cluster_can_access_keys_in_slot 100]
        assert_equal 1 [R 4 asm.cluster_can_access_keys_in_slot 0]
        assert_equal 1 [R 4 asm.cluster_can_access_keys_in_slot 100]

        # cleanup
        R 0 debug asm-trim-method default
        R 3 debug asm-trim-method default
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        R 0 flushall
        R 1 flushall
    }

    foreach trim_method {"active" "bg"} {
        test "Test cluster module notifications on a successful migration ($trim_method-trim)" {
            clear_module_event_log
            R 0 debug asm-trim-method $trim_method
            R 3 debug asm-trim-method $trim_method
            R 6 debug asm-trim-method $trim_method

            # Set a key in the slot range
            set key [slot_key 0 mykey]
            R 0 set $key "value"

            # Migrate the slot ranges
            set task_id [R 1 CLUSTER MIGRATION IMPORT 0 100 200 300]
            wait_for_asm_done

            set src_id [R 0 cluster myid]
            set dest_id [R 1 cluster myid]

            # Verify the events on source, both master and replica
            set migrate_event_log [list \
                "sub: cluster-slot-migration-migrate-started, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100,200-300" \
                "sub: cluster-slot-migration-migrate-completed, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100,200-300" \
            ]
            assert_equal [R 0 asm.get_cluster_event_log] $migrate_event_log
            assert_equal [R 3 asm.get_cluster_event_log] {}
            assert_equal [R 6 asm.get_cluster_event_log] {}

            # Verify the events on destination, both master and replica
            set import_event_log [list \
                "sub: cluster-slot-migration-import-started, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100,200-300" \
                "sub: cluster-slot-migration-import-completed, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100,200-300" \
            ]
            wait_for_condition 500 20 {
                [R 1 asm.get_cluster_event_log] eq $import_event_log &&
                [R 4 asm.get_cluster_event_log] eq $import_event_log &&
                [R 7 asm.get_cluster_event_log] eq $import_event_log
            } else {
                puts "R1: [R 1 asm.get_cluster_event_log]"
                puts "R4: [R 4 asm.get_cluster_event_log]"
                puts "R7: [R 7 asm.get_cluster_event_log]"
                fail "ASM import event not received"
            }

            # Verify the trim events
            if {$trim_method eq "active"} {
                set trim_event_log [list \
                    "sub: cluster-slot-migration-trim-started, slots:0-100,200-300" \
                    "keyspace: key_trimmed, key: $key" \
                    "sub: cluster-slot-migration-trim-completed, slots:0-100,200-300" \
                ]
            } else {
                set trim_event_log [list \
                    "sub: cluster-slot-migration-trim-background, slots:0-100,200-300" \
                ]
            }
            wait_for_condition 500 10 {
                [R 0 asm.get_cluster_trim_event_log] eq $trim_event_log &&
                [R 3 asm.get_cluster_trim_event_log] eq $trim_event_log &&
                [R 6 asm.get_cluster_trim_event_log] eq $trim_event_log
            } else {
                fail "ASM source trim event not received"
            }

            # cleanup
            R 0 CLUSTER MIGRATION IMPORT 0 100 200 300
            wait_for_asm_done
            clear_module_event_log
            reset_default_trim_method
            R 0 flushall
            R 1 flushall
        }

        test "Test cluster module notifications on a failed migration ($trim_method-trim)" {
            clear_module_event_log
            R 1 debug asm-trim-method $trim_method
            R 4 debug asm-trim-method $trim_method
            R 7 debug asm-trim-method $trim_method

            # Set a key in the slot range
            set key [slot_key 0 mykey]
            R 0 set $key "value"

            # Start migration and cancel it
            set task_id [setup_slot_migration_with_delay 0 1 0 100 0 2000000]
            # Wait until at least one key is moved to destination
            wait_for_condition 1000 10 {
                [scan [regexp -inline {keys\=([\d]*)} [R 1 info keyspace]] keys=%d] >= 1
            } else {
                fail "Key not moved to destination"
            }
            R 1 CLUSTER MIGRATION CANCEL ID $task_id
            wait_for_asm_done

            set src_id [R 0 cluster myid]
            set dest_id [R 1 cluster myid]

            # Verify the events on source, both master and replica
            set migrate_event_log [list \
                "sub: cluster-slot-migration-migrate-started, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
                "sub: cluster-slot-migration-migrate-failed, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
            ]
            assert_equal [R 0 asm.get_cluster_event_log] $migrate_event_log
            assert_equal [R 3 asm.get_cluster_event_log] {}
            assert_equal [R 6 asm.get_cluster_event_log] {}

            # Verify the events on destination, both master and replica
            set import_event_log [list \
                "sub: cluster-slot-migration-import-started, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
                "sub: cluster-slot-migration-import-failed, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
            ]
            wait_for_condition 500 10 {
                [R 1 asm.get_cluster_event_log] eq $import_event_log &&
                [R 4 asm.get_cluster_event_log] eq $import_event_log &&
                [R 7 asm.get_cluster_event_log] eq $import_event_log
            } else {
                fail "ASM import event not received"
            }

            # Verify the trim events on destination (partially imported keys are trimmed)
            if {$trim_method eq "active"} {
                set trim_event_log [list \
                    "sub: cluster-slot-migration-trim-started, slots:0-100" \
                    "keyspace: key_trimmed, key: $key" \
                    "sub: cluster-slot-migration-trim-completed, slots:0-100" \
                ]
            } else {
                set trim_event_log [list \
                    "sub: cluster-slot-migration-trim-background, slots:0-100" \
                ]
            }
            wait_for_condition 500 10 {
                [R 1 asm.get_cluster_trim_event_log] eq $trim_event_log &&
                [R 4 asm.get_cluster_trim_event_log] eq $trim_event_log &&
                [R 7 asm.get_cluster_trim_event_log] eq $trim_event_log
            } else {
                fail "ASM destination trim event not received"
            }

            # cleanup
            clear_module_event_log
            reset_default_trim_method
            wait_for_asm_done
            R 0 flushall
            R 1 flushall
        }

        test "Test cluster module notifications on failover ($trim_method-trim)" {
            # NOTE: cluster legacy may have a bug, multiple manual failover will fail,
            # so only perform one round of failover test, fix it later
            if {$trim_method eq "bg"} {
            clear_module_event_log
            R 1 debug asm-trim-method $trim_method
            R 4 debug asm-trim-method $trim_method
            R 7 debug asm-trim-method $trim_method

            # Set a key in the slot range
            set key [slot_key 0 mykey]
            R 0 set $key "value"

            # Start migration
            set task_id [setup_slot_migration_with_delay 0 1 0 100 0 2000000]
            # Wait until at least one key is moved to destination
            wait_for_condition 1000 10 {
                [scan [regexp -inline {keys\=([\d]*)} [R 1 info keyspace]] keys=%d] >= 1
            } else {
                fail "Key not moved to destination"
            }

            failover_and_wait_for_done 4
            wait_for_asm_done

            set src_id [R 0 cluster myid]
            set dest_id [R 1 cluster myid]

            # Verify the events on source, both master and replica
            set migrate_event_log [list \
                "sub: cluster-slot-migration-migrate-started, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
                "sub: cluster-slot-migration-migrate-failed, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
            ]
            assert_equal [R 0 asm.get_cluster_event_log] $migrate_event_log
            assert_equal [R 3 asm.get_cluster_event_log] {}
            assert_equal [R 6 asm.get_cluster_event_log] {}

            # Verify the events on destination, both master and replica
            set import_event_log [list \
                "sub: cluster-slot-migration-import-started, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
                "sub: cluster-slot-migration-import-failed, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
            ]
            wait_for_condition 500 20 {
                [R 1 asm.get_cluster_event_log] eq $import_event_log &&
                [R 4 asm.get_cluster_event_log] eq $import_event_log &&
                [R 7 asm.get_cluster_event_log] eq $import_event_log
            } else {
                puts "R1: [R 1 asm.get_cluster_event_log]"
                puts "R4: [R 4 asm.get_cluster_event_log]"
                puts "R7: [R 7 asm.get_cluster_event_log]"
                fail "ASM import event not received"
            }

            # Verify the trim events on destination (partially imported keys are trimmed)
            # NOTE: after failover, the new master will initiate the slot trimming,
            # and only slot 0 has data, so only slot 0 is trimmed
            if {$trim_method eq "active"} {
                set trim_event_log [list \
                    "sub: cluster-slot-migration-trim-started, slots:0-0" \
                    "keyspace: key_trimmed, key: $key" \
                    "sub: cluster-slot-migration-trim-completed, slots:0-0" \
                ]
            } else {
                set trim_event_log [list \
                    "sub: cluster-slot-migration-trim-background, slots:0-0" \
                ]
            }
            wait_for_condition 500 20 {
                [R 1 asm.get_cluster_trim_event_log] eq $trim_event_log &&
                [R 4 asm.get_cluster_trim_event_log] eq $trim_event_log &&
                [R 7 asm.get_cluster_trim_event_log] eq $trim_event_log
            } else {
                puts "R1: [R 1 asm.get_cluster_trim_event_log]"
                puts "R4: [R 4 asm.get_cluster_trim_event_log]"
                puts "R7: [R 7 asm.get_cluster_trim_event_log]"
                fail "ASM destination trim event not received"
            }

            # cleanup
            failover_and_wait_for_done 1
            clear_module_event_log
            reset_default_trim_method
            R 0 flushall
            R 1 flushall
        }
        }
    }

    foreach with_rdb {"with" "without"} {
        test "Test cluster module notifications when replica restart $with_rdb RDB during importing" {
            clear_module_event_log
            R 1 debug asm-trim-method $trim_method
            R 4 debug asm-trim-method $trim_method
            R 7 debug asm-trim-method $trim_method
            R 4 config set save ""

            set src_id [R 0 cluster myid]
            set dest_id [R 1 cluster myid]

            # Set a key in the slot range
            set key [slot_key 0 mykey]
            R 0 set $key "value"

            # Start migration, 2s delay
            set task_id [setup_slot_migration_with_delay 0 1 0 100 0 2000000]
            # Wait until at least one key is moved to destination
            wait_for_condition 1000 10 {
                [scan [regexp -inline {keys\=([\d]*)} [R 1 info keyspace]] keys=%d] >= 1
            } else {
                fail "Key not moved to destination"
            }
            wait_for_ofs_sync [Rn 1] [Rn 4]

            # restart node 4
            if {$with_rdb eq "with"} {
                restart_server -4 true false true save ;# rdb save
            } else {                
                restart_server -4 true false true nosave ;# no rdb saved
            }
            wait_for_cluster_propagation

            wait_for_asm_done

            # started and completed are paired, and not duplicated
            set import_event_log [list \
                "sub: cluster-slot-migration-import-started, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
                "sub: cluster-slot-migration-import-completed, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
            ]
            wait_for_condition 500 10 {
                [R 1 asm.get_cluster_event_log] eq $import_event_log &&
                [R 4 asm.get_cluster_event_log] eq $import_event_log &&
                [R 7 asm.get_cluster_event_log] eq $import_event_log
            } else {
                fail "ASM import event not received"
            }

            R 0 CLUSTER MIGRATION IMPORT 0 100
            wait_for_asm_done
            R 4 save ;# save an empty rdb to override previous one
            clear_module_event_log
            reset_default_trim_method
            R 0 flushall
            R 1 flushall
        }
    }

    test "Test cluster module notifications when replica is disconnected and full resync after importing" {
        clear_module_event_log
        R 1 debug asm-trim-method $trim_method
        R 4 debug asm-trim-method $trim_method
        R 7 debug asm-trim-method $trim_method

        set src_id [R 0 cluster myid]
        set dest_id [R 1 cluster myid]

        # Set a key in the slot range
        set key [slot_key 0 mykey]
        R 0 set $key "value"

        # Start migration, 2s delay
        set task_id [setup_slot_migration_with_delay 0 1 0 100 0 2000000]
        # Wait until at least one key is moved to destination
        wait_for_condition 1000 10 {
            [scan [regexp -inline {keys\=([\d]*)} [R 1 info keyspace]] keys=%d] >= 1
        } else {
            fail "Key not moved to destination"
        }
        wait_for_ofs_sync [Rn 1] [Rn 4]

        # puase node-4
        set r4_pid [S 4 process_id]
        pause_process $r4_pid

        # set a small repl-backlog-size and write some commands to make node-4
        # full resync when reconnecting after waking up
        set r1_full_sync [S 1 sync_full]
        R 1 config set repl-backlog-size 16kb
        R 1 client kill type replica
        set 1k_str [string repeat "a" 1024]
        for {set i 0} {$i < 2000} {incr i} {
            R 1 set [slot_key 6000] $1k_str
        }

        # after ASM task is completed, wake up node-4
        wait_for_condition 1000 10 {
            [CI 1 cluster_slot_migration_active_tasks] == 0 &&
            [CI 1 cluster_slot_migration_active_trim_running] == 0
        } else {
            fail "ASM tasks did not completed"
        }
        resume_process $r4_pid

        # make sure full resync happens
        wait_for_sync [Rn 4]
        wait_for_ofs_sync [Rn 1] [Rn 4]
        assert_morethan [S 1 sync_full] $r1_full_sync

        # started and completed are paired, and not duplicated
        set import_event_log [list \
            "sub: cluster-slot-migration-import-started, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
            "sub: cluster-slot-migration-import-completed, source_node_id:$src_id, destination_node_id:$dest_id, task_id:$task_id, slots:0-100" \
        ]
        wait_for_condition 500 10 {
            [R 1 asm.get_cluster_event_log] eq $import_event_log &&
            [R 4 asm.get_cluster_event_log] eq $import_event_log &&
            [R 7 asm.get_cluster_event_log] eq $import_event_log
        } else {
            fail "ASM import event not received"
        }

        # since ASM task is completed on node-1 before node-4 reconnects,
        # no trim event should be received on node-4
        assert_equal {} [R 4 asm.get_cluster_trim_event_log]

        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        clear_module_event_log
        reset_default_trim_method
        R 0 flushall
        R 1 flushall
    }

    test "Test new master can trim slots when migration is completed and failover occurs on source side" {
        R 0 asm.disable_trim ;# can not start slot trimming on source side
        set slot0_key [slot_key 0 mykey]
        R 0 set $slot0_key "value"

        # migrate slot 0 from #0 to #1, and wait it completed, but not allow to trim slots
        # on source node
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 0]
        wait_for_condition 1000 10 {
            [string match {*completed*} [migration_status 0 $task_id state]] &&
            [string match {*completed*} [migration_status 1 $task_id state]]
        } else {
            fail "ASM task did not complete"
        }
        # verify trim is not allowed on source node, and replica node doesn't have trim job either
        wait_for_ofs_sync [Rn 0] [Rn 3]
        assert_equal 1 [R 0 asm.trim_in_progress]
        assert_equal "value" [R 0 asm.read_pending_trim_key $slot0_key]
        assert_equal 0 [R 3 asm.trim_in_progress]
        assert_equal "value" [R 3 asm.read_pending_trim_key $slot0_key]

        set loglines [count_log_lines 0]

        # failover happens on source node, instance #3 become slave, #0 become master
        failover_and_wait_for_done 3
        R 0 asm.enable_trim ;# enable trim on old master

        # old master should cancel the pending trim job
        wait_for_log_messages 0 {"*Cancelling the pending trim job*"} $loglines 1000 10

        wait_for_ofs_sync [Rn 3] [Rn 0]
        # verify trim is allowed on new master, and the key is trimmed
        wait_for_condition 1000 10 {
            [R 3 asm.trim_in_progress] == 0 &&
            [R 3 asm.read_pending_trim_key $slot0_key] eq "" &&
            [R 0 asm.trim_in_progress] == 0 &&
            [R 0 asm.read_pending_trim_key $slot0_key] eq ""
        } else {
            fail "Trim did not complete"
        }

        # verify the trim events, use active trim since module is subscribed to trimmed event
        set trim_event_log [list \
            "sub: cluster-slot-migration-trim-started, slots:0-0" \
            "keyspace: key_trimmed, key: $slot0_key" \
            "sub: cluster-slot-migration-trim-completed, slots:0-0" \
        ]
        wait_for_condition 500 20 {
            [R 0 asm.get_cluster_trim_event_log] eq $trim_event_log &&
            [R 3 asm.get_cluster_trim_event_log] eq $trim_event_log &&
            [R 6 asm.get_cluster_trim_event_log] eq $trim_event_log
        } else {
            fail "ASM destination trim event not received"
        }

        # cleanup
        failover_and_wait_for_done 0
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
        clear_module_event_log
        reset_default_trim_method
        R 0 flushall
        R 1 flushall
    }

    test "Test module replicates commands at the beginning of slot migration " {
        R 0 flushall
        R 1 flushall

        # Sanity check
        assert_equal 0 [R 1 asm.read_keyless_cmd_val]
        assert_equal 0 [R 4 asm.read_keyless_cmd_val]

        # Enable module command replication and set a key to be replicated
        # Module will replicate two commands:
        #  1- A keyless command: asm.keyless_cmd
        #  2- SET command for the given key and value
        set keyname [slot_key 0 modulekey]
        R 0 asm.replicate_module_command 1 $keyname "value"

        setup_slot_migration_with_delay 0 1 0 100
        wait_for_asm_done
        wait_for_ofs_sync [Rn 1] [Rn 4]

        # Verify the commands are replicated
        assert_equal 1 [R 1 asm.read_keyless_cmd_val]
        assert_equal value [R 1 get $keyname]

        # Verify the commands are replicated to replica
        R 4 readonly
        assert_equal 1 [R 4 asm.read_keyless_cmd_val]
        assert_equal value [R 4 get $keyname]

        # cleanup
        R 0 asm.replicate_module_command 0 "" ""
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        R 0 flushall
        R 1 flushall
    }

    test "Test module replicates commands at the end of slot migration " {
        R 0 flushall
        R 1 flushall

        # asm.read_keyless_cmd_val returns a global counter that is never reset,
        # so capture the baseline instead of assuming a fixed value.
        set base_keyless [R 1 asm.read_keyless_cmd_val]

        # Enable module command replication at the end only.
        # The module will replicate on the MIGRATE_MODULE_PROPAGATE_END event:
        #  1- A keyless command: asm.keyless_cmd
        #  2- SET command for the end key and value
        set endkeyname [slot_key 0 moduleendkey]
        R 0 asm.replicate_module_command 1 $endkeyname "endvalue" 1

        setup_slot_migration_with_delay 0 1 0 100
        wait_for_asm_done
        wait_for_ofs_sync [Rn 1] [Rn 4]

        # Verify the commands replicated at the end. The keyless command is
        # propagated once at the end, so the counter increases by 1.
        assert_equal [expr {$base_keyless + 1}] [R 1 asm.read_keyless_cmd_val]
        assert_equal endvalue [R 1 get $endkeyname]

        # Verify the commands are replicated to replica
        R 4 readonly
        assert_equal [expr {$base_keyless + 1}] [R 4 asm.read_keyless_cmd_val]
        assert_equal endvalue [R 4 get $endkeyname]

        # cleanup
        R 0 asm.replicate_module_command 0 "" "" 1
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
        R 0 flushall
        R 1 flushall
    }

    test "Test subcommand propagation during slot migration" {
        R 0 flushall
        R 1 flushall
        set task_id [setup_slot_migration_with_delay 0 1 0 100]

        set key [slot_key 0 mykey]
        R 0 asm.parent set $key "value" ;# execute a module subcommand
        wait_for_asm_done
        assert_equal "value" [R 1 GET $key]

        # cleanup
        R 0 cluster migration import 0 100
        wait_for_asm_done
    }

    test "Test trim method selection based on module keyspace subscription" {
        R 0 debug asm-trim-method default
        R 1 debug asm-trim-method default

        R 0 flushall
        R 1 flushall

        populate_slot 10 -idx 0 -slot 0

        # Make sure module is subscribed to NOTIFY_KEY_TRIMMED event. In this
        # case, active trim must be used.
        R 0 asm.subscribe_trimmed_event 1
        set loglines [count_log_lines 0]
        R 1 CLUSTER MIGRATION IMPORT 0 15
        wait_for_asm_done
        wait_for_log_messages 0 {"*Active trim scheduled for slots: 0-15*"} $loglines 1000 10

        # Move slots back to node-0. Make sure module is not subscribed to
        # NOTIFY_KEY_TRIMMED event. In this case, background trim must be used.
        R 1 asm.subscribe_trimmed_event 0
        set loglines [count_log_lines -1]
        R 0 CLUSTER MIGRATION IMPORT 0 15
        wait_for_asm_done
        wait_for_log_messages -1 {"*Background trim started for slots: 0-15*"} $loglines 1000 10

        # cleanup
        wait_for_asm_done
        R 0 asm.subscribe_trimmed_event 1
        R 1 asm.subscribe_trimmed_event 1
        R 0 flushall
        R 1 flushall
    }

    test "Verify trimmed key value can be read in the server event callback" {
        R 0 flushall
        set key [slot_key 0]
        set value "value123random"
        R 0 set $key $value

        R 1 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
        wait_for_condition 1000 10 {
            [R 0 asm.get_last_deleted_key] eq "keyevent: key: $key, value: $value"
        } else {
            fail "Last deleted key event not received"
        }

        # cleanup
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
    }

    test "Verify module cannot open a key in a slot that is being trimmed" {
        R 0 flushall
        R 0 debug asm-trim-method active -1 ;# disable active trim

        set key [slot_key 0]
        R 0 set $key value

        R 1 CLUSTER MIGRATION IMPORT 0 0
        wait_for_condition 1000 10 {
            [CI 0 cluster_slot_migration_active_tasks] == 0 &&
            [CI 1 cluster_slot_migration_active_tasks] == 0 &&
            [CI 0 cluster_slot_migration_active_trim_running] == 1
        } else {
            fail "migrate failed"
        }

        # We cannot open the key since it is in a slot being trimmed
        assert_equal {} [R 0 asm.get $key]

        # cleanup
        R 0 debug asm-trim-method default
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
    }

    test "Test RM_ClusterGetLocalSlotRanges" {
       assert_equal [R 0 asm.cluster_get_local_slot_ranges] {{0 5461}}
       assert_equal [R 3 asm.cluster_get_local_slot_ranges] {{0 5461}}

       R 0 cluster migration import 5463 6000
       wait_for_asm_done
       wait_for_cluster_propagation
       assert_equal [R 0 asm.cluster_get_local_slot_ranges] {{0 5461} {5463 6000}}
       assert_equal [R 3 asm.cluster_get_local_slot_ranges] {{0 5461} {5463 6000}}

       R 0 cluster migration import 5462 5462 6001 10922
       wait_for_asm_done
       wait_for_cluster_propagation
       assert_equal [R 0 asm.cluster_get_local_slot_ranges] {{0 10922}}
       assert_equal [R 3 asm.cluster_get_local_slot_ranges] {{0 10922}}
       assert_equal [R 1 asm.cluster_get_local_slot_ranges] {}
       assert_equal [R 4 asm.cluster_get_local_slot_ranges] {}
    }

    test "Test RM_GetClusterNodeSlotRanges for local node" {
        set local_id [R 0 cluster myid]
        set ranges [R 0 asm.get_cluster_node_slot_ranges $local_id]
        set local_ranges [R 0 asm.cluster_get_local_slot_ranges]
        assert_equal $ranges $local_ranges
    }

    test "Test RM_GetClusterNodeSlotRanges for remote node" {
        set node2_id [R 2 cluster myid]
        set ranges [R 0 asm.get_cluster_node_slot_ranges $node2_id]
        set remote_ranges [R 2 asm.cluster_get_local_slot_ranges]
        assert_equal $ranges $remote_ranges
    }

    test "Test RM_GetClusterNodeSlotRanges for non-existent node" {
        set ranges [R 0 asm.get_cluster_node_slot_ranges "0000000000000000000000000000000000000000"]
        assert_equal $ranges {}
    }

    test "Test RM_GetClusterNodeSlotRanges for replica returns master slots" {
        set replica3_id [R 3 cluster myid]
        set ranges [R 0 asm.get_cluster_node_slot_ranges $replica3_id]
        set master_ranges [R 0 asm.cluster_get_local_slot_ranges]
        assert_equal $ranges $master_ranges
    }
}

set testmodule [file normalize tests/modules/atomicslotmigration.so]

start_cluster 2 0 [list tags {external:skip cluster modules} config_lines [list loadmodule $testmodule cluster-node-timeout 60000 cluster-allow-replica-migration no appendonly yes]] {
    test "TRIMSLOTS in AOF will work synchronously on restart" {
        # When TRIMSLOTS is replayed from AOF during restart, it must execute
        # synchronously rather than using active trim. This prevents race
        # conditions where subsequent AOF commands might operate on keys
        # that should have been trimmed.

        # Subscribe to key trimmed event to force active trim
        R 0 asm.subscribe_trimmed_event 1
        populate_slot 1000 -slot 0
        populate_slot 1000 -slot 1
        R 1 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done

        # verify active trim is used
        assert_equal 1 [CI 0 cluster_slot_migration_stats_active_trim_completed]

        # restart server and verify aof is loaded
        restart_server 0 yes no yes nosave
        assert {[scan [regexp -inline {aof_current_size:([\d]*)} [R 0 info persistence]] aof_current_size=%d] > 0}
        wait_for_cluster_state "ok"

        # verify TRIMSLOTS in AOF is executed synchronously
        assert_equal 0 [CI 0 cluster_slot_migration_stats_active_trim_completed]
        assert_equal 1000 [R 0 dbsize]

        # cleanup
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
        assert_equal 2000 [R 0 dbsize]
        R 0 flushall
        R 1 flushall
        clear_module_event_log

    }

    test "Test trim is disabled when module requests it" {
        R 0 asm.disable_trim

        set slot0_key [slot_key 0 mykey]
        R 0 set $slot0_key "value"
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 0]
        wait_for_condition 1000 10 {
            [string match {*completed*} [migration_status 0 $task_id state]]
        } else {
            fail "ASM task did not complete"
        }
        # since we disable trim, the key should still exist on source,
        # we can read it with REDISMODULE_OPEN_KEY_ACCESS_TRIMMED flag
        assert_equal "value" [R 0 asm.read_pending_trim_key $slot0_key]
        assert_equal 1 [R 0 asm.trim_in_progress]

        # enable trim and verify the key is trimmed
        R 0 asm.enable_trim
        wait_for_condition 1000 10 {
            [R 0 asm.read_pending_trim_key $slot0_key] eq "" &&
            [R 0 asm.trim_in_progress] == 0
        } else {
            fail "Trim did not complete"
        }
        wait_for_asm_done
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
        clear_module_event_log
    }

    test "Can not start new asm task when trim is not allowed" {
        # start a migration task, wait it completed but not allow to trim slots
        R 0 asm.disable_trim
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 0]
        wait_for_condition 1000 10 {
            [string match {*completed*} [migration_status 0 $task_id state]]
        } else {
            fail "ASM task did not complete"
        }
        # Can not start new migrating task since trim is disabled
        set task_id [R 1 CLUSTER MIGRATION IMPORT 1 1]
        wait_for_condition 1000 10 {
            [string match {*fail*} [migration_status 1 $task_id state]] &&
            [string match {*Trim is disabled by module*} [migration_status 1 $task_id last_error]]
        } else {
            fail "ASM task did not fail"
        }
        R 0 asm.enable_trim
        wait_for_asm_done

        # start a migration task, wait it completed but not allow to trim slots
        R 0 asm.disable_trim
        set task_id [R 1 CLUSTER MIGRATION IMPORT 2 2]
        wait_for_condition 1000 10 {
            [string match {*completed*} [migration_status 0 $task_id state]]
        } else {
            fail "ASM task did not complete"
        }
        set logline [count_log_lines 0]
        # Can not start new importing task since trim is disabled
        set task_id [R 0 CLUSTER MIGRATION IMPORT 0 1]
        wait_for_log_messages 0 {"*Can not start import task*trim is disabled by module*"} $logline 1000 10
        R 0 asm.enable_trim
        wait_for_asm_done
    }
}

start_cluster 2 2 [list tags {external:skip cluster modules} config_lines [list cluster-node-timeout 60000 cluster-allow-replica-migration no]] {
    test "Slot stats are not tracked for imported data on masters and replicas" {
        # Migrate slot 0 from node 0 to node 1 with a 2s default delay so the live
        # write below is applied as imported data.
        setup_slot_migration_with_delay 0 1 0 0

        # Forward a write while slot 0 is being imported.
        set import_key [slot_key 0 import_key]
        R 0 SET $import_key value
        wait_for_asm_done
        R 0 CONFIG SET rdb-key-save-delay 0

        # The destination master and replica have all imported keys, but do not
        # count the commands used to apply them as slot CPU or network activity.
        foreach node {1 3} {
            assert {$import_key in [R $node CLUSTER GETKEYSINSLOT 0 10]}
            set slot_stats [R $node CLUSTER SLOT-STATS SLOTSRANGE 0 0]
            assert_equal 1 [llength $slot_stats]
            set stats [lindex $slot_stats 0 1]
            # There is key-count, but no cpu-usec network-bytes-in/out.
            assert_equal 3 [dict get $stats key-count]
            foreach metric {cpu-usec network-bytes-in network-bytes-out} {
                assert_equal 0 [dict get $stats $metric]
            }
        }

        # The source master and replica no longer retain keys or statistics for
        # the migrated slot.
        foreach node {0 2} {
            assert_equal {} [R $node CLUSTER GETKEYSINSLOT 0 10]
            assert_equal {} [R $node CLUSTER SLOT-STATS SLOTSRANGE 0 0]
        }

        # Commands issued after the migration must be tracked by both the new
        # master and its replica.
        R 1 SET $import_key updated
        wait_for_ofs_sync [Rn 1] [Rn 3]
        foreach node {1 3} {
            set slot_stats [R $node CLUSTER SLOT-STATS SLOTSRANGE 0 0]
            set stats [lindex $slot_stats 0 1]
            assert {[dict get $stats network-bytes-in] > 0}
        }

        # Migrate slot back to node 0.
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
    }

    test "Sharded pub/sub channels are unsubscribed after slot migration" {
        set channelname [slot_key 0 myshardchan]

        # Subscribe to the channel on the source master's replica(node 2).
        set rd [redis_deferring_client -2]
        $rd ssubscribe $channelname
        $rd read

        # Migrate slot 0 from node 0 to node 1.
        R 1 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done

        # Verify the replica client receives sunsubscribe for the migrated slot.
        set msg [$rd read]
        assert {"sunsubscribe" eq [lindex $msg 0]}
        assert {$channelname eq [lindex $msg 1]}
        assert {"0" eq [lindex $msg 2]}
        $rd close

        # cleanup: migrate slot back to node 0
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
    }
}

start_server {tags "cluster external:skip"} {
    test "Test RM_ClusterGetLocalSlotRanges without cluster" {
        r module load $testmodule
        assert_equal [r asm.cluster_get_local_slot_ranges] {{0 16383}}
    }
}

start_server {tags "cluster external:skip"} {
    test "Test RM_GetClusterNodeSlotRanges without cluster" {
        r module load $testmodule
        set local_id "nonexistent-node-id"
        set ranges [r asm.get_cluster_node_slot_ranges $local_id]
        assert_equal $ranges {}
    }
}
}

# redis-cli --cluster reshard/rebalance automatically uses atomic slot migration.
#
# 3 masters, no replicas. continuous_slot_allocation distributes slots as:
#   node 0: 0-5461     (5462 slots)
#   node 1: 5462-10922 (5461 slots)
#   node 2: 10923-16383 (5461 slots)
set testmodule [file normalize tests/modules/atomicslotmigration.so]
start_cluster 3 0 [list tags {external:skip cluster tls:skip modules} config_lines [list loadmodule $testmodule cluster-node-timeout 60000]] {
    set id0 [R 0 cluster myid]
    set id1 [R 1 cluster myid]

    test "redis-cli --cluster reshard automatically uses atomic slot migration" {
        # Move the lowest 1000 slots (0-999) from node 0 to node 1 using ASM.
        clear_module_event_log
        exec src/redis-cli --cluster reshard 127.0.0.1:[get_port 0] \
            --cluster-from $id0 --cluster-to $id1 \
            --cluster-slots 1000 --cluster-yes
        wait_for_asm_done

        # Non-empty event logs confirm redis-cli used ASM.
        assert {[R 0 asm.get_cluster_event_log] ne {}}
        assert {[R 1 asm.get_cluster_event_log] ne {}}

        assert_equal {{1000 5461}} [R 0 asm.cluster_get_local_slot_ranges]
        assert_equal {{0 999} {5462 10922}} [R 1 asm.cluster_get_local_slot_ranges]
    }

    test "redis-cli --cluster rebalance automatically uses atomic slot migration" {
        # Rebalance distributes 16384 slots evenly across the 3 nodes.
        # (0-999) will be moved back to node 0.
        ensure_node_owns_slots 1 0 999
        clear_module_event_log
        exec src/redis-cli --cluster rebalance 127.0.0.1:[get_port 0] --cluster-yes
        wait_for_asm_done
        # Non-empty event logs confirm redis-cli used ASM.
        assert {[R 1 asm.get_cluster_event_log] ne {}}
        assert {[R 0 asm.get_cluster_event_log] ne {}}

        assert_equal {{0 5461}} [R 0 asm.cluster_get_local_slot_ranges]
        assert_equal {{5462 10922}} [R 1 asm.cluster_get_local_slot_ranges]
        assert_equal {{10923 16383}} [R 2 asm.cluster_get_local_slot_ranges]
    }
}

start_cluster 3 3 {tags {external:skip cluster} overrides {cluster-node-timeout 60000 cluster-allow-replica-migration no}} {
    # A template-encoded HIMPORT SET issued to the SOURCE while a slot migration
    # is in progress.
    test "ASM forwards a live HIMPORT SET on the source to dest master+replica" {
        R 0 flushall
        # Migrate slots 0-100 from node 0 to node 1, with a per-key save delay
        # so the live HIMPORT writes below land while the migration is still streaming.
        set task_id [setup_slot_migration_with_delay 0 1 0 100 2 1000000]

        # Write template keys during ASM
        set lp_short_fields [slot_key 0 lp1]
        R 0 himport prepare fieldset1 f1 f2 f3 f4 f5
        R 0 himport set $lp_short_fields fieldset1 v1 v2 v3 v4 v5
        assert_equal {template-listpack} [R 0 object encoding $lp_short_fields]
        
        set lp_long_fields [slot_key 0 lp2]
        R 0 himport prepare fieldset2 f1 f2 f3 [string repeat e 100]
        R 0 himport set $lp_long_fields fieldset2 v1 v2 v3 v4
        assert_equal {template-listpack} [R 0 object encoding $lp_long_fields]
        
        set arr_short_fields [slot_key 0 ar1]
        R 0 himport prepare fieldset3 f1 f2 f3
        R 0 himport set $arr_short_fields fieldset3 v1 [string repeat z 100] v3
        assert_equal {template-array} [R 0 object encoding $arr_short_fields]
        
        set arr_long_fields [slot_key 0 ar2]
        R 0 himport prepare fieldset4 f1 f2 f3 [string repeat y 100]
        R 0 himport set $arr_long_fields fieldset4 v1 v2 v3 [string repeat y 100]
        assert_equal {template-array} [R 0 object encoding $arr_long_fields]

        set keys [list $lp_short_fields $lp_long_fields $arr_short_fields $arr_long_fields]
        set src_digest [R 0 debug digest-value {*}$keys]
        R 0 himport discardall

        # Wait for the migration to complete
        wait_for_asm_done
        R 0 config set rdb-key-save-delay 0

        # All keys reached the dest master and its replica with identical contents.
        assert_equal $src_digest [R 1 debug digest-value {*}$keys]
        wait_for_ofs_sync [Rn 1] [Rn 4]
        R 4 readonly
        assert_equal $src_digest [R 4 debug digest-value {*}$keys]

        # Verify template and template-key count on both source and destination
        wait_for_condition 50 100 {
            [S 0 hash_templates] == 0 && [S 3 hash_templates] == 0 &&
            [S 0 hash_template_keys] == 0 && [S 3 hash_template_keys] == 0 &&
            [S 1 hash_templates] == 4 && [S 4 hash_templates] == 4 &&
            [S 1 hash_template_keys] == 4 && [S 4 hash_template_keys] == 4
        } else {
            fail "templates not replicated correctly"
        }

        # DEL frees the templates on master + replica.
        foreach k [list $lp_short_fields $lp_long_fields $arr_short_fields $arr_long_fields] {
            R 1 del $k
        }
        wait_for_ofs_sync [Rn 1] [Rn 4]
        foreach k [list $lp_short_fields $lp_long_fields $arr_short_fields $arr_long_fields] {
            assert_equal 0 [R 1 exists $k]
            assert_equal 0 [R 4 exists $k]
        }
        wait_for_condition 50 100 {
            [S 1 hash_templates] == 0 && [S 4 hash_templates] == 0 &&
            [S 1 hash_template_keys] == 0 && [S 4 hash_template_keys] == 0
        } else {
            fail "templates not deleted"
        }

        # Cleanup
        R 0 CLUSTER MIGRATION IMPORT 0 100
        wait_for_asm_done
    }

    test "ASM forwards config-selected BITOP representation" {
        R 0 flushall
        R 1 flushall

        set source1 [slot_key 0 bitop:s1]
        set source2 [slot_key 0 bitop:s2]
        set dest [slot_key 0 bitop:out]
        set old_source_default [lindex [R 0 config get bitmap-default-roaring] 1]
        set old_dest_default [lindex [R 1 config get bitmap-default-roaring] 1]

        R 0 config set bitmap-default-roaring yes
        R 1 config set bitmap-default-roaring no
        R 0 set $source1 [binary format H* f0]
        R 0 set $source2 [binary format H* 0f]

        # Keep the slot in the streaming phase while the live BITOP is issued.
        set task_id [setup_slot_migration_with_delay 0 1 0 0 2 1000000]
        assert_equal 1 [R 0 bitop or $dest $source1 $source2]
        assert_equal bitmap [R 0 type $dest]
        set source_digest [R 0 debug digest-value $source1 $source2 $dest]

        wait_for_asm_done
        R 0 config set rdb-key-save-delay 0

        # BITROAROP carries the destination and sources through the import
        # stream, preserving the source-selected representation despite the
        # destination's opposite local default.
        assert_equal bitmap [R 1 type $dest]
        assert_equal [binary format H* ff] [R 1 debug bitmap-raw $dest]
        assert_equal $source_digest [R 1 debug digest-value $source1 $source2 $dest]
        wait_for_ofs_sync [Rn 1] [Rn 4]
        R 4 readonly
        assert_equal bitmap [R 4 type $dest]
        assert_equal $source_digest [R 4 debug digest-value $source1 $source2 $dest]

        R 0 config set bitmap-default-roaring $old_source_default
        R 1 config set bitmap-default-roaring $old_dest_default

        # Restore slot ownership for the following tests.
        R 0 CLUSTER MIGRATION IMPORT 0 0
        wait_for_asm_done
    }

    test "ASM stress: 4000 template keys, half streamed live during migration" {
        # Create template keys on node 0 in slot 0. Each template is shared by 2 keys
        proc asm_load_tmpl_keys {lo hi} {
            set rd [Rn 0]
            R 0 deferred 1
            deferred_batch $rd [expr {($hi - $lo) / 2}] { set t [expr {$lo / 2 + $i}]; $rd himport prepare fs$t f$t }
            deferred_batch $rd [expr {$hi - $lo}] { set j [expr {$lo + $i}]; $rd himport set [slot_key 0 k$j] fs[expr {$j / 2}] v$j }
            R 0 deferred 0
        }

        R 0 flushall
        R 1 flushall
        set n 4000
        set half [expr {$n / 2}]
        set ntmpl [expr {$n / 2}]  ;# 2 keys share each template

        # First half created: migrated in the bulk snapshot.
        asm_load_tmpl_keys 0 $half

        # Migrate slot 0 with delay
        set task_id [setup_slot_migration_with_delay 0 1 0 0 2 2000]

        # Second half: live HIMPORT SETs arriving on the source during migration.
        asm_load_tmpl_keys $half $n

        # Get source digest (still owns all the keys)
        set src_digest [R 0 debug digest]
        R 0 himport discardall

        wait_for_asm_done
        R 0 config set rdb-key-save-delay 0

        # Everything reached the dest master + replica; source drained to zero.
        wait_for_ofs_sync [Rn 1] [Rn 4]
        wait_for_condition 50 100 {
            [S 0 hash_templates] == 0 && [S 0 hash_template_keys] == 0 &&
            [S 1 hash_templates] == $ntmpl && [S 1 hash_template_keys] == $n &&
            [S 4 hash_templates] == $ntmpl && [S 4 hash_template_keys] == $n
        } else {
            fail "counts src [S 0 hash_templates]/[S 0 hash_template_keys]\
                  dst [S 1 hash_templates]/[S 1 hash_template_keys]\
                  rep [S 4 hash_templates]/[S 4 hash_template_keys]"
        }

        # Spot check keys from both halves survived intact on master and replica.
        R 4 readonly
        foreach i {0 1999 2000 3999} {
            set expect "f[expr {$i / 2}] v$i"
            assert_equal $expect [R 1 hgetall [slot_key 0 k$i]]
            assert_equal $expect [R 4 hgetall [slot_key 0 k$i]]
        }

        # Byte-identical end to end: source-before == dest master == dest replica.
        assert_equal $src_digest [R 1 debug digest]
        assert_equal $src_digest [R 4 debug digest]
    }
}

start_cluster 3 3 {tags {external:skip cluster} overrides {cluster-node-timeout 60000 cluster-allow-replica-migration no}} {
    test "BLESS level survives atomic slot migration" {
        # Keys in slot 0 (owned by node 0): a blessed string, a plain string, and
        # a blessed small list. The list is a small non-string object, so ASM
        # migrates it via the RESTORE (dump) path + a follow-up BLESS SET command,
        # unlike the string which uses the AOF/rewrite path - covers both.
        set kb [slot_key 0 blessed]
        set kp [slot_key 0 plain]
        set kl [slot_key 0 blessedlist]
        R 0 set $kb v0
        R 0 set $kp v1
        R 0 rpush $kl a b c
        assert_equal 1 [R 0 bless set $kb no-evict]
        assert_equal 1 [R 0 bless set $kl no-evict]
        assert_equal 2 [llength [lindex [R 0 bless scan 0 no-evict] 1]]

        # Atomically migrate slots 0-100 from node 0 to node 1.
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 100]
        wait_for_asm_done
        assert_equal "completed" [migration_status 1 $task_id state]

        # New owner (node 1): data and bless level carried over the ASM channel,
        # for both the string (AOF path) and the list (RESTORE + follow-up BLESS).
        assert_equal v0 [R 1 get $kb]
        assert_equal {a b c} [R 1 lrange $kl 0 -1]
        assert_equal {NO-EVICT} [R 1 bless get $kb]
        assert_equal {NO-EVICT} [R 1 bless get $kl]
        assert_equal {}         [R 1 bless get $kp]
        assert_equal 2 [llength [lindex [R 1 bless scan 0 no-evict] 1]]

        # Its replica (node 4) received the bless too. GET isn't a write command,
        # so a READONLY-mode client is served locally by the replica in cluster mode.
        wait_for_ofs_sync [Rn 1] [Rn 4]
        R 4 readonly
        assert_equal {NO-EVICT} [R 4 bless get $kb]

        # Former owner (node 0) drops the migrated key from its index once the
        # source trim runs (background trim moves the slot-partitioned index).
        wait_for_condition 50 100 {
            [llength [lindex [R 0 bless scan 0 no-evict] 1]] == 0
        } else {
            fail "former owner still lists [llength [lindex [R 0 bless scan 0 no-evict] 1]] blessed key(s) after migration+trim"
        }
    }

    # A vector set is a module type, so ASM migrates it via RESTORE whatever its
    # size, followed by BLESS SET. Builds with SKIP_VEC_SETS=yes have no VADD.
    if {[server_has_command vadd]} {
    test "BLESS level of a vector set survives atomic slot migration" {
        # Migrate slots 0-100 from node 1 to node 0, holding only a blessed vector set.
        ensure_node_owns_slots 1 0 100
        R 1 flushall
        set kv [slot_key 0 blessedvset]
        R 1 vadd $kv VALUES 3 1 0 0 e1
        R 1 vadd $kv VALUES 3 0 1 0 e2
        assert_equal 1 [R 1 bless set $kv no-evict]

        set task_id [R 0 CLUSTER MIGRATION IMPORT 0 100]
        wait_for_asm_done
        assert_equal "completed" [migration_status 0 $task_id state]

        # New owner (node 0) and its replica (node 3).
        wait_for_ofs_sync [Rn 0] [Rn 3]
        R 3 readonly
        foreach node {0 3} {
            assert_equal 2 [R $node vcard $kv]
            assert_equal {NO-EVICT} [R $node bless get $kv]
            assert_equal [list 0 [list $kv]] [R $node bless scan 0 no-evict]
            assert_equal 1 [S $node blessed_keys]
        }

        # BLESS SCAN hides slots a node doesn't own, so check that the former
        # owner's trim dropped the key from the index through INFO.
        wait_for_condition 50 100 {
            [S 1 blessed_keys] == 0 && [S 4 blessed_keys] == 0
        } else {
            fail "former owner still counts blessed key(s) after the trim: node 1 [S 1 blessed_keys], node 4 [S 4 blessed_keys]"
        }
    }
    }
}

start_cluster 3 3 {tags {external:skip cluster} overrides {cluster-node-timeout 60000 cluster-allow-replica-migration no}} {
    test "ASM reports snapshot progress" {
        # Keys in slot 1 should stay on the source and not count toward snapshot progress.
        populate_slot 4 -idx 0 -slot 1

        # Use enough keys for multiple child-info reports, with at least one second per 1024 keys.
        # With a total of 4096, key-count percentages are exactly representable in binary floating point.
        set total_keys 4096
        R 0 debug asm-failpoint migrate-main-channel handoff-prep
        set task_id [setup_slot_migration_with_delay 0 1 0 0 $total_keys 1000]

        # Wait until the source reports processed keys and the destination starts importing them.
        wait_for_condition 1000 10 {
            [S 0 current_save_keys_processed] > 0 &&
            [migration_status 0 $task_id snapshot_progress_perc] > 0 &&
            [migration_status 1 $task_id snapshot_progress_perc] > 0 &&
            [migration_status 0 $task_id incremental_progress_perc] == 0 &&
            [migration_status 1 $task_id incremental_progress_perc] == 0
        } else {
            fail "ASM did not report partial snapshot progress"
        }
        assert_equal $total_keys [S 0 current_save_keys_total]

        # Source side:
        # Bound source progress by the processed key counts read before and after STATUS.
        # This allows a child-info update between commands without requiring identical samples.
        set processed_before [S 0 current_save_keys_processed]
        set task [lindex [R 0 cluster migration status id $task_id] 0]
        set progress [dict get $task snapshot_progress_perc]
        set processed_after [S 0 current_save_keys_processed]
        set expected_min [expr {100.0 * $processed_before / $total_keys}]
        set expected_max [expr {100.0 * $processed_after / $total_keys}]
        assert {$progress >= $expected_min && $progress <= $expected_max}
        assert_equal $total_keys [dict get $task snapshot_total_keys]
        assert {[dict get $task snapshot_processed_keys] >= $processed_before &&
                [dict get $task snapshot_processed_keys] <= $processed_after}

        # Destination side:
        # INFO includes importing keys, sample the destination key count and progress atomically.
        R 1 multi
        R 1 cluster migration status id $task_id
        R 1 info keyspace
        lassign [R 1 exec] tasks info
        scan [getInfoProperty $info db0] "keys=%d" keys
        assert {[dict get [lindex $tasks 0] snapshot_progress_perc] == 100.0 * $keys / $total_keys}
        assert_equal $total_keys [dict get [lindex $tasks 0] snapshot_total_keys]
        assert_equal $keys [dict get [lindex $tasks 0] snapshot_processed_keys]

        # Snapshot progress should stay at 100% after entering the incremental phase.
        wait_for_condition 1000 10 {
            [migration_status 0 $task_id phase] eq "incremental" &&
            [migration_status 1 $task_id phase] eq "incremental"
        } else {
            fail "ASM did not finish the snapshot phase"
        }
        foreach node {0 1} {
            assert_equal 100 [migration_status $node $task_id snapshot_progress_perc]
            assert_equal $total_keys [migration_status $node $task_id snapshot_processed_keys]
        }

        # Finish the migration and verify that all progresses are 100%.
        R 0 config set rdb-key-save-delay 0
        R 0 debug asm-failpoint "" ""
        wait_for_asm_done
        foreach node {0 1} {
            assert_equal completed [migration_status $node $task_id state]
            assert_equal 100 [migration_status $node $task_id snapshot_progress_perc]
            assert_equal 100 [migration_status $node $task_id incremental_progress_perc]
        }

        # Clearup
        R 0 flushall
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }

    test "ASM canceled import retains snapshot progress after trimming" {
        # Cancel while only part of the snapshot has reached the destination.
        set task_id [setup_slot_migration_with_delay 0 1 0 0 8 500000]
        wait_for_condition 1000 10 {
            [migration_status 1 $task_id snapshot_progress_perc] > 0 &&
            [migration_status 1 $task_id snapshot_progress_perc] < 100
        } else {
            fail "ASM did not report partial snapshot progress"
        }
        R 1 cluster migration cancel id $task_id
        R 0 cluster migration cancel id $task_id

        # The archived task must retain its progress after imported keys are removed.
        set progress [migration_status 1 $task_id snapshot_progress_perc]
        set processed [migration_status 1 $task_id snapshot_processed_keys]
        assert {$progress > 0 && $progress < 100}
        assert {$processed > 0 && $processed < 8}
        wait_for_asm_done
        assert_equal 0 [R 1 dbsize]
        assert_equal canceled [migration_status 1 $task_id state]
        assert_equal snapshot [migration_status 1 $task_id phase]
        assert_equal $progress [migration_status 1 $task_id snapshot_progress_perc]
        assert_equal 0 [migration_status 1 $task_id incremental_progress_perc]
        assert_equal $processed [migration_status 1 $task_id snapshot_processed_keys]

        # cleanup.
        R 0 config set rdb-key-save-delay 0
        R 0 flushall
    }

    test "ASM reports incremental progress while streaming buffer" {
        # Slow buffer replay and yield frequently so STATUS can observe intermediate progress.
        set event_interval [lindex [R 1 config get loading-process-events-interval-bytes] 1]
        R 1 config set loading-process-events-interval-bytes 16384
        R 1 config set key-load-delay 20000
        R 0 debug asm-failpoint migrate-main-channel handoff-prep

        # Accumulate about 2 MB of incremental writes while the snapshot is being sent.
        set task_id [setup_slot_migration_with_delay 0 1 0 0]
        populate_slot 128 -idx 0 -slot 0 -size 16384

        # Both sides should report partial progress during buffer replay.
        # Stay below 50% here to leave time for another progress sample.
        wait_for_condition 1000 10 {
            [migration_status 1 $task_id state] eq "streaming-buffer" &&
            [migration_status 1 $task_id incremental_progress_perc] > 0 &&
            [migration_status 1 $task_id incremental_progress_perc] < 50 &&
            [migration_status 0 $task_id incremental_progress_perc] > 0 &&
            [migration_status 0 $task_id incremental_progress_perc] < 50
        } else {
            fail "ASM did not report intermediate progress while streaming buffer"
        }
        foreach node {0 1} {
            assert_equal incremental [migration_status $node $task_id phase]
            assert_equal 100 [migration_status $node $task_id snapshot_progress_perc]
            # Incremental writes must not inflate the completed snapshot counters.
            assert_equal 2 [migration_status $node $task_id snapshot_total_keys]
            assert_equal 2 [migration_status $node $task_id snapshot_processed_keys]
            assert {[migration_status $node $task_id incremental_lag_bytes] > 0}
        }

        # With no more writes, replay should advance before reaching the live stream.
        set progress [migration_status 1 $task_id incremental_progress_perc]
        wait_for_condition 1000 10 {
            [migration_status 1 $task_id state] eq "streaming-buffer" &&
            [migration_status 1 $task_id incremental_progress_perc] > $progress &&
            [migration_status 1 $task_id incremental_progress_perc] < 99.99 &&
            [migration_status 0 $task_id incremental_progress_perc] > $progress &&
            [migration_status 0 $task_id incremental_progress_perc] < 99.99
        } else {
            fail "ASM incremental progress did not advance during buffer replay"
        }

        # Draining the buffer reports 99.99%; only a completed migration reports 100%.
        wait_for_condition 2000 10 {
            [migration_status 1 $task_id state] eq "wait-stream-eof" &&
            [migration_status 0 $task_id incremental_progress_perc] == 99.99 &&
            [migration_status 1 $task_id incremental_progress_perc] == 99.99 &&
            [migration_status 0 $task_id incremental_lag_bytes] == 0 &&
            [migration_status 1 $task_id incremental_lag_bytes] == 0
        } else {
            fail "ASM did not catch up after streaming buffer"
        }
        # Let ASM task complete
        R 0 config set rdb-key-save-delay 0
        R 1 config set key-load-delay 0
        R 1 config set loading-process-events-interval-bytes $event_interval
        R 0 debug asm-failpoint "" ""
        wait_for_asm_done
        foreach node {0 1} {
            assert_equal 100 [migration_status $node $task_id incremental_progress_perc]
        }

        # cleanup
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }

    test "Import fails when the destination rejects a command while applying the snapshot" {
        ensure_node_owns_slots 0 0 0
        populate_slot 100 -idx 0 -slot 0
        set keys [R 0 cluster countkeysinslot 0]
        assert {$keys >= 100}

        # Node 1 has a single replica, so every write gets -NOREPLICAS.
        R 1 config set min-replicas-to-write 2

        set loglines [count_log_lines -1]
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 0]
        wait_for_condition 2000 10 {
            [migration_status 1 $task_id state] eq "failed" &&
            [string match {*NOREPLICAS*} [migration_status 1 $task_id last_error]]
        } else {
            fail "import did not fail: [migration_status 1 $task_id state] [migration_status 1 $task_id last_error]"
        }

        # Source keeps the slot and the keys, destination has nothing.
        assert_equal 1 [node_owns_slots 0 0 0]
        assert_equal $keys [R 0 cluster countkeysinslot 0]
        assert_equal 0 [R 1 cluster countkeysinslot 0]

        # The task is not retried while the writes would be rejected again.
        wait_for_log_messages -1 {"*Import task * is not retried, not enough good replicas*"} $loglines 2000 10
        assert_equal 0 [migration_status 1 $task_id retries]

        # The retry succeeds once the destination accepts writes again.
        R 1 config set min-replicas-to-write 0
        wait_for_condition 2000 10 {
            [migration_status 1 $task_id state] eq "completed"
        } else {
            fail "import did not complete: [migration_status 1 $task_id state] [migration_status 1 $task_id last_error]"
        }
        assert {[migration_status 1 $task_id retries] >= 1}
        wait_for_asm_done
        assert_equal 1 [node_owns_slots 1 0 0]
        assert_equal $keys [R 1 cluster countkeysinslot 0]
        assert_equal 0 [R 0 cluster countkeysinslot 0]

        # cleanup
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }

    test "Import fails when the destination rejects a command while streaming the buffer" {
        # This test will set min-replicas-to-write while the destination is streaming the
        # accumulated buffer, so that the streaming fails.
        set event_interval [lindex [R 1 config get loading-process-events-interval-bytes] 1]
        R 1 config set loading-process-events-interval-bytes 16384
        R 1 config set key-load-delay 20000

        # The snapshot is slow, so the writes below are accumulated on the
        # destination and streamed to the db after the snapshot.
        set task_id [setup_slot_migration_with_delay 0 1 0 0]
        populate_slot 128 -idx 0 -slot 0 -size 16384
        set keys [R 0 cluster countkeysinslot 0]

        wait_for_condition 1000 10 {
            [migration_status 1 $task_id state] eq "streaming-buffer"
        } else {
            fail "import did not reach streaming-buffer: [migration_status 1 $task_id state]"
        }
        # Clear delay not to slow down the next retry
        R 0 config set rdb-key-save-delay 0

        # Node 1 has a single replica, so the next write replayed from the
        # buffer gets -NOREPLICAS and the task fails in the streaming state.
        R 1 config set min-replicas-to-write 2
        wait_for_condition 1000 10 {
            [string match {*NOREPLICAS*state: streaming-buffer*} [migration_status 1 $task_id last_error]]
        } else {
            fail "import did not fail while streaming: [migration_status 1 $task_id state] [migration_status 1 $task_id last_error]"
        }
        assert_equal 1 [node_owns_slots 0 0 0]
        assert_equal $keys [R 0 cluster countkeysinslot 0]

        # The retry succeeds once the destination accepts writes again.
        R 1 config set min-replicas-to-write 0
        R 1 config set key-load-delay 0
        R 1 config set loading-process-events-interval-bytes $event_interval
        wait_for_condition 2000 10 {
            [migration_status 1 $task_id state] eq "completed"
        } else {
            fail "import did not complete: [migration_status 1 $task_id state] [migration_status 1 $task_id last_error]"
        }
        wait_for_asm_done
        assert_equal $keys [R 1 cluster countkeysinslot 0]
        assert_equal 0 [R 0 cluster countkeysinslot 0]

        # cleanup
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }

    test "Import fails when the destination denies writes after a failed BGSAVE" {
        ensure_node_owns_slots 0 0 0
        populate_slot 10 -idx 0 -slot 0
        set keys [R 0 cluster countkeysinslot 0]

        # Kill a slow BGSAVE child on node 1, so that it denies writes with -MISCONF.
        ensure_node_owns_slots 1 6000 6000
        populate_slot 1 -idx 1 -slot 6000
        waitForBgsave [Rn 1]
        set save [lindex [R 1 config get save] 1]
        R 1 config set save "100000 1"
        R 1 config set rdb-key-save-delay 10000000
        R 1 bgsave
        catch {exec kill -9 [get_child_pid -1]}
        waitForBgsave [Rn 1]
        assert_equal err [s -1 rdb_last_bgsave_status]

        # The import fails with -MISCONF, the source keeps the keys and no retry runs.
        set loglines [count_log_lines -1]
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 0]
        wait_for_condition 2000 10 {
            [string match {*MISCONF*} [migration_status 1 $task_id last_error]]
        } else {
            fail "import did not fail: [migration_status 1 $task_id state]"
        }
        assert_equal $keys [R 0 cluster countkeysinslot 0]
        wait_for_log_messages -1 {"*is not retried, writes are denied by a disk error*"} $loglines 2000 10

        # A successful BGSAVE lets the retry complete.
        R 1 config set rdb-key-save-delay 0
        R 1 bgsave
        wait_for_condition 2000 10 {
            [migration_status 1 $task_id state] eq "completed"
        } else {
            fail "import did not complete: [migration_status 1 $task_id last_error]"
        }
        wait_for_asm_done
        assert_equal $keys [R 1 cluster countkeysinslot 0]

        # cleanup
        R 1 config set save $save
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }
}

# Index of the replica of the given master.
proc asm_replica_of {master_id} {
    set port [get_port $master_id]
    set nodes [expr {$::cluster_master_nodes + $::cluster_replica_nodes}]
    for {set i $::cluster_master_nodes} {$i < $nodes} {incr i} {
        if {[lindex [R $i role] 2] == $port} {return $i}
    }
    fail "node $master_id has no replica"
}

# Import slot 0 from node 0 to node 1 and stop right after STREAM-EOF: the
# replica of node 1 is paused, so node 1 has to wait for it before the takeover.
proc asm_import_until_takeover_wait {replica_pid} {
    # The replica keeps up for now. Node 0 is held before the handoff.
    R 0 debug asm-failpoint migrate-main-channel handoff-prep
    set task_id [R 1 CLUSTER MIGRATION IMPORT 0 0]
    wait_for_condition 1000 10 {
        [migration_status 1 $task_id state] eq "wait-stream-eof" &&
        [migration_status 0 $task_id state] eq "send-stream"
    } else {
        fail "import did not reach wait-stream-eof: [migration_status 1 $task_id state]"
    }

    # Block node 0 and let the ACKs of node 1 queue up. Node 0 leaves the
    # failpoint when it wakes up, then starts the handoff on a queued ACK.
    set rd [redis_deferring_client 0]
    $rd multi
    $rd debug sleep 2
    $rd debug asm-failpoint "" ""
    $rd exec
    after 500

    # From now on, the replica does not answer.
    set loglines [count_log_lines -1]
    pause_process $replica_pid

    assert_equal OK [$rd read]
    assert_equal QUEUED [$rd read]
    assert_equal QUEUED [$rd read]
    assert_equal {OK OK} [$rd read]
    $rd close

    wait_for_log_messages -1 {"*waits for a replica to acknowledge*"} $loglines 1000 10
    return $task_id
}

start_cluster 2 2 {tags {external:skip cluster} overrides {cluster-node-timeout 60000 cluster-allow-replica-migration no}} {
    test "Handoff does not start while the replica of the destination lags behind" {
        populate_slot 100 -idx 0 -slot 0
        set replica [asm_replica_of 1]
        set replica_pid [srv -$replica pid]
        set drain_timeout [lindex [R 1 config get cluster-slot-migration-sync-buffer-drain-timeout] 1]
        # Node 1 holds the handoff for half of this timeout.
        R 1 config set cluster-slot-migration-sync-buffer-drain-timeout 6000

        set loglines [count_log_lines -1]
        pause_process $replica_pid
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 0]
        wait_for_condition 1000 10 {
            [migration_status 1 $task_id state] eq "wait-stream-eof"
        } else {
            fail "import did not reach wait-stream-eof: [migration_status 1 $task_id state]"
        }

        # Node 0 does not pause writes, it keeps streaming them.
        after 1000
        assert_equal "send-stream" [migration_status 0 $task_id state]
        assert_equal OK [R 0 set [slot_key 0 extra] v]
        assert_equal 0 [count_log_message 0 "pausing writes for slot handoff"]
        wait_for_log_messages -1 {"*delays the handoff*"} $loglines 1000 10

        # Node 1 stops holding the handoff after the timeout. It still waits
        # shortly for the replica while writes are paused, then the migration
        # completes without the replica.
        wait_for_log_messages -1 {"*stops delaying the handoff*"} $loglines 1000 10
        wait_for_log_messages -1 {"*waits for a replica to acknowledge*"} $loglines 1000 10
        wait_for_log_messages -1 {"*no replica acknowledged the imported data*"} $loglines 1000 10
        wait_for_condition 1000 10 {
            [migration_status 1 $task_id state] eq "completed"
        } else {
            fail "import did not complete: [migration_status 1 $task_id state] [migration_status 1 $task_id last_error]"
        }
        assert_equal 1 [node_owns_slots 1 0 0]
        assert_equal 101 [R 1 cluster countkeysinslot 0]

        resume_process $replica_pid
        wait_for_asm_done
        wait_for_ofs_sync [Rn 1] [Rn $replica]
        assert_equal 101 [R $replica cluster countkeysinslot 0]

        # cleanup
        R 1 config set cluster-slot-migration-sync-buffer-drain-timeout $drain_timeout
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }

    test "Destination takes over the slots once its replica acknowledges the imported data" {
        populate_slot 100 -idx 0 -slot 0
        set replica [asm_replica_of 1]
        set replica_pid [srv -$replica pid]
        # Node 1 waits for its replica for a tenth of this timeout.
        R 0 config set cluster-slot-migration-write-pause-timeout 60000
        R 1 config set cluster-slot-migration-write-pause-timeout 60000

        set task_id [asm_import_until_takeover_wait $replica_pid]

        # Node 0 paused writes and sent STREAM-EOF, node 1 did not take over.
        assert_equal "stream-eof" [migration_status 0 $task_id state]
        assert_equal "wait-stream-eof" [migration_status 1 $task_id state]
        assert_equal 1 [node_owns_slots 0 0 0]
        assert_equal 0 [node_owns_slots 1 0 0]

        resume_process $replica_pid
        wait_for_condition 2000 10 {
            [migration_status 1 $task_id state] eq "completed" &&
            [migration_status 0 $task_id state] eq "completed"
        } else {
            fail "migration did not complete: [migration_status 1 $task_id state] [migration_status 1 $task_id last_error]"
        }
        wait_for_asm_done
        assert_equal 1 [node_owns_slots 1 0 0]
        wait_for_ofs_sync [Rn 1] [Rn $replica]
        assert_equal 100 [R $replica cluster countkeysinslot 0]

        # cleanup
        R 0 config set cluster-slot-migration-write-pause-timeout 10000
        R 1 config set cluster-slot-migration-write-pause-timeout 10000
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }

    test "Destination takes over the slots if its replica does not acknowledge the imported data in time" {
        populate_slot 100 -idx 0 -slot 0
        set replica [asm_replica_of 1]
        set replica_pid [srv -$replica pid]
        # Node 1 waits for its replica for a tenth of this timeout.
        R 0 config set cluster-slot-migration-write-pause-timeout 20000
        R 1 config set cluster-slot-migration-write-pause-timeout 20000

        set loglines [count_log_lines -1]
        set task_id [asm_import_until_takeover_wait $replica_pid]
        assert_equal 0 [node_owns_slots 1 0 0]

        # Node 1 takes over without the replica, well before node 0 gives up.
        wait_for_log_messages -1 {"*no replica acknowledged the imported data*"} $loglines 1000 10
        wait_for_condition 1000 10 {
            [migration_status 1 $task_id state] eq "completed" &&
            [migration_status 0 $task_id state] eq "completed"
        } else {
            fail "migration did not complete: [migration_status 1 $task_id state] [migration_status 0 $task_id state]"
        }
        assert_equal 1 [node_owns_slots 1 0 0]
        assert_equal 100 [R 1 cluster countkeysinslot 0]

        resume_process $replica_pid
        wait_for_asm_done
        wait_for_ofs_sync [Rn 1] [Rn $replica]
        assert_equal 100 [R $replica cluster countkeysinslot 0]

        # cleanup
        R 0 config set cluster-slot-migration-write-pause-timeout 10000
        R 1 config set cluster-slot-migration-write-pause-timeout 10000
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }

    test "Handoff does not start while the replica of the destination acknowledges too late" {
        populate_slot 100 -idx 0 -slot 0
        set replica [asm_replica_of 1]
        set replica_pid [srv -$replica pid]
        set rd1 [redis_deferring_client -$replica]
        set rd2 [redis_deferring_client -$replica]
        # The replica has to acknowledge within a twentieth of this timeout.
        R 1 config set cluster-slot-migration-write-pause-timeout 2000

        pause_process $replica_pid
        set task_id [R 1 CLUSTER MIGRATION IMPORT 0 0]
        wait_for_condition 1000 10 {
            [migration_status 1 $task_id state] eq "wait-stream-eof"
        } else {
            fail "import did not reach wait-stream-eof: [migration_status 1 $task_id state]"
        }
        after 500
        set pauses [count_log_message 0 "pausing writes for slot handoff"]
        regexp {offset=(\d+)} [status [Rn 1] slave0] -> acked_before

        # The replica is alive but slow: it is always busy with a command of
        # one of the two clients, so it acknowledges only once per second.
        $rd1 debug sleep 1
        resume_process $replica_pid
        for {set i 0} {$i < 2} {incr i} {
            $rd2 debug sleep 1
            assert_equal OK [$rd1 read]
            assert_equal "send-stream" [migration_status 0 $task_id state]
            assert_equal OK [R 0 set [slot_key 0 extra$i] v]
            $rd1 debug sleep 1
            assert_equal OK [$rd2 read]
        }

        # The replica kept acknowledging, but node 0 did not pause writes.
        regexp {offset=(\d+)} [status [Rn 1] slave0] -> acked_after
        assert {$acked_after > $acked_before}
        assert_equal "wait-stream-eof" [migration_status 1 $task_id state]
        assert_equal $pauses [count_log_message 0 "pausing writes for slot handoff"]

        # The migration completes once the replica answers quickly.
        assert_equal OK [$rd1 read]
        $rd1 close
        $rd2 close
        wait_for_condition 2000 10 {
            [migration_status 1 $task_id state] eq "completed"
        } else {
            fail "import did not complete: [migration_status 1 $task_id state] [migration_status 1 $task_id last_error]"
        }
        wait_for_asm_done
        assert_equal 102 [R 1 cluster countkeysinslot 0]

        # cleanup
        R 1 config set cluster-slot-migration-write-pause-timeout 10000
        R 1 flushall
        R 0 cluster migration import 0 0
        wait_for_asm_done
    }

    test "Replica of the destination has the imported data if the destination fails after the takeover" {
        populate_slot 100 -idx 0 -slot 0
        set replica [asm_replica_of 1]
        set replica_pid [srv -$replica pid]
        set dest_pid [srv -1 pid]
        R 0 config set cluster-slot-migration-write-pause-timeout 60000
        R 1 config set cluster-slot-migration-write-pause-timeout 60000

        set task_id [asm_import_until_takeover_wait $replica_pid]

        # Node 1 stops answering as soon as it takes over the slot.
        resume_process $replica_pid
        wait_for_condition 2000 10 {
            [migration_status 1 $task_id state] eq "completed"
        } else {
            fail "import did not complete: [migration_status 1 $task_id state] [migration_status 1 $task_id last_error]"
        }
        pause_process $dest_pid

        # The promoted replica owns the slot and has all the keys.
        R $replica cluster failover takeover
        wait_for_condition 1000 10 {
            [lindex [R $replica role] 0] eq "master" &&
            [node_owns_slots $replica 0 0]
        } else {
            fail "replica did not take over slot 0"
        }
        assert_equal 100 [R $replica cluster countkeysinslot 0]

        resume_process $dest_pid
    }
}
