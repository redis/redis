set testmodule [file normalize tests/modules/rdbloadsave.so]

start_server {tags {"modules external:skip debug_defrag:skip"}} {
    r module load $testmodule

    test "Module rdbloadsave sanity" {
        r test.sanity

        # Try to load non-existing file
        assert_error {*No such file or directory*} {r test.rdbload sanity.rdb}

        r set x 1
        assert_equal OK [r test.rdbsave sanity.rdb]

        r flushdb
        assert_equal OK [r test.rdbload sanity.rdb]
        assert_equal 1 [r get x]
    }

    test "Module rdbloadsave test with pipelining" {
        r config set save ""
        r config set loading-process-events-interval-bytes 1024
        r config set key-load-delay 50
        r flushdb

        populate 3000 a 1024
        r set x 111
        assert_equal [r dbsize] 3001

        assert_equal OK [r test.rdbsave blabla.rdb]
        r flushdb
        assert_equal [r dbsize] 0

        # Send commands with pipeline. First command will call RM_RdbLoad() in
        # the command callback. While loading RDB, Redis can go to networking to
        # reply -LOADING. By sending commands in pipeline, we verify it doesn't
        # cause a problem.
        # e.g. Redis won't try to process next message of the current client
        # while it is in the command callback for that client   .
        set rd1 [redis_deferring_client]
        $rd1 test.rdbload blabla.rdb

        wait_for_condition 50 100 {
            [s loading] eq 1
        } else {
            fail "Redis did not start loading or loaded RDB too fast"
        }

        $rd1 get x
        $rd1 dbsize

        assert_equal OK [$rd1 read]
        assert_equal 111 [$rd1 read]
        assert_equal 3001 [$rd1 read]
        r flushdb
        r config set key-load-delay 0
    }

    test "Module rdbloadsave with aof" {
        r config set save ""

        # Enable the AOF
        r config set appendonly yes
        r config set auto-aof-rewrite-percentage 0 ; # Disable auto-rewrite.
        waitForBgrewriteaof r

        r set k v1
        assert_equal OK [r test.rdbsave aoftest.rdb]

        r set k v2
        r config set rdb-key-save-delay 10000000
        set loglines [count_log_lines 0]
        r bgrewriteaof
        wait_for_condition 50 100 {
            [s aof_rewrite_in_progress] == 1
        } else {
            fail "AOF rewrite didn't start"
        }
        set child_pid [get_child_pid 0]

        # RM_RdbLoad() should kill aof fork, and wait for it before returning
        assert_equal OK [r test.rdbload aoftest.rdb]
        assert_equal 0 [process_is_alive $child_pid]
        wait_for_log_messages 0 [list "*Killing running AOF rewrite child: $child_pid*"] $loglines 1 0

        # Verify the value in the loaded rdb
        assert_equal v1 [r get k]

        # Verify aof is still enabled after RM_RdbLoad() call
        assert_equal 1 [s aof_enabled]

        r flushdb
        r config set rdb-key-save-delay 0
        r config set appendonly no
    }

    test "Module rdbloadsave with bgsave" {
        r flushdb
        r config set save ""

        r set k v1
        assert_equal OK [r test.rdbsave bgsave.rdb]

        r set k v2
        r config set rdb-key-save-delay 10000000
        set dir [lindex [r config get dir] 1]
        r bgsave

        # If SIGUSR1 kills the BGSAVE child too early, Redis treats it as a normal cancel,
        # which makes Valgrind and the test suite complain.
        # Wait for the temp RDB file to show up first—that means the child has set up its SIGUSR1 handler.
        set child_pid [get_child_pid 0]
        set temp_rdb [file join $dir temp-${child_pid}.rdb]
        wait_for_condition 500 10 {
            [file exists $temp_rdb]
        } else {
            fail "BGSAVE child $child_pid did not create its temporary RDB"
        }

        # RM_RdbLoad() should kill RDB fork
        assert_equal OK [r test.rdbload bgsave.rdb]

        wait_for_condition 10 1000 {
            [string match {*Background*saving*terminated*} [exec tail -20 < [srv 0 stdout]]]
        } else {
            fail "Can't find 'Background saving terminated' in recent log lines"
        }

        assert_equal v1 [r get k]
        r flushall
        waitForBgsave r
        r config set rdb-key-save-delay 0
    }

    test "Module rdbloadsave calls rdbsave in a module fork" {
        r flushdb
        r config set save ""
        r config set rdb-key-save-delay 500000

        r set k v1

        # Module will call RM_Fork() before calling RM_RdbSave()
        assert_equal OK [r test.rdbsave_fork rdbfork.rdb]
        assert_equal [s module_fork_in_progress] 1

        wait_for_condition 10 1000 {
            [status r module_fork_in_progress] == "0"
        } else {
            fail "Module fork didn't finish"
        }

        r set k v2
        assert_equal OK [r test.rdbload rdbfork.rdb]
        assert_equal v1 [r get k]

        r config set rdb-key-save-delay 0
    }

    test "Unload the module - rdbloadsave" {
        assert_equal {OK} [r module unload rdbloadsave]
    }

    tags {repl} {
        test {Module rdbloadsave on master and replica} {
            start_server [list overrides [list loadmodule "$testmodule"] tags {"external:skip"}] {
                set replica [srv 0 client]
                set replica_host [srv 0 host]
                set replica_port [srv 0 port]
                start_server [list overrides [list loadmodule "$testmodule"] tags {"external:skip"}] {
                    set master [srv 0 client]
                    set master_host [srv 0 host]
                    set master_port [srv 0 port]

                    $master set x 10000

                    # Start the replication process...
                    $replica replicaof $master_host $master_port

                    wait_for_condition 100 100 {
                        [status $master sync_full] == 1
                    } else {
                        fail "Master <-> Replica didn't start the full sync"
                    }

                    # RM_RdbSave() is allowed on replicas
                    assert_equal OK [$replica test.rdbsave rep.rdb]

                    # RM_RdbLoad() is not allowed on replicas
                    assert_error {*supported*} {$replica test.rdbload rep.rdb}

                    assert_equal OK [$master test.rdbsave master.rdb]
                    $master set x 20000

                    wait_for_condition 100 100 {
                        [$replica get x] == 20000
                    } else {
                        fail "Replica didn't get the update"
                    }

                    # Loading RDB on master will drop replicas
                    assert_equal OK [$master test.rdbload master.rdb]

                    wait_for_condition 100 100 {
                        [status $master sync_full] == 2
                    } else {
                        fail "Master <-> Replica didn't start the full sync"
                    }

                    wait_for_condition 100 100 {
                        [$replica get x] == 10000
                    } else {
                        fail "Replica didn't get the update"
                    }
                }
            }
        }

        # RM_RdbLoad() replaces the dataset and frees the backlog, but keeps the replid
        # and offset. If the master is then demoted (caching itself as its master) and
        # promoted again before it reaches a master, that cached master must not make it
        # vouch for the old history: a former replica at that offset must full sync,
        # not get a partial resync onto the loaded dataset.
        test {Module rdbload, then demote and promote: a former replica full syncs} {
            start_server [list overrides [list loadmodule "$testmodule"] tags {"external:skip"}] {
                set replica [srv 0 client]
                set replica_pid [srv 0 pid]
                start_server [list overrides [list loadmodule "$testmodule" repl-ping-replica-period 3600] tags {"external:skip"}] {
                    set master [srv 0 client]
                    set master_host [srv 0 host]
                    set master_port [srv 0 port]

                    $master set x 10000
                    assert_equal OK [$master test.rdbsave demote.rdb]
                    $replica replicaof $master_host $master_port
                    wait_for_sync $replica
                    $master set x 20000
                    wait_for_ofs_sync $master $replica

                    # Keep the replica away while the master loads, demotes and promotes.
                    pause_process $replica_pid
                    assert_equal OK [$master test.rdbload demote.rdb]
                    $master replicaof 127.0.0.1 [find_available_port $::baseport $::portcount]
                    $master replicaof no one
                    $master config resetstat
                    resume_process $replica_pid

                    wait_for_condition 100 100 {
                        [status $master sync_full] == 1
                    } else {
                        fail "Former replica didn't full sync: spok=[status $master sync_partial_ok] sfull=[status $master sync_full]"
                    }
                    assert_equal 0 [status $master sync_partial_ok]
                    wait_for_sync $replica
                    wait_for_condition 100 100 {
                        [$replica get x] == 10000
                    } else {
                        fail "Replica didn't get the loaded dataset"
                    }
                }
            }
        }
    }
}
