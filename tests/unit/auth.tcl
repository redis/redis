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

start_server {tags {"auth external:skip"}} {
    test {AUTH fails if there is no password configured server side} {
        catch {r auth foo} err
        set _ $err
    } {ERR *any password*}

    test {Arity check for auth command} {
        catch {r auth a b c} err
        set _ $err
    } {*syntax error*}
}

start_server {tags {"auth external:skip"} overrides {requirepass foobar}} {
    test {AUTH fails when a wrong password is given} {
        catch {r auth wrong!} err
        set _ $err
    } {WRONGPASS*}

    test {Arbitrary command gives an error when AUTH is required} {
        catch {r set foo bar} err
        set _ $err
    } {NOAUTH*}

    test {AUTH succeeds when the right password is given} {
        r auth foobar
    } {OK}

    test {Once AUTH succeeded we can actually send commands to the server} {
        r set foo 100
        r incr foo
    } {101}

    test {For unauthenticated clients multibulk and bulk length are limited} {
        set rr [redis [srv "host"] [srv "port"] 0 $::tls]
        $rr write "*100\r\n"
        $rr flush
        catch {[$rr read]} e
        assert_match {*unauthenticated multibulk length*} $e
        $rr close

        set rr [redis [srv "host"] [srv "port"] 0 $::tls]
        $rr write "*1\r\n\$100000000\r\n"
        $rr flush
        catch {[$rr read]} e
        assert_match {*unauthenticated bulk length*} $e
        $rr close
    }

    test {For unauthenticated clients output buffer is limited} {
        set rr [redis [srv "host"] [srv "port"] 1 $::tls]
        $rr SET x 5
        catch {[$rr read]} e
        assert_match {*NOAUTH Authentication required*} $e

        # Fill the output buffer in a loop without reading it and make
        # sure the client disconnected.
        # Considering the socket eat some of the replies, we are testing
        # that such client can't consume more than few MB's.
        catch {
            for {set j 0} {$j < 1000000} {incr j} {
                    $rr SET x 5
            }
        } e
        assert_match {I/O error reading reply} $e
    }
}

source tests/support/cli.tcl

proc with_external_auth {password code} {
    set saved {}
    foreach name {external host port auth} {
        if {[info exists ::$name]} {
            dict set saved $name [set ::$name]
        }
    }
    set ::external 1
    set ::host [srv 0 host]
    set ::port [srv 0 port]
    set ::auth $password
    set clients [info commands ::redis::redisHandle*]
    catch {uplevel 1 $code} message options
    foreach client [info commands ::redis::redisHandle*] {
        if {[lsearch -exact $clients $client] == -1} {
            $client close
        }
    }
    foreach name {external host port auth} {
        if {[dict exists $saved $name]} {
            set ::$name [dict get $saved $name]
        } else {
            unset ::$name
        }
    }
    return -options $options $message
}

