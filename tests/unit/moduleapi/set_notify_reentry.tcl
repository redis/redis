# Set commands must be safe against a synchronous keyspace notification callback
# that runs commands on the notified key (a module can do this with RM_Call).
# The set must be in a consistent state when the notification is generated: in
# particular it must not be visible as an empty set, and the command must not use
# the set after the notification, since the callback can change or delete it.

set testmodule [file normalize tests/modules/set_notify_reentry.so]

start_server {tags {"modules external:skip"}} {
    r module load $testmodule

    # Creates a set with the given members and the requested encoding.
    proc create_set {key enc members} {
        r del $key
        switch $enc {
            intset { r config set set-max-listpack-entries 128 }
            listpack { r config set set-max-listpack-entries 128 }
            hashtable { r config set set-max-listpack-entries 1 }
        }
        r sadd $key {*}$members
        # A hashtable set can be left with a single member. Make it so by
        # creating it bigger and removing the rest.
        assert_encoding $enc $key
    }

    foreach enc {intset listpack hashtable} {
        set one [expr {$enc eq "intset" ? 1 : "a"}]
        set two [expr {$enc eq "intset" ? {1 2} : {a b}}]

        foreach nested {
            {SPOP} {SPOP 10} {SRANDMEMBER} {SRANDMEMBER 1} {SRANDMEMBER 5}
            {SRANDMEMBER -3} {SCARD} {SMOVE other x}
        } {
            test "SPOP of the last member, nested '$nested' on spop ($enc)" {
                if {$enc eq "hashtable"} {
                    create_set k $enc {a b}
                    r srem k b
                } else {
                    create_set k $enc $one
                }
                r setreentry.arm spop {*}$nested
                assert_equal $one [r spop k]
                assert_equal 1 [r setreentry.count]
                assert_equal 0 [r exists k]
                assert_equal PONG [r ping]
                r setreentry.arm
            }

            test "SPOP COUNT of the whole set, nested '$nested' on spop ($enc)" {
                create_set k $enc $two
                r setreentry.arm spop {*}$nested
                assert_equal $two [lsort [r spop k 10]]
                assert_equal 1 [r setreentry.count]
                assert_equal 0 [r exists k]
                assert_equal PONG [r ping]
                r setreentry.arm
            }

            test "SMOVE of the last member, nested '$nested' on srem ($enc)" {
                if {$enc eq "hashtable"} {
                    create_set src $enc {a b}
                    r srem src b
                } else {
                    create_set src $enc $one
                }
                r del dst other
                # The nested command sees the source set already deleted, and
                # the destination set with the moved member.
                r setreentry.arm srem {*}$nested
                assert_equal 1 [r smove src dst $one]
                assert_equal 1 [r setreentry.count]
                assert_equal 0 [r exists src]
                assert_equal $one [r smembers dst]
                assert_equal PONG [r ping]
                r setreentry.arm
            }
        }

        test "SPOP, the nested SPOP pops the last member of the set ($enc)" {
            create_set k $enc $two
            r setreentry.arm spop SPOP
            set popped [r spop k]
            set nested_popped [r setreentry.last]
            assert_equal $two [lsort [list $popped $nested_popped]]
            assert_equal 0 [r exists k]
            assert_equal PONG [r ping]
            r setreentry.arm
        }

        test "SPOP COUNT, the nested SPOP pops the rest of the set ($enc)" {
            foreach count {3 9} {
                r del k
                r config set set-max-listpack-entries [expr {$enc eq "hashtable" ? 1 : 128}]
                if {$enc eq "intset"} {
                    r sadd k 1 2 3 4 5 6 7 8 9 10
                } else {
                    r sadd k a b c d e f g h i j
                }
                assert_encoding $enc k
                r setreentry.arm spop SPOP 100
                set popped [r spop k $count]
                assert_equal $count [llength $popped]
                # The nested SPOP runs after the outer command is done.
                assert_equal [expr {10 - $count}] [llength [r setreentry.last]]
                assert_equal 0 [r exists k]
                assert_equal PONG [r ping]
                r setreentry.arm
            }
        }
    }

    test {SMOVE, the nested DEL of the destination on sadd} {
        create_set src listpack a
        create_set dst listpack b
        r setreentry.arm sadd DEL
        assert_equal 1 [r smove src dst a]
        assert_equal 1 [r setreentry.last]
        assert_equal 0 [r exists src]
        assert_equal 0 [r exists dst]
        assert_equal PONG [r ping]
        r setreentry.arm
    }

    test {SMOVE, the nested SADD recreates the source set on srem} {
        create_set src listpack a
        r del dst
        r setreentry.arm srem SADD x
        assert_equal 1 [r smove src dst a]
        assert_equal x [r smembers src]
        assert_equal a [r smembers dst]
        assert_equal PONG [r ping]
        r setreentry.arm
    }

    test {Keyspace notifications of SPOP and SMOVE are generated in order} {
        r flushall
        r config set notify-keyspace-events KEA
        set rd [redis_deferring_client]
        $rd psubscribe __keyevent@*
        $rd read

        proc read_events {rd n} {
            set events {}
            for {set i 0} {$i < $n} {incr i} {
                set msg [$rd read]
                lappend events "[lindex [split [lindex $msg 2] :] end] [lindex $msg 3]"
            }
            return $events
        }

        create_set k listpack a
        assert_equal {{sadd k}} [read_events $rd 1]
        r spop k
        assert_equal {{spop k} {del k}} [read_events $rd 2]

        create_set src listpack a
        assert_equal {{sadd src}} [read_events $rd 1]
        r smove src dst a
        assert_equal {{srem src} {del src} {sadd dst}} [read_events $rd 3]

        $rd close
        r config set notify-keyspace-events ""
    }
}

