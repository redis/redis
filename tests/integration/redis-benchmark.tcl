source tests/support/benchmark.tcl
source tests/support/cli.tcl
source tests/support/cluster_util.tcl

proc cmdstat {cmd} {
    return [cmdrstat $cmd r]
}

# common code to reset stats, flush the db and run redis-benchmark
proc common_bench_setup {cmd} {
    r config resetstat
    r flushall
    if {[catch { exec {*}$cmd } error]} {
        set first_line [lindex [split $error "\n"] 0]
        puts [colorstr red "redis-benchmark non zero code. first line: $first_line"]
        fail "redis-benchmark non zero code. first line: $first_line"
    }
}

# we use this extra asserts on a simple set,get test for features like uri parsing
# and other simple flag related tests
proc default_set_get_checks {} {
    assert_match  {*calls=10,*} [cmdstat set]
    assert_match  {*calls=10,*} [cmdstat get]
    # assert one of the non benchmarked commands is not present
    assert_match  {} [cmdstat lrange]
}

tags {"benchmark network external:skip logreqres:skip"} {
    start_server {} {
        set master_host [srv 0 host]
        set master_port [srv 0 port]
        r select 0

        test {benchmark: set,get} {
            set cmd [redisbenchmark $master_host $master_port "-c 5 -n 10 -t set,get"]
            common_bench_setup $cmd
            default_set_get_checks
        }

        test {benchmark: connecting using URI set,get} {
            set cmd [redisbenchmarkuri $master_host $master_port "-c 5 -n 10 -t set,get"]
            common_bench_setup $cmd
            default_set_get_checks
        }

        test {benchmark: connecting using URI with authentication set,get} {
            r config set masterauth pass
            set cmd [redisbenchmarkuriuserpass $master_host $master_port "default" pass "-c 5 -n 10 -t set,get"]
            common_bench_setup $cmd
            default_set_get_checks
        }

        test {benchmark: full test suite} {
            set cmd [redisbenchmark $master_host $master_port "-c 10 -n 100"]
            common_bench_setup $cmd

            # ping total calls are 2*issued commands per test due to PING_INLINE and PING_MBULK
            assert_match  {*calls=200,*} [cmdstat ping]
            assert_match  {*calls=100,*} [cmdstat set]
            assert_match  {*calls=100,*} [cmdstat get]
            assert_match  {*calls=100,*} [cmdstat incr]
            # lpush total calls are 2*issued commands per test due to the lrange tests
            assert_match  {*calls=200,*} [cmdstat lpush]
            assert_match  {*calls=100,*} [cmdstat rpush]
            assert_match  {*calls=100,*} [cmdstat lpop]
            assert_match  {*calls=100,*} [cmdstat rpop]
            assert_match  {*calls=100,*} [cmdstat sadd]
            assert_match  {*calls=100,*} [cmdstat hset]
            assert_match  {*calls=100,*} [cmdstat spop]
            assert_match  {*calls=100,*} [cmdstat zadd]
            assert_match  {*calls=100,*} [cmdstat zpopmin]
            assert_match  {*calls=400,*} [cmdstat lrange]
            assert_match  {*calls=100,*} [cmdstat mset]
            # assert one of the non benchmarked commands is not present
            assert_match {} [cmdstat rpoplpush]
        }

        test {benchmark: multi-thread set,get} {
            set cmd [redisbenchmark $master_host $master_port "--threads 10 -c 5 -n 10 -t set,get"]
            common_bench_setup $cmd
            default_set_get_checks

            # ensure only one key was populated
            assert_match  {1} [scan [regexp -inline {keys\=([\d]*)} [r info keyspace]] keys=%d]
        }

        test {benchmark: pipelined full set,get} {
            set cmd [redisbenchmark $master_host $master_port "-P 5 -c 10 -n 10010 -t set,get"]
            common_bench_setup $cmd
            assert_match  {*calls=10010,*} [cmdstat set]
            assert_match  {*calls=10010,*} [cmdstat get]
            # assert one of the non benchmarked commands is not present
            assert_match  {} [cmdstat lrange]

            # ensure only one key was populated
            assert_match  {1} [scan [regexp -inline {keys\=([\d]*)} [r info keyspace]] keys=%d]
        }

        test {benchmark: arbitrary command} {
            set cmd [redisbenchmark $master_host $master_port "-c 5 -n 150 INCRBYFLOAT mykey 10.0"]
            common_bench_setup $cmd
            assert_match  {*calls=150,*} [cmdstat incrbyfloat]
            # assert one of the non benchmarked commands is not present
            assert_match  {} [cmdstat get]

            # ensure only one key was populated
            assert_match  {1} [scan [regexp -inline {keys\=([\d]*)} [r info keyspace]] keys=%d]
        }

        test {benchmark: keyspace length} {
            set cmd [redisbenchmark $master_host $master_port "-r 50 -t set -n 1000"]
            common_bench_setup $cmd
            assert_match  {*calls=1000,*} [cmdstat set]
            # assert one of the non benchmarked commands is not present
            assert_match  {} [cmdstat get]

            # ensure the keyspace has the desired size
            assert_match  {50} [scan [regexp -inline {keys\=([\d]*)} [r info keyspace]] keys=%d]
        }
        
        test {benchmark: clients idle mode should return error when reached maxclients limit} {
            set cmd [redisbenchmark $master_host $master_port "-c 10 -I"]
            set original_maxclients [lindex [r config get maxclients] 1]
            r config set maxclients 5
            catch { exec {*}$cmd } error
            if {$::tls} {
                # TLS rejection may surface during the handshake or in readHandler.
                assert {[regexp {Error|Could not negotiate a TLS connection:} $error]}
            } else {
                assert_match "*Error*" $error
            }
            r config set maxclients $original_maxclients
        }

        test {benchmark: read last argument from stdin} {
            set base_cmd [redisbenchmark $master_host $master_port "-x -n 10 set key"]
            set cmd "printf arg | $base_cmd"
            common_bench_setup $cmd
            r get key
        } {arg}

        test {benchmark: precision below one uses the default} {
            foreach precision {0 -1} {
                set cmd [redisbenchmark $master_host $master_port "--precision $precision -c 5 -n 10 -t set,get"]
                common_bench_setup $cmd
                default_set_get_checks
            }
        }

        test {benchmark: no NaN or Inf in latency report with fast requests} {
            # With -n 1 on localhost, totlatency can round to 0 ms. Verify showLatencyReport() handles this gracefully.
            set cmd [redisbenchmark $master_host $master_port "-c 1 -n 1 -t set"]
            set output [exec {*}$cmd 2>@1]
            if {[regexp -nocase {nan|(?:^|[^a-z])inf(?:[^o]|$)} $output]} {
                fail "redis-benchmark output contains NaN or Inf: $output"
            }
        }

        test {benchmark: --cluster error cleanup against standalone server} {
            set cmd [redisbenchmark $master_host $master_port "--cluster -c 1 -n 1 -t set"]
            assert {[catch { exec {*}$cmd 2>@1 } output] != 0}
            assert_match "*Failed to fetch cluster configuration*" $output
            assert_no_match "*LeakSanitizer*" $output
        }

        # tls specific tests
        if {$::tls} {
            test {benchmark: specific tls-ciphers} {
                set cmd [redisbenchmark $master_host $master_port "-r 50 -t set -n 1000 --tls-ciphers \"DEFAULT:-AES128-SHA256\""]
                common_bench_setup $cmd
                assert_match  {*calls=1000,*} [cmdstat set]
                # assert one of the non benchmarked commands is not present
                assert_match  {} [cmdstat get]
            }

            test {benchmark: specific tls-groups} {
                r flushall
                r config resetstat
                set cmd [redisbenchmark $master_host $master_port "-r 50 -t set -n 1000 --tls-groups prime256v1"]
                common_bench_setup $cmd
                assert_match  {*calls=1000,*} [cmdstat set]
                # assert one of the non benchmarked commands is not present
                assert_match  {} [cmdstat get]
            }

            test {benchmark: unknown tls-groups name is refused} {
                set cmd [redisbenchmark $master_host $master_port "-n 1 -t set --tls-groups bogus-group"]
                catch {exec {*}$cmd} error
                assert_match {*Error while configuring TLS groups*} $error
            }

            # Hybrid post-quantum groups need OpenSSL 3.5+ on both ends; the
            # server and redis-benchmark share the same build here.
            if {[tls_hybrid_supported]} {
                test {benchmark: hybrid post-quantum tls-groups against a strict server} {
                    r config set tls-groups X25519MLKEM768 tls-groups-mode strict
                    # -k 0 opens a new connection per request, so every request
                    # pays for a hybrid handshake. redis-benchmark then warns on
                    # stderr about keepalive, which exec must not take as failure.
                    set cmd [redisbenchmark $master_host $master_port "-c 5 -n 100 -k 0 -t set --tls-groups X25519MLKEM768"]
                    r config resetstat
                    r flushall
                    if {[catch {exec -ignorestderr {*}$cmd} error]} {
                        fail "redis-benchmark non zero code: $error"
                    }
                    assert_match {*calls=100,*} [cmdstat set]
                    # A classical-only client is refused by the strict server.
                    set cmd [redisbenchmark $master_host $master_port "-n 10 -t set --tls-groups X25519"]
                    catch {exec {*}$cmd} error
                    assert_match {*handshake failure*} $error
                    r config set tls-groups-mode permissive tls-groups ""
                }
            }

            test {benchmark: tls connecting using URI with authentication set,get} {
                r config set masterauth pass
                set cmd [redisbenchmarkuriuserpass $master_host $master_port "default" pass "-c 5 -n 10 -t set,get"]
                common_bench_setup $cmd
                default_set_get_checks
            }

            test {benchmark: specific tls-ciphersuites} {
                r flushall
                r config resetstat
                set ciphersuites_supported 1
                set cmd [redisbenchmark $master_host $master_port "-r 50 -t set -n 1000 --tls-ciphersuites \"TLS_AES_128_GCM_SHA256\""]
                if {[catch { exec {*}$cmd } error]} {
                    set first_line [lindex [split $error "\n"] 0]
                    if {[string match "*Invalid option*" $first_line]} {
                        set ciphersuites_supported 0
                        if {$::verbose} {
                            puts "Skipping test, TLSv1.3 not supported."
                        }
                    } else {
                        puts [colorstr red "redis-benchmark non zero code. first line: $first_line"]
                        fail "redis-benchmark non zero code. first line: $first_line"
                    }
                }
                if {$ciphersuites_supported} {
                    assert_match  {*calls=1000,*} [cmdstat set]
                    # assert one of the non benchmarked commands is not present
                    assert_match  {} [cmdstat get]
                }
            }
        }
    }
}

