start_server {tags {"protocol network"}} {
    test "Handle an empty query" {
        reconnect
        r write "\r\n"
        r flush
        assert_equal "PONG" [r ping]
    }

    test "Negative multibulk length" {
        reconnect
        r write "*-10\r\n"
        r flush
        assert_equal PONG [r ping]
    }

    test "Out of range multibulk length" {
        reconnect
        r write "*3000000000\r\n"
        r flush
        assert_error "*invalid multibulk length*" {r read}
    }

    test "Wrong multibulk payload header" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\nfooz\r\n"
        r flush
        assert_error "*expected '$', got 'f'*" {r read}
    }

    test "Negative multibulk payload length" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n\$-10\r\n"
        r flush
        assert_error "*invalid bulk length*" {r read}
    }

    test "Out of range multibulk payload length" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n\$2000000000\r\n"
        r flush
        assert_error "*invalid bulk length*" {r read}
    }

    test "Non-number multibulk payload length" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n\$blabla\r\n"
        r flush
        assert_error "*invalid bulk length*" {r read}
    }

    test "Multi bulk request not followed by bulk arguments" {
        reconnect
        r write "*1\r\nfoo\r\n"
        r flush
        assert_error "*expected '$', got 'f'*" {r read}
    }

    # A length line of 1..18 digits without a leading zero is read by a fast
    # path, any other one by the generic code: the two must report the same.
    test "Length lines outside the fast path are rejected as before" {
        foreach {input err} [list \
            "*-0\r\n"                                 "*invalid multibulk length*" \
            "*\r\n"                                   "*invalid multibulk length*" \
            "*+1\r\n"                                 "*invalid multibulk length*" \
            "*01\r\n"                                 "*invalid multibulk length*" \
            "*1x\r\n"                                 "*invalid multibulk length*" \
            "*100000000000000000\r\n"                 "*invalid multibulk length*" \
            "*1000000000000000000\r\n"                "*invalid multibulk length*" \
            "*1\r\n\$-0\r\n"                          "*invalid bulk length*" \
            "*1\r\n\$\r\n"                            "*invalid bulk length*" \
            "*1\r\n\$+4\r\n"                          "*invalid bulk length*" \
            "*1\r\n\$04\r\n"                          "*invalid bulk length*" \
            "*1\r\n\$4x\r\n"                          "*invalid bulk length*" \
            "*1\r\n\$100000000000000000\r\n"          "*invalid bulk length*" \
            "*1\r\n\$1000000000000000000\r\n"         "*invalid bulk length*" \
        ] {
            reconnect
            r write $input
            r flush
            assert_error $err {r read}
        }
    }

    test "Empty multibulk and length lines split before their LF" {
        reconnect
        r write "*0\r\n"
        r flush
        assert_equal PONG [r ping]
        # The fast path needs the byte after the CR: without it the line waits
        # for the next read.
        foreach {first rest} [list "*1\r" "\n\$4\r\nPING\r\n" \
                                   "*1\r\n\$4\r" "\nPING\r\n"] {
            r write $first
            r flush
            after 100
            r write $rest
            r flush
            assert_equal PONG [r read]
        }
    }

    # The parser keeps a partially parsed command around between reads. A
    # protocol error detected on a later read used to be recorded on that
    # carried over command but never reported, leaving the client hanging
    # while its query buffer kept growing. Send the header and the offending
    # part in two separate writes so they land in two different reads.
    test "Protocol error is reported when the command is split across reads" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n"
        r flush
        after 100
        r write "fooz\r\n"
        r flush
        assert_error "*expected '$', got 'f'*" {r read}
    }

    test "Invalid bulk length is reported when the command is split across reads" {
        reconnect
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\n"
        r flush
        after 100
        r write "\$blabla\r\n"
        r flush
        assert_error "*invalid bulk length*" {r read}
    }

    # PROTO_INLINE_MAX_SIZE is 64k. A bulk count string longer than that has to
    # be rejected instead of being buffered up to the query buffer limit. The
    # header necessarily spans several reads, so this only works once an error
    # found on a later read is actually reported.
    test "Too big bulk count string" {
        reconnect
        r write "*1\r\n\$"
        r flush
        r write [string repeat 1 [expr {64*1024+16}]]
        r flush
        assert_error "*too big bulk count string*" {r read}
    }

    test "Too big multibulk count string" {
        reconnect
        r write "*"
        r flush
        r write [string repeat 1 [expr {64*1024+16}]]
        r flush
        assert_error "*too big mbulk count string*" {r read}
    }

    test "Too big inline request" {
        reconnect
        r write [string repeat A [expr {64*1024+16}]]
        r flush
        assert_error "*too big inline request*" {r read}
    }

    test "Generic wrong number of args" {
        reconnect
        assert_error "*wrong*arguments*ping*" {r ping x y z}
    }

    test "Unbalanced number of quotes" {
        reconnect
        r write "set \"\"\"test-key\"\"\" test-value\r\n"
        r write "ping\r\n"
        r flush
        assert_error "*unbalanced*" {r read}
    }

    set c 0
    foreach seq [list "\x00" "*\x00" "$\x00"] {
        incr c
        test "Protocol desync regression test #$c" {
            if {$::tls} {
                set s [::tls::socket [srv 0 host] [srv 0 port]]
            } else {
                set s [socket [srv 0 host] [srv 0 port]]
            }
            puts -nonewline $s $seq
            set payload [string repeat A 1024]"\n"
            set test_start [clock seconds]
            set test_time_limit 30
            while 1 {
                if {[catch {
                    puts -nonewline $s payload
                    flush $s
                    incr payload_size [string length $payload]
                }]} {
                    set retval [gets $s]
                    close $s
                    break
                } else {
                    set elapsed [expr {[clock seconds]-$test_start}]
                    if {$elapsed > $test_time_limit} {
                        close $s
                        error "assertion:Redis did not closed connection after protocol desync"
                    }
                }
            }
            set retval
        } {*Protocol error*}
    }
    unset c

    # recover the broken connection
    reconnect
    r ping

    # raw RESP response tests
    r readraw 1

    set nullres {*-1}
    if {$::force_resp3} {
        set nullres {_}
    }

    test "raw protocol response" {
        r srandmember nonexisting_key
    } "$nullres"

    r deferred 1

    test "raw protocol response - deferred" {
        r srandmember nonexisting_key
        r read
    } "$nullres"

    test "raw protocol response - multiline" {
        r sadd ss a
        assert_equal [r read] {:1}
        r srandmember ss 100
        assert_equal [r read] {*1}
        assert_equal [r read] {$1}
        assert_equal [r read] {a}
    }

    test "bulk reply protocol" {
        # value=2 (int encoding)
        r set crlf 2
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 7] "\$1\r\n2\r\n"

        # value=2147483647 (int encoding)
        r set crlf 2147483647
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 17] "\$10\r\n2147483647\r\n"

        # value=-2147483648 (int encoding)
        r set crlf -2147483648
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 18] "\$11\r\n-2147483648\r\n"

        # value=-9223372036854775809 (embstr encoding)
        r set crlf -9223372036854775809
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 27] "\$20\r\n-9223372036854775809\r\n"

        # value=9223372036854775808 (embstr encoding)
        r set crlf 9223372036854775808
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 26] "\$19\r\n9223372036854775808\r\n"

        # normal sds (embstr encoding)
        r set crlf aaaaaaaaaaaaaaaa
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 23] "\$16\r\naaaaaaaaaaaaaaaa\r\n"

        # normal sds (raw string encoding) with 45 'a'
        set rawstr [string repeat "a" 45]
        r set crlf $rawstr
        assert_equal [r rawread 5] "+OK\r\n"
        r get crlf
        assert_equal [r rawread 52] "\$45\r\n$rawstr\r\n"

        r del crlf
        assert_equal [r rawread 4] ":1\r\n"
    }

    # restore connection settings
    r readraw 0
    r deferred 0

    # check the connection still works
    assert_equal [r ping] {PONG}

    test {RESP3 attributes} {
        r hello 3
        assert_equal {Some real reply following the attribute} [r debug protocol attrib]
        assert_equal {key-popularity {key:123 90}} [r attributes]

        # make sure attributes are not kept from previous command
        r ping
        assert_error {*attributes* no such element in array} {r attributes}

        # restore state
        r hello 2
        set _ ""
    } {} {needs:debug resp3}

    test {RESP3 attributes readraw} {
        r hello 3
        r readraw 1
        r deferred 1

        r debug protocol attrib
        assert_equal [r read] {|1}
        assert_equal [r read] {$14}
        assert_equal [r read] {key-popularity}
        assert_equal [r read] {*2}
        assert_equal [r read] {$7}
        assert_equal [r read] {key:123}
        assert_equal [r read] {:90}
        assert_equal [r read] {$39}
        assert_equal [r read] {Some real reply following the attribute}

        # restore state
        r readraw 0
        r deferred 0
        r hello 2
        set _ {}
    } {} {needs:debug resp3}

    test {RESP3 attributes on RESP2} {
        r hello 2
        set res [r debug protocol attrib]
        set _ $res
    } {Some real reply following the attribute} {needs:debug}

    test "test big number parsing" {
        r hello 3
        r debug protocol bignum
    } {1234567999999999999999999999999999999} {needs:debug resp3}

    test "test bool parsing" {
        r hello 3
        assert_equal [r debug protocol true] 1
        assert_equal [r debug protocol false] 0
        r hello 2
        assert_equal [r debug protocol true] 1
        assert_equal [r debug protocol false] 0
        set _ {}
    } {} {needs:debug resp3}

    test "test verbatim str parsing" {
        r hello 3
        r debug protocol verbatim
    } "This is a verbatim\nstring" {needs:debug resp3}

    test "test large number of args" {
        r flushdb
        set args [split [string trim [string repeat "k v " 10000]]]
        lappend args "{k}2" v2
        r mset {*}$args
        assert_equal [r get "{k}2"] v2
    }
    
    test "test argument rewriting - issue 9598" {
        # INCRBYFLOAT uses argument rewriting for correct float value propagation.
        # We use it to make sure argument rewriting works properly. It's important 
        # this test is run under valgrind to verify there are no memory leaks in 
        # arg buffer handling.
        r flushdb

        # Test normal argument handling
        r set k 0
        assert_equal [r incrbyfloat k 1.0] 1
        
        # Test argument handing in multi-state buffers
        r multi
        r incrbyfloat k 1.0
        assert_equal [r exec] 2
    }

}