start_server {tags {"modules external:skip needs:repl needs:debug"} overrides {appendonly yes}} {
    r module load $testmodule

    foreach {lazyfree deletion} {no del yes unlink} {
        test "SPOP COUNT propagates $deletion before a callback recreates the key" {
            r config set lazyfree-lazy-server-del $lazyfree
            set key "set:$deletion"
            set repl [attach_to_replication_stream]
            r sadd $key a
            r setreentry.arm spop sadd x
            assert_equal a [r spop $key 10]
            assert_equal 1 [r setreentry.count]
            r setreentry.arm
            assert_equal x [r smembers $key]

            assert_replication_stream $repl [list \
                {select *} [list sadd $key a] \
                multi [list $deletion $key] [list sadd $key x] exec]
            close_replication_stream $repl

            r debug loadaof
            assert_equal x [r smembers $key]
        }
    }

    test "SPOP propagates SREM before a callback adds the member back" {
        r del k
        set repl [attach_to_replication_stream]
        r sadd k a
        r setreentry.arm spop sadd a
        assert_equal a [r spop k]
        assert_equal 1 [r setreentry.count]
        r setreentry.arm
        assert_equal a [r smembers k]

        assert_replication_stream $repl {
            {select *} {sadd k a}
            multi {srem k a} {sadd k a} exec
        }
        close_replication_stream $repl

        r debug loadaof
        assert_equal a [r smembers k]
    }

    test "SMOVE propagates before a callback recreates the source" {
        r del src dst
        set repl [attach_to_replication_stream]
        r sadd src a
        r setreentry.arm srem sadd a
        assert_equal 1 [r smove src dst a]
        assert_equal 1 [r setreentry.count]
        r setreentry.arm
        assert_equal a [r smembers src]
        assert_equal a [r smembers dst]

        assert_replication_stream $repl {
            {select *} {sadd src a}
            multi {smove src dst a} {sadd src a} exec
        }
        close_replication_stream $repl

        r debug loadaof
        assert_equal a [r smembers src]
        assert_equal a [r smembers dst]
    }

    test "SMOVE propagates before a callback deletes the destination" {
        r del src dst
        set repl [attach_to_replication_stream]
        r sadd src a
        r setreentry.arm sadd del
        assert_equal 1 [r smove src dst a]
        assert_equal 1 [r setreentry.count]
        r setreentry.arm
        assert_equal 0 [r exists src dst]

        assert_replication_stream $repl {
            {select *} {sadd src a}
            multi {smove src dst a} {del dst} exec
        }
        close_replication_stream $repl

        r debug loadaof
        assert_equal 0 [r exists src dst]
    }
}