start_cluster 1 0 {tags {benchmark network cluster external:skip logreqres:skip}} {
    test {benchmark: --cluster error cleanup on single-master cluster} {
        set cmd [redisbenchmark [srv 0 host] [srv 0 port] "--cluster -c 1 -n 1 -t set"]
        assert {[catch { exec {*}$cmd 2>@1 } output] != 0}
        assert_match "*Invalid cluster: 1 node*" $output
        assert_no_match "*LeakSanitizer*" $output
    }
}

# 3 masters with slots (0..-2), 1 replica (-3), and 1 unassigned slotless master (-4)
start_cluster 3 1 {tags {benchmark network cluster external:skip logreqres:skip}} {
    test {benchmark: --cluster discovery with same-IP masters and slotless master} {
        set cmd [redisbenchmark [srv 0 host] [srv 0 port] "--cluster -c 6 -n 30 -t set,get"]
        set output [exec {*}$cmd 2>@1]
        assert_match "*has no slots, skipping*" $output
        assert_match "*Cluster has 3 master nodes*" $output
        assert_no_match "*LeakSanitizer*" $output
    }

    test {benchmark: --cluster initial connection to replica node} {
        set cmd [redisbenchmark [srv -3 host] [srv -3 port] "--cluster -c 6 -n 30 -t set,get"]
        set output [exec {*}$cmd 2>@1]
        assert_match "*Cluster has 3 master nodes*" $output
        assert_no_match "*LeakSanitizer*" $output
    }

    test {benchmark: --cluster initial connection to slotless master and custom command} {
        set cmd [redisbenchmark [srv -4 host] [srv -4 port] "--cluster -c 6 -n 30 SET benchkey:{tag} val"]
        set output [exec {*}$cmd 2>@1]
        assert_match "*has no slots, skipping*" $output
        assert_match "*Cluster has 3 master nodes*" $output
        assert_no_match "*LeakSanitizer*" $output
    }
} continuous_slot_allocation default_replica_allocation 5
