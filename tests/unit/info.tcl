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

proc cmdstat {cmd} {
    return [cmdrstat $cmd r]
}

proc errorstat {cmd} {
    return [errorrstat $cmd r]
}

proc latency_percentiles_usec {cmd} {
    return [latencyrstat_percentiles $cmd r]
}

start_server {tags {"info" "external:skip"}} {
    start_server {} {

        test {latencystats: disable/enable} {
            r config resetstat
            r CONFIG SET latency-tracking no
            r set a b
            assert_match {} [latency_percentiles_usec set]
            r CONFIG SET latency-tracking yes
            r set a b
            assert_match {*p50=*,p99=*,p99.9=*} [latency_percentiles_usec set]
            r config resetstat
            assert_match {} [latency_percentiles_usec set]
        }

        test {latencystats: configure percentiles} {
            r config resetstat
            assert_match {} [latency_percentiles_usec set]
            r CONFIG SET latency-tracking yes
            r SET a b
            r GET a
            assert_match {*p50=*,p99=*,p99.9=*} [latency_percentiles_usec set]
            assert_match {*p50=*,p99=*,p99.9=*} [latency_percentiles_usec get]
            r CONFIG SET latency-tracking-info-percentiles "0.0 50.0 100.0"
            assert_match [r config get latency-tracking-info-percentiles] {latency-tracking-info-percentiles {0 50 100}}
            assert_match {*p0=*,p50=*,p100=*} [latency_percentiles_usec set]
            assert_match {*p0=*,p50=*,p100=*} [latency_percentiles_usec get]
            r config resetstat
            assert_match {} [latency_percentiles_usec set]
        }

        test {latencystats: bad configure percentiles} {
            r config resetstat
            set configlatencyline [r config get latency-tracking-info-percentiles]
            catch {r CONFIG SET latency-tracking-info-percentiles "10.0 50.0 a"} e
            assert_match {ERR CONFIG SET failed*} $e
            assert_equal [s total_error_replies] 1
            assert_match [r config get latency-tracking-info-percentiles] $configlatencyline
            catch {r CONFIG SET latency-tracking-info-percentiles "10.0 50.0 101.0"} e
            assert_match {ERR CONFIG SET failed*} $e
            assert_equal [s total_error_replies] 2
            assert_match [r config get latency-tracking-info-percentiles] $configlatencyline
            r config resetstat
            assert_match {} [errorstat ERR]
        }

        test {latencystats: blocking commands} {
            r config resetstat
            r CONFIG SET latency-tracking yes
            r CONFIG SET latency-tracking-info-percentiles "50.0 99.0 99.9"
            set rd [redis_deferring_client]
            r del list1{t}

            $rd blpop list1{t} 0
            wait_for_blocked_client
            r lpush list1{t} a
            assert_equal [$rd read] {list1{t} a}
            $rd blpop list1{t} 0
            wait_for_blocked_client
            r lpush list1{t} b
            assert_equal [$rd read] {list1{t} b}
            assert_match {*p50=*,p99=*,p99.9=*} [latency_percentiles_usec blpop]
            $rd close
        }

        test {latencystats: subcommands} {
            r config resetstat
            r CONFIG SET latency-tracking yes
            r CONFIG SET latency-tracking-info-percentiles "50.0 99.0 99.9"
            r client id

            assert_match {*p50=*,p99=*,p99.9=*} [latency_percentiles_usec client\\|id]
            assert_match {*p50=*,p99=*,p99.9=*} [latency_percentiles_usec config\\|set]
        }

        test {latencystats: measure latency} {
            r config resetstat
            r CONFIG SET latency-tracking yes
            r CONFIG SET latency-tracking-info-percentiles "50.0"
            r DEBUG sleep 0.05
            r SET k v
            set latencystatline_debug [latency_percentiles_usec debug]
            set latencystatline_set [latency_percentiles_usec set]
            regexp "p50=(.+\..+)" $latencystatline_debug -> p50_debug
            regexp "p50=(.+\..+)" $latencystatline_set -> p50_set
            assert {$p50_debug >= 50000}
            assert {$p50_set >= 0}
            assert {$p50_debug >= $p50_set}
        } {} {needs:debug}

        test {latencystats: percentiles configured out of order (incl p0/p100)} {
            r config resetstat
            r CONFIG SET latency-tracking yes
            # Out-of-order list including p0 and p100 exercises the single-pass
            # batch percentile resolver's sort/scatter and the p0->lowest /
            # else->highest equivalent-value handling. The emitted values must
            # stay consistent with the per-percentile path: monotonic
            # non-decreasing by percentile regardless of the configured order.
            r CONFIG SET latency-tracking-info-percentiles "100.0 0.0 99.9 50.0"
            # Build a real spread in the debug-command histogram (fast + slow).
            for {set i 0} {$i < 20} {incr i} { r debug sleep 0 }
            r debug sleep 0.03
            r debug sleep 0.05
            set line [latency_percentiles_usec debug]
            # Labels emitted in the configured (unordered) order.
            assert_match {*p100=*p0=*p99.9=*p50=*} $line
            assert {[regexp {p0=([0-9.]+)} $line -> p0]}
            assert {[regexp {p50=([0-9.]+)} $line -> p50]}
            assert {[regexp {p99\.9=([0-9.]+)} $line -> p999]}
            assert {[regexp {p100=([0-9.]+)} $line -> p100]}
            # Monotonic by percentile despite the unordered emission order
            # (a sort/scatter mismatch between label and value would break this).
            assert {$p0 <= $p50}
            assert {$p50 <= $p999}
            assert {$p999 <= $p100}
            # The spread is real: p100 reflects the ~50ms samples, well above p0.
            assert {$p100 >= 30000}
            assert {$p0 < $p100}
        } {} {needs:debug}

        test {latencystats: stack and heap percentile contexts preserve output} {
            r config resetstat
            r CONFIG SET latency-tracking yes
            # Keep this histogram unchanged while testing different configs.
            # Millisecond samples have wide buckets, exposing a p0 boundary error.
            r debug sleep 0.005
            r debug sleep 0.015
            r debug sleep 0.03
            foreach percentiles {
                {0}
                {100 0 99.9 50 0 50}
                {100 0 99.9 50 1 2 3 4 5 6 7 8 9 10 25 75}
            } {
                r CONFIG SET latency-tracking-info-percentiles $percentiles
                set batch [split [latency_percentiles_usec debug] ,]
                assert_equal [llength $percentiles] [llength $batch]
                # Cross the stack/heap boundary while keeping the same prefix.
                foreach length {17 64} {
                    set padded $percentiles
                    while {[llength $padded] < $length} { lappend padded 100 }
                    r CONFIG SET latency-tracking-info-percentiles $padded
                    set heap [split [latency_percentiles_usec debug] ,]
                    assert_equal $length [llength $heap]
                    assert_equal $batch [lrange $heap 0 [expr {[llength $batch] - 1}]]
                }
            }
            r CONFIG SET latency-tracking-info-percentiles ""
            assert_equal {} [latency_percentiles_usec debug]
            assert_equal OK [r CONFIG SET latency-tracking-info-percentiles "50 99 99.9"]
        } {} {needs:debug}

        test {errorstats: failed call authentication error} {
            r config resetstat
            assert_match {} [errorstat ERR]
            assert_equal [s total_error_replies] 0
            catch {r auth k} e
            assert_match {ERR AUTH*} $e
            assert_match {*count=1*} [errorstat ERR]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=1*} [cmdstat auth]
            assert_equal [s total_error_replies] 1
            r config resetstat
            assert_match {} [errorstat ERR]
        }

        test {errorstats: failed call within MULTI/EXEC} {
            r config resetstat
            assert_match {} [errorstat ERR]
            assert_equal [s total_error_replies] 0
            r multi
            r set a b
            r auth a
            catch {r exec} e
            assert_match {ERR AUTH*} $e
            assert_match {*count=1*} [errorstat ERR]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=0*} [cmdstat set]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=1*} [cmdstat auth]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=0*} [cmdstat exec]
            assert_equal [s total_error_replies] 1

            # MULTI/EXEC command errors should still be pinpointed to him
            catch {r exec} e
            assert_match {ERR EXEC without MULTI} $e
            assert_match {*calls=2,*,rejected_calls=0,failed_calls=1*} [cmdstat exec]
            assert_match {*count=2*} [errorstat ERR]
            assert_equal [s total_error_replies] 2
        }

        test {errorstats: failed call within LUA} {
            r config resetstat
            assert_match {} [errorstat ERR]
            assert_equal [s total_error_replies] 0
            catch {r eval {redis.pcall('XGROUP', 'CREATECONSUMER', 's1', 'mygroup', 'consumer') return } 0} e
            assert_match {*count=1*} [errorstat ERR]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=1*} [cmdstat xgroup\\|createconsumer]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=0*} [cmdstat eval]

            # EVAL command errors should still be pinpointed to him
            catch {r eval a} e
            assert_match {ERR wrong*} $e
            assert_match {*calls=1,*,rejected_calls=1,failed_calls=0*} [cmdstat eval]
            assert_match {*count=2*} [errorstat ERR]
            assert_equal [s total_error_replies] 2
        }

        test {errorstats: failed call NOSCRIPT error} {
            r config resetstat
            assert_equal [s total_error_replies] 0
            assert_match {} [errorstat NOSCRIPT]
            catch {r evalsha NotValidShaSUM 0} e
            assert_match {NOSCRIPT*} $e
            assert_match {*count=1*} [errorstat NOSCRIPT]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=1*} [cmdstat evalsha]
            assert_equal [s total_error_replies] 1
            r config resetstat
            assert_match {} [errorstat NOSCRIPT]
        }

        test {errorstats: failed call NOGROUP error} {
            r config resetstat
            assert_match {} [errorstat NOGROUP]
            r del mystream
            r XADD mystream * f v
            catch {r XGROUP CREATECONSUMER mystream mygroup consumer} e
            assert_match {NOGROUP*} $e
            assert_match {*count=1*} [errorstat NOGROUP]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=1*} [cmdstat xgroup\\|createconsumer]
            r config resetstat
            assert_match {} [errorstat NOGROUP]
        }

        test {errorstats: rejected call unknown command} {
            r config resetstat
            assert_equal [s total_error_replies] 0
            assert_match {} [errorstat ERR]
            catch {r asdf} e
            assert_match {ERR unknown*} $e
            assert_match {*count=1*} [errorstat ERR]
            assert_equal [s total_error_replies] 1
            r config resetstat
            assert_match {} [errorstat ERR]
        }

        test {errorstats: rejected call within MULTI/EXEC} {
            r config resetstat
            assert_equal [s total_error_replies] 0
            assert_match {} [errorstat ERR]
            r multi
            catch {r set} e
            assert_match {ERR wrong number of arguments for 'set' command} $e
            catch {r exec} e
            assert_match {EXECABORT*} $e
            assert_match {*count=1*} [errorstat ERR]
            assert_match {*count=1*} [errorstat EXECABORT]
            assert_equal [s total_error_replies] 2
            assert_match {*calls=0,*,rejected_calls=1,failed_calls=0*} [cmdstat set]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=0*} [cmdstat multi]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=1*} [cmdstat exec]
            assert_equal [s total_error_replies] 2
            r config resetstat
            assert_match {} [errorstat ERR]
        }

        test {errorstats: rejected call due to wrong arity} {
            r config resetstat
            assert_equal [s total_error_replies] 0
            assert_match {} [errorstat ERR]
            catch {r set k} e
            assert_match {ERR wrong number of arguments for 'set' command} $e
            assert_match {*count=1*} [errorstat ERR]
            assert_match {*calls=0,*,rejected_calls=1,failed_calls=0*} [cmdstat set]
            # ensure that after a rejected command, valid ones are counted properly
            r set k1 v1
            r set k2 v2
            assert_match {calls=2,*,rejected_calls=1,failed_calls=0*} [cmdstat set]
            assert_equal [s total_error_replies] 1
        }

        test {errorstats: rejected call by OOM error} {
            r config resetstat
            assert_equal [s total_error_replies] 0
            assert_match {} [errorstat OOM]
            r config set maxmemory 1
            catch {r set a b} e
            assert_match {OOM*} $e
            assert_match {*count=1*} [errorstat OOM]
            assert_match {*calls=0,*,rejected_calls=1,failed_calls=0*} [cmdstat set]
            assert_equal [s total_error_replies] 1
            r config resetstat
            assert_match {} [errorstat OOM]
            r config set maxmemory 0
        }

        test {errorstats: rejected call by authorization error} {
            r config resetstat
            assert_equal [s total_error_replies] 0
            assert_match {} [errorstat NOPERM]
            r ACL SETUSER alice on >p1pp0 ~cached:* +get +info +config
            r auth alice p1pp0
            catch {r set a b} e
            assert_match {NOPERM*} $e
            assert_match {*count=1*} [errorstat NOPERM]
            assert_match {*calls=0,*,rejected_calls=1,failed_calls=0*} [cmdstat set]
            assert_equal [s total_error_replies] 1
            r config resetstat
            assert_match {} [errorstat NOPERM]
            r auth default ""
        }

        test {errorstats: blocking commands} {
            r config resetstat
            set rd [redis_deferring_client]
            $rd client id
            set rd_id [$rd read]
            r del list1{t}

            $rd blpop list1{t} 0
            wait_for_blocked_client
            r client unblock $rd_id error
            assert_error {UNBLOCKED*} {$rd read}
            assert_match {*count=1*} [errorstat UNBLOCKED]
            assert_match {*calls=1,*,rejected_calls=0,failed_calls=1*} [cmdstat blpop]
            assert_equal [s total_error_replies] 1
            $rd close
        }

        test {errorstats: limit errors will not increase indefinitely} {
            r config resetstat
            for {set j 1} {$j <= 1100} {incr j} {
                assert_error "$j my error message" {
                    r eval {return redis.error_reply(string.format('%s my error message', ARGV[1]))} 0 $j
                }
            }

            assert_equal [count_log_message 0 "Errorstats stopped adding new errors"] 1
            assert_equal [count_log_message 0 "Current errors code list"] 1
            assert_equal "count=1" [errorstat ERRORSTATS_DISABLED]

            # Since we currently have no metrics exposed for server.errors, we use lazyfree
            # to verify that we only have 128 errors.
            wait_for_condition 50 100 {
                [s lazyfreed_objects] eq 128
            } else {
                fail "errorstats resetstat lazyfree error"
            }
        }

        test {stats: eventloop metrics} {
            set info1 [r info stats]
            set cycle1 [getInfoProperty $info1 eventloop_cycles]
            set el_sum1 [getInfoProperty $info1 eventloop_duration_sum]
            set cmd_sum1 [getInfoProperty $info1 eventloop_duration_cmd_sum]
            assert_morethan $cycle1 0
            assert_morethan $el_sum1 0
            assert_morethan $cmd_sum1 0
            after 110 ;# default hz is 10, wait for a cron tick. 
            set info2 [r info stats]
            set cycle2 [getInfoProperty $info2 eventloop_cycles]
            set el_sum2 [getInfoProperty $info2 eventloop_duration_sum]
            set cmd_sum2 [getInfoProperty $info2 eventloop_duration_cmd_sum]
            if {$::verbose} { puts "eventloop metrics cycle1: $cycle1, cycle2: $cycle2" }
            assert_morethan $cycle2 $cycle1
            assert_lessthan $cycle2 [expr $cycle1+10] ;# we expect 2 or 3 cycles here, but allow some tolerance
            if {$::verbose} { puts "eventloop metrics el_sum1: $el_sum1, el_sum2: $el_sum2" }
            assert_morethan $el_sum2 $el_sum1
            assert_lessthan $el_sum2 [expr $el_sum1+100000] ;# we expect roughly 100ms here, but allow some tolerance
            if {$::verbose} { puts "eventloop metrics cmd_sum1: $cmd_sum1, cmd_sum2: $cmd_sum2" }
            assert_morethan $cmd_sum2 $cmd_sum1
            assert_lessthan $cmd_sum2 [expr $cmd_sum1+15000] ;# we expect about tens of ms here, but allow some tolerance
        } {} {debug_defrag:skip}

        test {stats: instantaneous metrics} {
            r config resetstat

            set multiplier 1
            if {[r config get io-threads] > 1} {
                # the IO threads also have clients cron job now, and default hz is 10,
                # so the IO thread that have the current client will trigger the main
                # thread to run clients cron job, that will also count as a cron tick
                set multiplier 2
            }

            set retries 0
            for {set retries 1} {$retries < 4} {incr retries} {
                after 1600 ;# hz is 10, wait for 16 cron tick so that sample array is fulfilled
                set value [s instantaneous_eventloop_cycles_per_sec]
                if {$value > 0} break
            }

            assert_lessthan $retries 4
            if {$::verbose} { puts "instantaneous metrics instantaneous_eventloop_cycles_per_sec: $value" }
            assert_morethan $value 0
            assert_lessthan $value [expr $retries*15*$multiplier] ;# default hz is 10
            set value [s instantaneous_eventloop_duration_usec]
            if {$::verbose} { puts "instantaneous metrics instantaneous_eventloop_duration_usec: $value" }
            assert_morethan $value 0
            assert_lessthan $value [expr $retries*22000] ;# default hz is 10, so duration < 1000 / 10, allow some tolerance
        } {} {debug_defrag:skip}

        test {stats: debug metrics} {
            # make sure debug info is hidden
            set info [r info]
            assert_equal [getInfoProperty $info eventloop_duration_aof_sum] {}
            set info_all [r info all]
            assert_equal [getInfoProperty $info_all eventloop_duration_aof_sum] {}

            set info1 [r info debug]

            set aof1 [getInfoProperty $info1 eventloop_duration_aof_sum]
            assert {$aof1 >= 0}
            set cron1 [getInfoProperty $info1 eventloop_duration_cron_sum]
            assert {$cron1 > 0}
            set cycle_max1 [getInfoProperty $info1 eventloop_cmd_per_cycle_max]
            assert {$cycle_max1 > 0}
            set duration_max1 [getInfoProperty $info1 eventloop_duration_max]
            assert {$duration_max1 > 0}

            after 110 ;# hz is 10, wait for a cron tick.
            set info2 [r info debug]

            set aof2 [getInfoProperty $info2 eventloop_duration_aof_sum]
            assert {$aof2 >= $aof1} ;# AOF is disabled, we expect $aof2 == $aof1, but allow some tolerance.
            set cron2 [getInfoProperty $info2 eventloop_duration_cron_sum]
            assert_morethan $cron2 $cron1
            set cycle_max2 [getInfoProperty $info2 eventloop_cmd_per_cycle_max]
            assert {$cycle_max2 >= $cycle_max1}
            set duration_max2 [getInfoProperty $info2 eventloop_duration_max]
            assert {$duration_max2 >= $duration_max1}
        }

        test {stats: client input and output buffer limit disconnections} {
            r config resetstat
            set info [r info stats]
            assert_equal [getInfoProperty $info client_query_buffer_limit_disconnections] {0}
            assert_equal [getInfoProperty $info client_output_buffer_limit_disconnections] {0}
            # set qbuf limit to minimum to test stat
            set org_qbuf_limit [lindex [r config get client-query-buffer-limit] 1]
            r config set client-query-buffer-limit 1048576
            catch {r set key [string repeat a 1048576]}
            set info [r info stats]
            assert_equal [getInfoProperty $info client_query_buffer_limit_disconnections] {1}
            r config set client-query-buffer-limit $org_qbuf_limit
            # set outbuf limit to just 10 to test stat
            set org_outbuf_limit [lindex [r config get client-output-buffer-limit] 1]
            r config set client-output-buffer-limit "normal 10 0 0"
            r set key [string repeat a 100000] ;# to trigger output buffer limit check this needs to be big
            catch {r get key}
            r config set client-output-buffer-limit $org_outbuf_limit
            set info [r info stats]
            assert_equal [getInfoProperty $info client_output_buffer_limit_disconnections] {1}
        } {} {logreqres:skip} ;# same as obuf-limits.tcl, skip logreqres

        test {clients: pubsub clients} {
            set info [r info clients]
            assert_equal [getInfoProperty $info pubsub_clients] {0}
            set rd1 [redis_deferring_client]
            set rd2 [redis_deferring_client]
            # basic count
            assert_equal {1} [ssubscribe $rd1 {chan1}]
            assert_equal {1} [subscribe $rd2 {chan2}]
            set info [r info clients]
            assert_equal [getInfoProperty $info pubsub_clients] {2}
            # unsubscribe non existing channel
            assert_equal {1} [unsubscribe $rd2 {non-exist-chan}]
            set info [r info clients]
            assert_equal [getInfoProperty $info pubsub_clients] {2}
            # count change when client unsubscribe all channels
            assert_equal {0} [unsubscribe $rd2 {chan2}]
            set info [r info clients]
            assert_equal [getInfoProperty $info pubsub_clients] {1}
            # non-pubsub clients should not be involved
            assert_equal {0} [unsubscribe $rd2 {non-exist-chan}]
            set info [r info clients]
            assert_equal [getInfoProperty $info pubsub_clients] {1}
            # close all clients
            $rd1 close
            $rd2 close
            wait_for_condition 100 50 {
                [getInfoProperty [r info clients] pubsub_clients] eq {0}
            } else {
                fail "pubsub clients did not clear"
            }
        }

        test {clients: watching clients} {
            set r2 [redis_client]
            assert_equal [s watching_clients] 0
            assert_equal [s total_watched_keys] 0
            assert_match {*watch=0*} [r client info]
            assert_match {*watch=0*} [$r2 client info]
            # count after watch key
            $r2 watch key
            assert_equal [s watching_clients] 1
            assert_equal [s total_watched_keys] 1
            assert_match {*watch=0*} [r client info]
            assert_match {*watch=1*} [$r2 client info]
            # the same client watch the same key has no effect
            $r2 watch key
            assert_equal [s watching_clients] 1
            assert_equal [s total_watched_keys] 1
            assert_match {*watch=0*} [r client info]
            assert_match {*watch=1*} [$r2 client info]
            # different client watch different key
            r watch key2
            assert_equal [s watching_clients] 2
            assert_equal [s total_watched_keys] 2
            assert_match {*watch=1*} [$r2 client info]
            assert_match {*watch=1*} [r client info]
            # count after unwatch
            r unwatch
            assert_equal [s watching_clients] 1
            assert_equal [s total_watched_keys] 1
            assert_match {*watch=0*} [r client info]
            assert_match {*watch=1*} [$r2 client info]
            $r2 unwatch
            assert_equal [s watching_clients] 0
            assert_equal [s total_watched_keys] 0
            assert_match {*watch=0*} [r client info]
            assert_match {*watch=0*} [$r2 client info]

            # count after watch/multi/exec
            $r2 watch key
            assert_equal [s watching_clients] 1
            $r2 multi
            $r2 exec
            assert_equal [s watching_clients] 0
            # count after watch/multi/discard
            $r2 watch key
            assert_equal [s watching_clients] 1
            $r2 multi
            $r2 discard
            assert_equal [s watching_clients] 0
            # discard without multi has no effect
            $r2 watch key
            assert_equal [s watching_clients] 1
            catch {$r2 discard} e
            assert_equal [s watching_clients] 1
            # unwatch without watch has no effect
            r unwatch
            assert_equal [s watching_clients] 1
            # after disconnect, since close may arrive later, or the client may
            # be freed asynchronously, we use a wait_for_condition
            $r2 close
            wait_for_watched_clients_count 0
        }
 
        test {clients: active_clients} {
            set info [r info clients]
            set ac [getInfoProperty $info active_clients]
            # The test connection just ran a command, so at least 1 client is active
            assert_morethan_equal $ac 1

            # Create additional clients and make them active
            set r2 [redis_client]
            set r3 [redis_client]
            $r2 ping
            $r3 ping

            # Within the 512ms window, all 3 clients should be counted
            set info [r info clients]
            set ac [getInfoProperty $info active_clients]
            assert_morethan_equal $ac 3

            # After the window expires (512ms), idle clients should drop off
            wait_for_condition 20 100 {
                [getInfoProperty [r info clients] active_clients] <= 1
            } else {
                fail "active_clients did not drop after window expired"
            }

            $r2 close
            $r3 close
        }

        test {stats: client processing and pipeline metrics} {
            set info1 [r info stats]
            set proc_events1 [getInfoProperty $info1 total_client_processing_events]
            set cycles1 [getInfoProperty $info1 eventloop_cycles_with_clients_processing]
            set plsum1 [getInfoProperty $info1 avg_pipeline_length_sum]
            set plcnt1 [getInfoProperty $info1 avg_pipeline_length_cnt]

            # Issue several commands
            r ping
            r ping
            r ping

            set info2 [r info stats]
            set proc_events2 [getInfoProperty $info2 total_client_processing_events]
            set cycles2 [getInfoProperty $info2 eventloop_cycles_with_clients_processing]
            set plsum2 [getInfoProperty $info2 avg_pipeline_length_sum]
            set plcnt2 [getInfoProperty $info2 avg_pipeline_length_cnt]
            set plavg2 [getInfoProperty $info2 avg_pipeline_length]

            # processInputBuffer was called for 3 PINGs + the INFO call = at least 4
            assert_morethan_equal [expr {$proc_events2 - $proc_events1}] 4

            # At least one eventloop cycle processed client input
            assert_morethan $cycles2 $cycles1

            # Cycles with clients can never exceed total processInputBuffer calls
            assert_morethan_equal $proc_events2 $cycles2

            # Pipeline sum and cnt increased (3 PINGs + INFO, each batch of 1)
            assert_morethan_equal [expr {$plsum2 - $plsum1}] 4
            assert_morethan_equal [expr {$plcnt2 - $plcnt1}] 4

            # Average pipeline length is a valid positive number
            assert_morethan $plavg2 0
        }

        test {stats: client processing metrics reset with CONFIG RESETSTAT} {
            # Build up meaningful counter values
            for {set i 0} {$i < 20} {incr i} { r ping }

            set info_before [r info stats]
            set proc_before [getInfoProperty $info_before total_client_processing_events]
            set cycles_before [getInfoProperty $info_before eventloop_cycles_with_clients_processing]
            set plsum_before [getInfoProperty $info_before avg_pipeline_length_sum]
            set plcnt_before [getInfoProperty $info_before avg_pipeline_length_cnt]

            # Verify counters are meaningfully large before resetting
            assert_morethan $proc_before 10
            assert_morethan $cycles_before 0
            assert_morethan $plsum_before 10
            assert_morethan $plcnt_before 10

            r config resetstat

            set info_after [r info stats]
            set proc_after [getInfoProperty $info_after total_client_processing_events]
            set cycles_after [getInfoProperty $info_after eventloop_cycles_with_clients_processing]
            set plsum_after [getInfoProperty $info_after avg_pipeline_length_sum]
            set plcnt_after [getInfoProperty $info_after avg_pipeline_length_cnt]

            # Counters should be near zero (only RESETSTAT + INFO ran after reset)
            assert_lessthan_equal $proc_after 3
            assert_lessthan_equal $cycles_after 3
            assert_lessthan_equal $plsum_after 3
            assert_lessthan_equal $plcnt_after 3
        }

        test {stats: avg_pipeline_length counts the commands decoded per batch} {
            # In the main thread a batch also ends once its commands hold
            # lookahead * 32 arguments: with lookahead 4 a batch takes two of
            # the 65-argument MSETs below, not four. The pipeline is kept under
            # the client's 4KB write buffer, so that it is sent in one write.
            set orig_lookahead [lindex [r config get lookahead] 1]
            r config set lookahead 4
            set kv {}
            for {set j 0} {$j < 32} {incr j} {lappend kv "{pl}:$j" $j}
            set proto ""
            for {set i 0} {$i < 4} {incr i} {append proto [formatCommand mset {*}$kv]}
            set re {avg-pipeline-len-sum=([0-9]+) avg-pipeline-len-cnt=([0-9]+)}
            assert {[regexp $re [r client info] -> sum1 cnt1]}
            r write $proto
            r flush
            for {set i 0} {$i < 4} {incr i} {assert_equal OK [r read]}
            assert {[regexp $re [r client info] -> sum2 cnt2]}
            r config set lookahead $orig_lookahead

            # Each command is counted once: the four MSETs and the second
            # CLIENT INFO.
            assert_equal 5 [expr {$sum2 - $sum1}]
            # I/O threads always decode up to lookahead commands.
            if {[lindex [r config get io-threads] 1] == 1} {
                # Two batches for the MSETs (more if they arrived in several
                # reads), and one for CLIENT INFO.
                assert_morethan_equal [expr {$cnt2 - $cnt1 - 1}] 2
            }
        }
    }
}

