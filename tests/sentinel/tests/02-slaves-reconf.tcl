# Check that slaves are reconfigured at a latter time if they are partitioned.
#
# Here we should test:
# 1) That slaves point to the new master after failover.
# 2) That partitioned slaves point to new master when they are partitioned
#    away during failover and return at a latter time.

source "../tests/includes/init-tests.tcl"

proc 02_test_slaves_replication {} {
    uplevel 1 {
        test "Check that slaves replicate from current master" {
            set master_port [RPort $master_id]
            foreach_redis_id id {
                if {$id == $master_id} continue
                if {[instance_is_killed redis $id]} continue
                wait_for_condition 1000 50 {
                    ([RI $id master_port] == $master_port) &&
                    ([RI $id master_link_status] eq {up})
                } else {
                    fail "Redis slave $id is replicating from wrong master"
                }
            }
        }
    }
}

proc 02_crash_and_failover {} {
    uplevel 1 {
        test "Crash the master and force a failover" {
            set old_port [RPort $master_id]
            set addr [S 0 SENTINEL GET-MASTER-ADDR-BY-NAME mymaster]
            assert {[lindex $addr 1] == $old_port}
            kill_instance redis $master_id
            foreach_sentinel_id id {
                wait_for_condition 1000 50 {
                    [lindex [S $id SENTINEL GET-MASTER-ADDR-BY-NAME mymaster] 1] != $old_port
                } else {
                    fail "At least one Sentinel did not receive failover info"
                }
            }
            restart_instance redis $master_id
            set addr [S 0 SENTINEL GET-MASTER-ADDR-BY-NAME mymaster]
            set master_id [get_instance_id_by_port redis [lindex $addr 1]]
        }
    }
}

02_test_slaves_replication
02_crash_and_failover

foreach_sentinel_id id {
    S $id sentinel debug info-period 100
    S $id sentinel debug default-down-after 1000
    S $id sentinel debug publish-period 100
}

02_test_slaves_replication

test "Kill a slave instance" {
    foreach_redis_id id {
        if {$id == $master_id} continue
        set killed_slave_id $id
        kill_instance redis $id
        break
    }
}

02_crash_and_failover
02_test_slaves_replication

test "Wait for failover to end" {
    set inprogress 1
    while {$inprogress} {
        set inprogress 0
        foreach_sentinel_id id {
            if {[dict exists [S $id SENTINEL MASTER mymaster] failover-state]} {
                incr inprogress
            }
        }
        if {$inprogress} {after 100}
    }
}

test "Restart killed slave and test replication of slaves again..." {
    restart_instance redis $killed_slave_id
}

# Now we check if the slave rejoining the partition is reconfigured even
# if the failover finished.
02_test_slaves_replication

proc 02_replica_has_priority {sentinel_id port priority} {
    foreach rep [S $sentinel_id SENTINEL REPLICAS mymaster] {
        if {[dict get $rep port] == $port && [dict get $rep slave-priority] == $priority} {
            return 1
        }
    }
    return 0
}

test "Unresponsive replica times out in SRI_RECONF_SENT and does not block failover" {
    set slaves {}
    foreach_redis_id id {
        if {$id != $master_id} { lappend slaves $id }
    }
    set promoted_id [lindex $slaves 0]
    set silent_id_1 [lindex $slaves 1]
    set silent_id_2 [lindex $slaves 2]
    set healthy_id  [lindex $slaves 3]
    set new_port [RPort $promoted_id]

    R $promoted_id CONFIG SET replica-priority 1
    R $silent_id_1 CONFIG SET replica-priority 100
    R $silent_id_2 CONFIG SET replica-priority 100
    R $healthy_id  CONFIG SET replica-priority 100

    foreach_sentinel_id id {
        S $id SENTINEL DEBUG info-period 200
        S $id SENTINEL DEBUG publish-period 200
        S $id SENTINEL DEBUG slave-reconf-timeout 1000
        S $id SENTINEL SET mymaster down-after-milliseconds 30000
        S $id SENTINEL SET mymaster failover-timeout 60000
        S $id SENTINEL SET mymaster parallel-syncs 1
    }

    wait_for_condition 100 50 {
        [02_replica_has_priority 0 $new_port 1]
    } else {
        fail "Sentinel did not observe updated replica-priority"
    }

    set pid1 [get_instance_attrib redis $silent_id_1 pid]
    set pid2 [get_instance_attrib redis $silent_id_2 pid]

    exec kill -STOP $pid1
    exec kill -STOP $pid2

    set failed 0
    set err_msg ""
    if {[catch {
        S 0 SENTINEL FAILOVER mymaster

        # Healthy replica must be reconfigured well before down-after-milliseconds (30s)
        # and failover-timeout (60s).
        wait_for_condition 200 50 {
            ([RI $healthy_id master_port] == $new_port) &&
            ([RI $healthy_id master_link_status] eq {up})
        } else {
            error "Healthy replica was not reconfigured to new master $new_port in time (master_port=[RI $healthy_id master_port])"
        }

        # Failover must complete via -slave-reconf-sent-timeout rather than stalling until failover-timeout.
        wait_for_condition 200 50 {
            ![dict exists [S 0 SENTINEL MASTER mymaster] failover-state]
        } else {
            error "Failover remained stuck in [dict get [S 0 SENTINEL MASTER mymaster] failover-state]"
        }
    } err]} {
        set failed 1
        set err_msg $err
    }

    catch {exec kill -CONT $pid1}
    catch {exec kill -CONT $pid2}

    # Restore default replica priorities and timeouts for clean post-test state.
    foreach_redis_id id {
        catch {R $id CONFIG SET replica-priority 100}
    }
    foreach_sentinel_id id {
        catch {S $id SENTINEL DEBUG slave-reconf-timeout 10000}
    }

    if {$failed} {
        fail $err_msg
    }

    set master_id $promoted_id
}

02_test_slaves_replication