start_server {tags {"regression"}} {
    test "Regression for a crash with blocking ops and pipelining" {
        set rd [redis_deferring_client]
        set fd [r channel]
        set proto "*3\r\n\$5\r\nBLPOP\r\n\$6\r\nnolist\r\n\$1\r\n0\r\n"
        puts -nonewline $fd $proto$proto
        flush $fd
        set res {}

        $rd rpush nolist a
        $rd read
        $rd rpush nolist a
        $rd read
        $rd close
    }
}

start_server {tags {"regression"}} {
    test "Regression for a crash with cron release of client arguments" {
        r write "*3\r\n"
        r flush
        after 3000 ;# wait for c->argv to be released due to timeout
        r write "\$3\r\nSET\r\n\$3\r\nkey\r\n\$1\r\n0\r\n"
        r flush
        r read
    } {OK}
}

start_server {tags {"protocol network"}} {
    # Pooled pending commands keep their unshared EMBSTR arguments and the next
    # command parsed into them overwrites those objects in place.
    set orig_lookahead [lindex [r config get lookahead] 1]
    foreach lookahead {16 256 1} {
        test "Pipelined arguments of changing sizes are parsed correctly (lookahead $lookahead)" {
            r config set lookahead $lookahead
            # Sizes cross the EMBSTR allocation classes and the EMBSTR limit.
            set sizes {0 1 12 13 28 29 44 45 60 3 44 0 20}
            set proto ""
            set expected {}
            for {set i 0} {$i < 300} {incr i} {
                set len [lindex $sizes [expr {$i % [llength $sizes]}]]
                set val [string repeat [format %c [expr {97 + $i % 26}]] $len]
                set key "key:[expr {$i % 7}]:[string repeat x [expr {$i % 40}]]"
                append proto [formatCommand set $key $val]
                append proto [formatCommand get $key]
                append proto [formatCommand echo $val]
                lappend expected OK $val $val
                if {$i % 10 == 0} {
                    append proto "PING\r\n"
                    lappend expected PONG
                }
            }
            r write $proto
            r flush
            set got {}
            foreach _ $expected {lappend got [r read]}
            assert_equal $expected $got
        }
    }
    r config set lookahead $orig_lookahead

    test "Arguments retained by a command are not overwritten by later commands" {
        set rd [redis_deferring_client]
        $rd subscribe chan:aaaa chan:bbbb
        $rd read
        $rd read
        r client setname name:cccc
        # Arguments of the same length would be written over the retained ones
        # if they had been recycled.
        for {set i 0} {$i < 20} {incr i} {
            r set name:dddd name:eeee
            r echo zzzz:zzzz
        }
        assert_equal name:cccc [r client getname]
        assert_equal {chan:aaaa chan:bbbb} [lsort [r pubsub channels chan:*]]
        r publish chan:aaaa hello
        assert_equal {message chan:aaaa hello} [$rd read]
        $rd close
    }

    test "Wide pipelined commands are parsed correctly and keep what they retain" {
        # Commands with 64 arguments or more are pooled too, with their
        # arguments recycled. 600 keys is past the size of a pooled argv array.
        foreach nkeys {40 70 200 600} {
            set proto ""
            set expected {}
            for {set i 0} {$i < 12} {incr i} {
                set kv {}
                set keys {}
                set vals {}
                for {set j 0} {$j < $nkeys} {incr j} {
                    # The same lengths in every round, with different bytes.
                    # The hash tag keeps the keys in one slot (--cluster-mode).
                    set val [format "%04d:%04d" $i $j]
                    lappend kv "{wide}:$j" $val
                    lappend keys "{wide}:$j"
                    lappend vals $val
                }
                append proto [formatCommand mset {*}$kv]
                append proto [formatCommand exists {*}$keys]
                append proto [formatCommand mget {*}$keys]
                lappend expected OK $nkeys $vals
            }
            r write $proto
            r flush
            set got {}
            foreach _ $expected {lappend got [r read]}
            assert_equal $expected $got
        }
    }

    test "Command split inside its multibulk and bulk length lines" {
        set id [r client id]
        set other [redis_client]
        r write "*"
        r flush
        # The server has read the "*" alone and waits for the rest of the line.
        wait_for_condition 50 10 {
            [string match "*qbuf=1 *argv-mem=0 *" [$other client list id $id]]
        } else {
            fail "the start of the command was not read alone: [$other client list id $id]"
        }
        r write "3\r\n\$3\r\nSET\r\n\$3\r\nkey\r\n\$"
        r flush
        # SET and key are parsed, and the "$" of the value waits for its length.
        wait_for_condition 50 10 {
            [string match "*qbuf=1 *argv-mem=6 *" [$other client list id $id]]
        } else {
            fail "the command was not parsed up to the \"\$\": [$other client list id $id]"
        }
        r write "5\r\nvalue\r\n"
        r flush
        assert_equal OK [r read]
        assert_equal value [r get key]
        $other close
    }

    test "An incomplete command does not hold the recycled arguments of a pooled command" {
        # MGET returns its pending command to the pool with 1000 recycled
        # arguments. A client that sends only the start of a command takes it
        # from the pool and holds it until the rest arrives, and nothing of that
        # counts in its memory usage.
        set keys {}
        # 40-byte keys, with a hash tag that keeps them in one slot (--cluster-mode).
        for {set i 0} {$i < 1000} {incr i} {lappend keys [format "{k}:%036d" $i]}
        set clients {}
        set before [s used_memory]
        for {set i 0} {$i < 20} {incr i} {
            r mget {*}$keys
            if {$::tls} {
                set fd [::tls::socket [srv 0 host] [srv 0 port]]
            } else {
                set fd [socket [srv 0 host] [srv 0 port]]
            }
            fconfigure $fd -translation binary
            puts -nonewline $fd "*1\r\n\$4\r\n"
            flush $fd
            lappend clients $fd
            wait_for_condition 50 10 {
                [s connected_clients] == [expr {$i + 2}]
            } else {
                fail "client $i did not connect"
            }
        }
        set delta [expr {[s used_memory] - $before}]
        foreach fd $clients {close $fd}
        # A stalled client costs about 15KB (client struct, query buffer).
        # Holding 1000 recycled 40-byte arguments and their argv array adds 55KB+.
        assert_lessthan $delta [expr {20 * 30000}]
    }

    test "A protocol error in a command parsed into recycled arguments" {
        # MSET returns its pending command to the pool with its name and keys
        # as recycled arguments. The next command is parsed into it and fails
        # after two arguments, with the other recycled ones still in it.
        reconnect
        set kv {}
        for {set j 0} {$j < 30} {incr j} {lappend kv "{err}:$j" [format %08d $j]}
        assert_equal OK [r mset {*}$kv]
        r write "*3\r\n\$3\r\nSET\r\n\$1\r\nx\r\nfooz\r\n"
        r flush
        assert_error "*expected '$', got 'f'*" {r read}
        reconnect
        assert_equal PONG [r ping]
        assert_equal 00000029 [r get "{err}:29"]
    }

    test "A big argument read whole replaces a recycled argument" {
        # While BLPOP blocks, the SET sent after it is read whole into the query
        # buffer. Once BLPOP is served, SET is parsed into a pooled pending
        # command that holds recycled arguments. Its value fills the rest of the
        # query buffer, so it becomes the argument without a copy, in the place
        # of a recycled object.
        set rd [redis_deferring_client]
        $rd client id
        set id [$rd read]
        set big [string repeat x 65536]
        $rd blpop "{big}:list" 0
        wait_for_blocked_clients_count 1
        $rd set "{big}:key" $big
        wait_for_condition 100 10 {
            [regexp {qbuf=([0-9]+)} [r client list id $id] -> qbuf] && $qbuf > 65536
        } else {
            fail "SET was not read whole: [r client list id $id]"
        }
        r lpush "{big}:list" a
        assert_equal [list "{big}:list" a] [$rd read]
        assert_equal OK [$rd read]
        assert_equal $big [r get "{big}:key"]
        $rd close
    }
}

