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
