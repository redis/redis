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
        set errors1 [count_log_message -1 "decompress error"]
        set errors2 [count_log_message 0 "decompress error"]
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
        assert_equal $errors1 [count_log_message -1 "decompress error"]
        assert_equal $errors2 [count_log_message 0 "decompress error"]
    }
}
}
}
}
