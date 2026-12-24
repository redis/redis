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

start_server {tags {"auth external:skip"}} {
    test {ACL AUTHLOG records only successful explicit authentication and retains no arguments} {
        r auth default ignored
        assert_equal {} [r acl authlog]
        r config set acl-authlog-max-len 2
        set rr [redis [srv host] [srv port] 0 $::tls]
        set id [$rr client id]
        regexp { addr=([^ ]+)} [$rr client info] -> addr
        assert_equal {} [r acl authlog]
        set password [r acl genpass]
        r config set requirepass $password
        assert_error {WRONGPASS*} {$rr auth wrong}
        set failures [r acl log]
        assert_equal 1 [llength $failures]
        assert_equal {} [r acl authlog]
        $rr auth $password
        $rr hello 2 auth default $password
        $rr close
        set events [r acl authlog]
        assert_equal 2 [llength $events]
        assert_equal -1 [string first $password $events]
        foreach event $events command {hello auth} {
            assert_equal 6 [dict size $event]
            assert_equal $command [dict get $event command]
            assert_equal default [dict get $event username]
            assert_equal $id [dict get $event client-id]
            assert_equal $addr [dict get $event addr]
            assert {[dict get $event timestamp-created] > 0}
        }
        set last_id [dict get [lindex $events 0] entry-id]
        r auth default $password
        assert_equal 2 [llength [r acl authlog]]
        assert_equal [lindex $events 0] [lindex [r acl authlog] 1]
        assert_equal [expr {$last_id+1}] [dict get [lindex [r acl authlog 1] 0] entry-id]
        assert_equal [dict get [lindex $failures 0] entry-id] [dict get [lindex [r acl log] 0] entry-id]
        r config set acl-authlog-max-len 1
        assert_equal 1 [llength [r acl authlog]]
        r config set acl-authlog-max-len 0
        assert_equal {} [r acl authlog]
        r config set requirepass ""
    }

    test {ACL AUTHLOG filters on write and requires explicit permission} {
        r acl setuser app on nopass +acl|log
        r config set acl-authlog-max-len 4 acl-authlog-user default
        set rr [redis [srv host] [srv port] 0 $::tls]
        $rr auth app ignored
        assert_error {NOPERM*} {$rr acl authlog}
        assert_equal {} [r acl authlog]
        r auth default ignored
        set event [lindex [r acl authlog] 0]
        assert_equal default [dict get $event username]
        assert_equal OK [r acl authlog reset]
        assert_equal {} [r acl authlog]
        r config set acl-authlog-user ""
        $rr auth app ignored
        $rr close
        set next [lindex [r acl authlog] 0]
        assert_equal app [dict get $next username]
        assert_equal [expr {[dict get $event entry-id]+1}] [dict get $next entry-id]
    }
}
