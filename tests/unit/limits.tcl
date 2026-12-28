# Opens deferring clients until one fails. Returns the clients and the error.
proc fill_clients {} {
    set clients {}
    catch {
        for {set c 0} {$c < 50} {incr c} {
            set rd [redis_deferring_client]
            lappend clients $rd
            $rd ping
            $rd read
        }
    } e
    return [list $clients $e]
}

start_server {tags {"limits network external:skip"} overrides {maxclients 10}} {
    if {$::tls} {
        set expected_code "*I/O error*"
    } else {
        set expected_code "*ERR max*reached*"
    }
    test {Check if maxclients works refusing connections} {
        set c 0
        catch {
            while {$c < 50} {
                incr c
                set rd [redis_deferring_client]
                $rd ping
                $rd read
                after 100
            }
        } e
        assert {$c > 8 && $c <= 10}
        set e
    } $expected_code
}

start_server {tags {"limits network external:skip"} overrides {maxclients 20 maxclients-reserved 5}} {
    if {$::tls} {
        set expected_code "*I/O error*"
    } else {
        set expected_code "*ERR max number of user clients reached*"
    }

    test {maxclients-reserved: normal clients stop before the reserved slots} {
        set clients {}
        set c 0
        catch {
            while {$c < 50} {
                incr c
                set rd [redis_deferring_client]
                lappend clients $rd
                $rd ping
                $rd read
            }
        } e
        # The test client also takes a slot, so at most 15 are connected.
        assert {$c > 12 && $c <= 16}
        foreach rd $clients {catch {$rd close}}
        set e
    } $expected_code

    test {maxclients-reserved: unix socket clients can use the reserved slots} {
        set clients {}
        catch {
            for {set c 0} {$c < 50} {incr c} {
                set rd [redis_deferring_client]
                lappend clients $rd
                $rd ping
                $rd read
            }
        }
        # The TCP clients are now at their limit, a new one is rejected.
        catch {
            set rd [redis_deferring_client]
            lappend clients $rd
        } e
        assert_match $expected_code $e
        # A unix socket client still gets in, up to maxclients.
        assert_equal PONG [exec {*}[rediscli_unixsocket [srv unixsocket]] PING]
        foreach rd $clients {catch {$rd close}}
    }
}

start_server {tags {"limits network external:skip"} overrides {maxclients 20 maxclients-reserved 5 priority-subnets 10.0.0.0/8,127.0.0.0/8}} {
    if {$::tls} {
        set expected_code "*I/O error*"
        set expected_total "*I/O error*"
    } else {
        set expected_code "*ERR max number of user clients reached*"
        set expected_total "*ERR max number of clients reached*"
    }

    test {priority-subnets: clients from a matching subnet can use the reserved slots} {
        # Loopback matches, so the clients are not limited to 15. They stop at
        # maxclients (20) with the error of the total limit.
        lassign [fill_clients] clients e
        assert {[llength $clients] > 16}
        assert_match $expected_total $e
        foreach rd $clients {catch {$rd close}}
    }

    test {priority-subnets: CONFIG SET affects new connections only} {
        set before [redis_deferring_client]
        $before ping
        assert_equal PONG [$before read]
        r config set priority-subnets 10.0.0.0/8
        # Loopback is not priority any more, so new clients stop at 15 ...
        lassign [fill_clients] clients e
        assert_match $expected_code $e
        # ... and the client that was accepted before the change still works.
        $before ping
        assert_equal PONG [$before read]
        foreach rd $clients {catch {$rd close}}
        $before close
        r config set priority-subnets {10.0.0.0/8, 127.0.0.0/8}
    }

    test {priority-subnets: valid and invalid values} {
        r config set priority-subnets "10.0.0.0/8,::1 192.168.1.1 2001:db8::/32"
        assert_equal "10.0.0.0/8,::1 192.168.1.1 2001:db8::/32" [lindex [r config get priority-subnets] 1]
        r config set priority-subnets ""
        assert_equal "" [lindex [r config get priority-subnets] 1]
        foreach bad {10.0.0.0/33 ::1/129 localhost 10.0.0.0/ /8 10.0.0.0/8x} {
            catch {r config set priority-subnets $bad} e
            assert_match {*invalid IP address or CIDR range*} $e
        }
        r config set priority-subnets {10.0.0.0/8, 127.0.0.0/8}
    }
}