start_server {tags {"auth external:skip"}} {
    set password {|}
    r config set requirepass $password

    test {External authentication preserves command-line password bytes} {
        catch {
            foreach hex {
                706c61696e c3a9e6bca2e5ad97 c382c2a3 c383c2a9
                f09f9491 c3b0c29fc294c291 7265766965772dc3a9f09f9491
                7c 2d2d61757468 6122625c630a
            } {
                set candidate [binary format H* $hex]
                r config set requirepass $candidate
                binary scan $candidate c* bytes
                set octal {}
                foreach byte $bytes { append octal [format {\0%03o} [expr {$byte & 255}]] }
                set flags [list --host [srv host] --port [srv port] --clients 1 \
                    --single unit/other --only {SELECT an out of range DB} \
                    --dont-pre-clean --dont-clean --timeout 60 --auth unused --skiptest --auth]
                if {$::tls} { lappend flags --tls }
                # Construct argv in the shell so Tcl cannot re-encode the fixture bytes.
                set output [exec env TERM=dumb sh -c {
                    password=$(printf '%b.' "$1")
                    shift
                    exec ./runtest "$@" --auth "${password%.}"
                } runtest-auth $octal {*}$flags]
                assert_match {*\[ok\]: SELECT an out of range DB*} $output
            }
        } message options
        r config set requirepass $password
        return -options $options $message
    }

    test {External authentication applies to synchronous clients} {
        with_external_auth $password {
            foreach factory {
                {redis_client}
                {redis_client_by_addr [srv host] [srv port]}
                {redis [srv host] [srv port] 0 $::tls}
            } {
                set client [eval $factory]
                assert_equal PONG [$client ping]
                $client close
            }
        }
    }

    test {External authentication consumes deferred AUTH replies} {
        with_external_auth $password {
            foreach factory {
                {redis_deferring_client}
                {redis_deferring_client_by_addr [srv host] [srv port]}
            } {
                set client [eval $factory]
                $client ping
                $client echo payload
                assert_equal PONG [$client read]
                assert_equal payload [$client read]
                $client close
            }
        }
    }

    test {External authentication consumes AUTH before raw replies} {
        with_external_auth $password {
            set client [redis [srv host] [srv port] 0 $::tls {} 1]
            assert_equal +PONG [$client ping]
            $client close
        }
    }

    test {External authentication is restored by explicit reconnect} {
        set saved_server [lindex $::servers end]
        set temporary_client [redis [srv host] [srv port] 0 $::tls]
        set temporary_server $saved_server
        dict set temporary_server client $temporary_client
        lset ::servers end $temporary_server
        catch {
            with_external_auth $password {
                reconnect
                assert_equal PONG [r ping]
                if {!$::singledb} {
                    assert_match {* db=9 *} [r client info]
                }
            }
        } message options
        catch {$temporary_client close}
        lset ::servers end $saved_server
        return -options $options $message
    }

    test {External authentication is restored by automatic reconnect} {
        with_external_auth $password {
            set client [redis_client]
            $client reconnect 1
            set ::auth wrong-password
            r client kill id [$client client id]
            assert_equal PONG [$client ping]
            $client close
        }
    }

    test {External authentication survives a dropped deferred connection} {
        with_external_auth $password {
            set client [redis_deferring_client]
            $client client id
            r client kill id [$client read]
            assert_error {I/O error*} {
                $client ping
                $client read
            }
            $client echo payload
            assert_equal payload [$client read]
            $client close
        }
    }

    test {External authentication rejects wrong passwords without leaking clients} {
        with_external_auth wrong-password {
            set clients [lsort [info commands ::redis::redisHandle*]]
            set channels [lsort [chan names]]
            foreach readraw {0 1} {
                assert_error {WRONGPASS*} {redis [srv host] [srv port] 0 $::tls {} $readraw}
                assert_equal $clients [lsort [info commands ::redis::redisHandle*]]
                assert_equal $channels [lsort [chan names]]
            }
        }
    }

    test {External authentication rejects revoked passwords on reconnect} {
        with_external_auth $password {
            set client [redis_client]
            set channel [$client channel]
            $client reconnect 1
            r client kill id [$client client id]
            r config set requirepass changed-password
            catch {
                assert_error {WRONGPASS*} {$client ping}
                assert_equal -1 [lsearch -exact [chan names] $channel]
            } message options
            r config set requirepass $password
            return -options $options $message
        }
    }

    test {External authentication reaches replication streams} {
        with_external_auth $password {
            set stream [attach_to_replication_stream]
            catch {
                r set external-auth-repl payload
                assert_replication_stream $stream {
                    {select *}
                    {set external-auth-repl payload}
                }
            } message options
            if {[lsearch -exact [chan names] $stream] != -1} {
                close_replication_stream $stream
            }
            return -options $options $message
        }
    }

    test {External authentication rejects wrong passwords on replication streams without leaking channels} {
        with_external_auth wrong-password {
            set channels [lsort [chan names]]
            assert_error {*WRONGPASS*} {attach_to_replication_stream}
            assert_equal $channels [lsort [chan names]]
        }
    }

    test {External authentication does not leak replication channels when setup is rejected} {
        with_external_auth $password {
            set channels [lsort [chan names]]
            r acl setuser default -config|set
            catch {
                assert_error {*NOPERM*} {attach_to_replication_stream}
                assert_equal $channels [lsort [chan names]]
            } message options
            r acl setuser default +config|set
            return -options $options $message
        }
    }

    test {External authentication reaches redis-cli with special passwords} {
        catch {
            foreach candidate [list {|} [encoding convertto utf-8 {é漢字}] \
                {external $[test]; ' password} [binary format H* f09f9491] "line\nfeed\n"] {
                r config set requirepass $candidate
                with_external_auth $candidate {
                    assert_equal PONG [exec {*}[rediscli [srv host] [srv port]] PING]
                    assert_equal OK [exec {*}[rediscli [srv host] [srv port] [list -n [expr {$::singledb ? 0 : 9}] SET external-auth-option -p]]]
                    assert_equal -p [r get external-auth-option]
                }
            }
        } message options
        r config set requirepass $password
        return -options $options $message
    }

    test {External authentication is not applied to other servers} {
        start_server {} {
            if {[catch {
                with_external_auth $password {
                    set ::host [srv -1 host]
                    set ::port [srv -1 port]
                    set client [redis_client]
                    assert_equal PONG [$client ping]
                    $client close
                    assert_equal PONG [exec {*}[rediscli [srv host] [srv port]] PING]
                }
            } message]} {
                fail $message
            }
        }
    }

    test {External authentication reaches background write clients} {
        with_external_auth $password {
            set handle [start_write_load [srv host] [srv port] 0 external-auth-key 8]
            catch {
                wait_for_condition 50 20 {
                    [r get external-auth-key] eq {xxxxxxxx}
                } else {
                    fail "Authenticated write load did not write its key"
                }
                wait_load_handlers_disconnected
            } message options
            stop_write_load $handle
            return -options $options $message
        }
    } {} {singledb:skip}

    test {External authentication reaches background complex-data clients} {
        with_external_auth $password {
            r flushdb
            set handle [start_bg_complex_data [srv host] [srv port] 9 10]
            catch {
                wait_for_condition 50 20 {
                    [r dbsize] > 0
                } else {
                    fail "Authenticated complex-data load did not write keys"
                }
                wait_load_handlers_disconnected
            } message options
            stop_bg_complex_data $handle
            return -options $options $message
        }
    } {} {singledb:skip}
}

start_server {tags {"auth_binary_password external:skip"}} {
    test {AUTH fails when binary password is wrong} {
        r config set requirepass "abc\x00def"
        catch {r auth abc} err
        set _ $err
    } {WRONGPASS*}

    test {AUTH succeeds when binary password is correct} {
        r config set requirepass "abc\x00def"
        r auth "abc\x00def"
    } {OK}

    start_server {tags {"masterauth"}} {
        set master [srv -1 client]
        set master_host [srv -1 host]
        set master_port [srv -1 port]
        set slave [srv 0 client]

        foreach rdbchannel {yes no} {
            test "MASTERAUTH test with binary password rdbchannel=$rdbchannel" {
                $slave slaveof no one
                $master config set requirepass "abc\x00def"
                $master config set repl-rdb-channel $rdbchannel

                # Configure the replica with masterauth
                set loglines [count_log_lines 0]
                $slave config set masterauth "abc"
                $slave config set repl-rdb-channel $rdbchannel
                $slave slaveof $master_host $master_port

                # Verify replica is not able to sync with master
                wait_for_log_messages 0 {"*Unable to AUTH to MASTER*"} $loglines 1000 10
                assert_equal {down} [s 0 master_link_status]

                # Test replica with the correct masterauth
                $slave config set masterauth "abc\x00def"
                wait_for_condition 50 100 {
                    [s 0 master_link_status] eq {up}
                } else {
                    fail "Can't turn the instance into a replica"
                }
            }
        }
    }
}