start_server {tags {"info" "external:skip"} overrides {io-threads 4 io-threads-do-reads yes}} {
    test {clients: active_clients with io-thread one-by-one commands} {
        r config resetstat

        set clients {}
        set clients_num 16
        for {set i 0} {$i < $clients_num} {incr i} {
            lappend clients [redis_client]
        }

        # Run request/response (non-pipelined) traffic on many clients.
        for {set round 0} {$round < 5} {incr round} {
            set i 0
            foreach c $clients {
                $c set key:$round:$i value
                incr i
            }
        }

        # We are still within the 512ms active-client window.
        set info [r info clients]
        set ac [getInfoProperty $info active_clients]

        foreach c $clients {
            $c close
        }

        # The query client itself is active; additional active clients should
        # also be counted. If this is <= 1, IO-thread one-by-one traffic was
        # likely missed by active-client accounting.
        assert_morethan_equal $ac 2
    }
}

start_server {tags {"info" "external:skip"}} {
    # Total number of child (overflow) buckets in all the hash tables printed
    # by DEBUG HTSTATS <db> full.
    proc htstats_child_buckets {htstats} {
        set total 0
        foreach {_ n} [regexp -all -inline {child buckets: ([0-9]+)} $htstats] {
            incr total $n
        }
        return $total
    }

    test {memory: database and pubsub overhead and rehashing dict count} {
        r flushall

        # Fill an 8-bucket table with one entry less than its slot capacity,
        # so the next entry fills it and the one after that triggers
        # rehashing. Don't use a table with a single bucket, since then all the
        # keys end up in the same bucket and rehashing ends instantly.
        set bucket_size 64
        set ht0_buckets 8
        set ht1_buckets 16

        populate [expr {$ht0_buckets * [dict_bucket_slots] - 1}]

        # Verify rehashing is not ongoing
        wait_for_condition 100 10 {
            [dict get [r memory stats] db.dict.rehashing.count] == 0
        } else {
            fail "Rehashing did not finish in time"
        }

        # Verify the info reflects steady state. Entries that don't fit in the
        # top-level bucket they hash to go to child buckets, which are counted
        # too; how many depends on the hash seed.
        set info_mem [r info memory]
        set mem_stats [r memory stats]
        set children [htstats_child_buckets [r debug HTSTATS 9 full]]
        assert_equal [getInfoProperty $info_mem mem_overhead_db_hashtable_rehashing] {0}
        assert_equal [dict get $mem_stats overhead.db.hashtable.lut] [expr ($ht0_buckets + $children) * $bucket_size]
        assert_equal [dict get $mem_stats overhead.db.hashtable.rehashing] {0}
        assert_equal [dict get $mem_stats db.dict.rehashing.count] {0}

        # Set 2 more keys to trigger rehashing
        # get the info within a transaction to make sure the rehashing is not completed
        r multi 
        r set this_will_reach_max_load_factor 1
        r set this_must_be_rehashed 1
        r info memory
        r memory stats
        r debug HTSTATS 9 full
        set res [r exec]
        set info_mem [lindex $res 2]
        set mem_stats [lindex $res 3]
        set children [htstats_child_buckets [lindex $res 4]]

        # Verify the info reflects rehashing state. The rehashing overhead is
        # the top-level array of the table that is being rehashed.
        assert_range [getInfoProperty $info_mem mem_overhead_db_hashtable_rehashing] 1 [expr $ht0_buckets * $bucket_size]
        assert_equal [dict get $mem_stats overhead.db.hashtable.lut] [expr ($ht0_buckets + $ht1_buckets + $children) * $bucket_size]
        assert_equal [dict get $mem_stats overhead.db.hashtable.rehashing] [expr $ht0_buckets * $bucket_size]
        assert_equal [dict get $mem_stats db.dict.rehashing.count] {1}
    } {} {needs:debug}

    test {memory: used_memory_peak_time is updated when used_memory_peak is updated} {
        r flushall

        # Add a large string to trigger memory peak tracking
        set time_before_add_large_str [clock seconds]
        r set large_str [string repeat "a" 1000000]
        assert {[s used_memory_peak_time] >= $time_before_add_large_str}

        r del large_str

        # Note: this info command must be called after the del operation to ensure
        # the peak memory measurement isn't affected by the info command itself
        # potentially increasing peak memory.
        set peak_value [s used_memory_peak]

        # Add a small string, which cannot exceed the previous peak value
        r set small_str [string repeat "a" 1000]
        assert {[s used_memory_peak] == $peak_value}
    }
}

start_cluster 1 0 {tags {external:skip cluster}} {
    test "Verify that LUT overhead is properly updated when dicts are emptied or reused (issue #13973)" {
        R 0 set k v ;# Make dbs overhead displayed
        set info_mem [r memory stats]
        set overhead_main [dict get $info_mem db.0 overhead.hashtable.main]
        set overhead_expires [dict get $info_mem db.0 overhead.hashtable.expires]
        assert_range $overhead_main 1 5000
        assert_range $overhead_expires 1 1000

        # In cluster mode, we use KVSTORE_FREE_EMPTY_DICTS to ensure that dicts
        # are freed when they are emptied. This test verifies that after a dict
        # is cleared, the lut overhead is properly updated, preventing it from 
        # growing indefinitely.
        for {set j 1} {$j <= 500} {incr j} {
            R 0 set k v
            R 0 del k
        }
        R 0 set k v ;# Make dbs overhead displayed
        set info_mem [r memory stats]
        assert_equal [dict get $info_mem db.0 overhead.hashtable.main] $overhead_main
        assert_equal [dict get $info_mem db.0 overhead.hashtable.expires] $overhead_expires
    }
}