start_server {tags {"limits network external:skip"} overrides {maxclients 20 maxclients-reserved 5}} {
    # The tests use internal-tls-port when the suite runs with TLS.
    if {$::tls} {
        set iconf internal-tls-port
        set expected_code "*I/O error*"
    } else {
        set iconf internal-port
        set expected_code "*ERR max number of user clients reached*"
    }

    test "$iconf: clients on it can use the reserved slots" {
        set iport [find_available_port $::baseport $::portcount]
        r config set $iconf $iport
        lassign [fill_clients] clients e
        assert_match $expected_code $e
        # The normal slots are full, but the internal port still accepts.
        set internal [redis [srv 0 host] $iport 1 $::tls]
        $internal ping
        assert_equal PONG [$internal read]
        $internal close
        foreach rd $clients {catch {$rd close}}
        r config set $iconf 0
    }

    test "$iconf: same port as port is refused" {
        catch {r config set $iconf [srv 0 port]} e
        assert_match {*must be different*} $e
    }

    test {internal-tls-port: same port as internal-port is refused} {
        set iport [find_available_port $::baseport $::portcount]
        r config set internal-port $iport
        catch {r config set internal-tls-port $iport} e
        assert_match {*must be different*} $e
        r config set internal-port 0
    }

    test "$iconf: 0 closes the listener" {
        set iport [find_available_port $::baseport $::portcount]
        r config set $iconf $iport
        r config set $iconf 0
        assert_error {*connection refused*} {redis [srv 0 host] $iport 1 $::tls}
    }
}

start_server {tags {"limits network external:skip"} overrides {maxclients 20 maxclients-reserved 5}} {
    test {maxclients-reserved: INFO counts priority clients} {
        # The test client is a normal TCP client.
        assert_equal 0 [s connected_priority_clients]
        r config set priority-subnets 127.0.0.0/8
        set rd [redis_deferring_client]
        $rd ping
        $rd read
        assert_equal 1 [s connected_priority_clients]
        $rd close
        wait_for_condition 50 100 {
            [s connected_priority_clients] == 0
        } else {
            fail "connected_priority_clients was not decremented"
        }
        r config set priority-subnets ""
    }

    test {maxclients-reserved: INFO counts rejected user connections} {
        r config resetstat
        lassign [fill_clients] clients e
        foreach rd $clients {catch {$rd close}}
        assert_equal 1 [s rejected_user_connections]
        assert_equal 1 [s rejected_connections]
        r config resetstat
        assert_equal 0 [s rejected_user_connections]
    }

    # With TLS the error is not received, it is written before the handshake.
    if {!$::tls} {
        test {maxclients-reserved: exact error text} {
            lassign [fill_clients] clients e
            foreach rd $clients {catch {$rd close}}
            assert_equal {ERR max number of user clients reached} $e
        }
    }
}

start_server {tags {"limits network external:skip"} overrides {maxclients 10 priority-subnets 127.0.0.0/8}} {
    test {maxclients-reserved 0: priority clients get no extra slots} {
        r config resetstat
        lassign [fill_clients] clients e
        foreach rd $clients {catch {$rd close}}
        if {!$::tls} {
            assert_match {*ERR max number of clients reached*} $e
        }
        # The test client takes a slot, the other 9 are the deferring clients.
        assert_equal 9 [llength $clients]
        assert_equal 0 [s rejected_user_connections]
        assert_equal 1 [s rejected_connections]
    }
}

start_server {tags {"limits network external:skip"} overrides {priority-subnets 10.0.0.0/8,192.168.1.10,::1}} {
    # The list as documented in redis.conf, loaded from a config file.
    test {priority-subnets: a list loaded from the config file} {
        assert_equal {10.0.0.0/8,192.168.1.10,::1} [lindex [r config get priority-subnets] 1]
    }
}

start_server {tags {"limits network external:skip slow"} overrides {maxclients 10050 maxclients-reserved 50}} {
    # The scenario of the feature: 10,000 customers and 50 internal clients.
    # Not run with TLS (10,000 handshakes are slow, and the rejection error is
    # not received). The server raises its own file descriptor limit, but this
    # test client needs a descriptor per connection too, and keeps the limit it
    # was started with.
    set nofile [exec sh -c "ulimit -n"]
    if {!$::tls && [lindex [r config get maxclients] 1] == 10050 &&
        ($nofile eq "unlimited" || $nofile >= 10300)} {
        test {maxclients-reserved: 10000 normal clients and 50 priority clients} {
            set iport [find_available_port $::baseport $::portcount]
            r config set internal-port $iport

            # The test client is one of the 10000 normal clients.
            set normal {}
            catch {
                for {set c 0} {$c < 10100} {incr c} {
                    set rd [redis_deferring_client]
                    lappend normal $rd
                    $rd ping
                    $rd read
                }
            } e
            assert_match {*ERR max number of user clients reached*} $e
            # redis_deferring_client reads the reply of SELECT itself, so the
            # rejected client is not in the list.
            assert_equal 9999 [llength $normal]

            set priority {}
            catch {
                for {set c 0} {$c < 100} {incr c} {
                    set rd [redis [srv 0 host] $iport 1 0]
                    lappend priority $rd
                    $rd ping
                    $rd read
                }
            } e
            assert_match {*ERR max number of clients reached*} $e
            # The rejected client is the last one in the list.
            assert_equal 50 [expr {[llength $priority] - 1}]
            assert_equal 50 [s connected_priority_clients]
            assert_equal 1 [s rejected_user_connections]

            foreach rd [concat $normal $priority] {catch {$rd close}}
            r config set internal-port 0
        }
    }
}
