tags {scripting external:skip} {
    set script {return 42}
    set library {#!lua name=lua_config
redis.register_function('lua_config', function() return 42 end)}

    start_server {} {
        test {Lua is enabled by default} {
            assert_equal {lua-enabled yes} [r config get lua-enabled]
            assert_equal 42 [r eval $script 0]
        }

        set sha [r script load $script]
        r function load $library
        set payload [r function dump]

        start_server {overrides {lua-enabled no}} {
            test {Lua can only be disabled or enabled at startup} {
                assert_equal {lua-enabled no} [r config get lua-enabled]
                assert_error {*immutable config*} {r config set lua-enabled yes}
                assert_equal OK [r set lua-disabled-key value]
                assert_equal value [r get lua-disabled-key]
            }

            test {Disabled Lua rejects script execution, loading, and debugging} {
                foreach command {eval eval_ro} {
                    assert_error {ERR Lua scripting is disabled*} {r $command $script 0}
                }
                foreach command {evalsha evalsha_ro} {
                    assert_error {ERR Lua scripting is disabled*} {r $command $sha 0}
                }
                assert_error {ERR Lua scripting is disabled*} {r script load $script}
                assert_error {ERR Lua scripting is disabled*} {r script debug sync}
            }

            test {Disabled Lua rejects Lua function loading, restoring, and calling} {
                assert_error {ERR Lua scripting is disabled*} {r function load $library}
                assert_error {ERR Lua scripting is disabled*} {r function restore $payload}
                assert_error {ERR Lua scripting is disabled*} {r fcall lua_config 0}
                assert_error {ERR Lua scripting is disabled*} {r fcall_ro lua_config 0}
            }

            test {Disabled Lua has no script cache, function libraries, or VM memory} {
                assert_equal 0 [r script exists $sha]
                assert_equal OK [r script flush sync]
                assert_equal OK [r script flush async]
                assert_equal OK [r function flush]
                assert_equal {} [r function list]
                assert_equal {} [dict get [r function stats] engines]
                foreach field {used_memory_vm_eval used_memory_vm_functions used_memory_vm_total} {
                    assert_equal 0 [s $field]
                }
            }

            test {Disabled Lua rejects replication until the primary removes its Lua functions} {
                set primary [srv -1 client]
                set replica [srv 0 client]
                $primary function flush
                $replica replicaof [srv -1 host] [srv -1 port]
                wait_for_sync $replica

                set loglines [count_log_lines 0]
                $primary function load $library
                set result [wait_for_log_messages 0 {{*Cannot apply function|load from primary: Lua scripting is disabled*}} $loglines 50 100]
                wait_for_log_messages 0 {{*Cannot load RDB function libraries: Lua scripting is disabled*}} [lindex $result 1] 50 100

                $primary function flush
                $primary set replication-recovered yes
                wait_for_sync $replica
                wait_for_condition 50 100 {[$replica get replication-recovered] eq {yes}} else {
                    fail "Replica did not resume receiving writes after the primary removed Lua functions"
                }
                assert_equal {} [$replica function list]
            } {} {repl}
        }
    }

    set server_path [tmpdir server.lua-disabled-rdb]
    file copy tests/assets/function-case-collision.rdb $server_path
    start_server [list overrides [list dir $server_path dbfilename function-case-collision.rdb lua-enabled no] wait_ready false] {
        test {Disabled Lua refuses to start with Lua functions in an RDB} {
            wait_for_log_messages 0 {{*Cannot load RDB function libraries: Lua scripting is disabled*}} 0 50 100
            wait_for_condition 50 100 {![is_alive [srv pid]]} else {
                fail "Server started with Lua functions and Lua disabled"
            }
        }
    }

    # Command-format AOF can contain library loads and legacy verbatim scripts.
    set legacy_eval [list eval {return redis.call('set', KEYS[1], ARGV[1])} 1 aof-key value]
    foreach {description commands} [list \
        {a library load} [list [list function load $library]] \
        {an EVAL inside MULTI/EXEC} [list {multi} $legacy_eval {exec}]] {
        set server_path [tmpdir server.lua-disabled-aof]
        set aof_dir [file join $server_path appendonlydir]
        create_aof $aof_dir [file join $aof_dir appendonly.aof.1.incr.aof] {
            foreach command $commands {
                append_to_aof [formatCommand {*}$command]
            }
        }
        create_aof_manifest $aof_dir [file join $aof_dir appendonly.aof.manifest] {
            append_to_manifest "file appendonly.aof.1.incr.aof seq 1 type i\n"
        }
        start_server [list overrides [list dir $server_path appendonly yes lua-enabled no propagation-error-behavior ignore] wait_ready false] {
            test "Disabled Lua refuses to start with $description in an AOF" {
                wait_for_log_messages 0 {{*Cannot replay * in AOF file *: Lua scripting is disabled*}} 0 50 100
                wait_for_condition 50 100 {![is_alive [srv pid]]} else {
                    fail "Server started after encountering $description in an AOF with Lua disabled"
                }
            }
        }
    }
}