start_server {tags {"protocol network" "external:skip"}} {
    test "Pooled pending commands left idle free their recycled arguments" {
        # Pending commands are pooled only without I/O threads.
        if {[lindex [r config get io-threads] 1] == 1} {
            # The 16 MGETs wait whole in the query buffer while BLPOP blocks.
            # Once it is served, lookahead 64 parses them in one round, so 16
            # pending commands go back to the pool, each holding 63 recycled
            # arguments. While this client then sends one command at a time,
            # only the top of the pool is used and the rest stays idle.
            set orig_lookahead [lindex [r config get lookahead] 1]
            r config set lookahead 64
            set keys {}
            # 40-byte keys, with a hash tag that keeps them in one slot (--cluster-mode).
            for {set i 0} {$i < 62} {incr i} {lappend keys [format "{k}:%036d" $i]}
            set proto ""
            for {set i 0} {$i < 16} {incr i} {append proto [formatCommand mget {*}$keys]}
            set rd [redis_deferring_client]
            $rd client id
            set id [$rd read]
            $rd blpop "{k}:list" 0
            wait_for_blocked_clients_count 1
            $rd write $proto
            $rd flush
            wait_for_condition 100 10 {
                [regexp {qbuf=([0-9]+)} [r client list id $id] -> qbuf] &&
                $qbuf == [string length $proto]
            } else {
                fail "the MGETs were not read whole: [r client list id $id]"
            }
            r lpush "{k}:list" x
            assert_equal [list "{k}:list" x] [$rd read]
            for {set i 0} {$i < 16} {incr i} {$rd read}
            $rd close
            r config set lookahead $orig_lookahead
            wait_for_condition 50 10 {
                [s connected_clients] == 1
            } else {
                fail "the pipelining client was not freed"
            }
            # The 15 idle commands hold 930 recycled 40-byte arguments (64-byte
            # allocations): about 60KB. More commands would grow the pool past
            # PENDING_COMMAND_POOL_SIZE, and shrinking it would free them anyway.
            set before [s used_memory]
            wait_for_condition 100 100 {
                [s used_memory] < $before - 40000
            } else {
                fail "idle pooled commands kept their arguments: used_memory [s used_memory], was $before"
            }
        }
    }
}
