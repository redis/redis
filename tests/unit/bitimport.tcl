# BITIMPORT / BITEXPORT: interchange of bitmaps in the RoaringFormatSpec
# portable layouts (https://github.com/RoaringBitmap/RoaringFormatSpec).

# Build a 32-bit portable payload holding 'values' (bit offsets below 2^32) in
# array containers only, the layout CRoaring itself writes for such data:
# the no-run cookie, the container count, one (key, cardinality - 1) pair per
# container, one data offset per container, then the sorted 16-bit lows.
proc roaring32_payload {values} {
    set groups [dict create]
    foreach v [lsort -integer -unique $values] {
        dict lappend groups [expr {$v >> 16}] [expr {$v & 0xffff}]
    }
    set n [dict size $groups]
    set header [binary format ii 12346 $n]
    set offsets {}
    set data {}
    set pos [expr {8 + 8 * $n}]
    foreach key [lsort -integer [dict keys $groups]] {
        set lows [dict get $groups $key]
        append header [binary format ss $key [expr {[llength $lows] - 1}]]
        append offsets [binary format i $pos]
        foreach low $lows { append data [binary format s $low] }
        incr pos [expr {2 * [llength $lows]}]
    }
    return "$header$offsets$data"
}

# Build a 64-bit portable payload: the bucket count, then for each distinct
# high 32 bits that key followed by a 32-bit payload of the low 32 bits.
proc roaring64_payload {values} {
    set buckets [dict create]
    foreach v [lsort -integer -unique $values] {
        dict lappend buckets [expr {$v >> 32}] [expr {$v & 0xffffffff}]
    }
    set out [binary format w [dict size $buckets]]
    foreach high [lsort -integer [dict keys $buckets]] {
        append out [binary format i $high]
        append out [roaring32_payload [dict get $buckets $high]]
    }
    return $out
}

proc bitimport_logical_len {key} {
    string length [r debug bitmap-raw $key]
}

start_server {tags {"bitmap" "bitmap-roaring" "needs:debug" "cluster:skip"}} {
    test {BITIMPORT reads both portable layouts} {
        r del bi:32 bi:64
        set bits {1 5 65537}
        assert_equal OK [r bitimport bi:32 [roaring32_payload $bits] FORMAT ROARING32]
        assert_equal OK [r bitimport bi:64 [roaring64_payload $bits]]
        foreach key {bi:32 bi:64} {
            assert_equal bitmap [r type $key]
            assert_equal $bits [r bitrangeintarray $key 0 -1]
            # The bitmap ends with the byte holding its highest bit.
            assert_equal [expr {65537 / 8 + 1}] [bitimport_logical_len $key]
        }
        assert_equal [r debug digest-value bi:32] [r debug digest-value bi:64]
    }

    test {BITEXPORT writes the same bytes as the reference layouts} {
        set bits {1 5 65537 1000000}
        r del bi:ref
        r bitimport bi:ref [roaring64_payload $bits] FORMAT roaring64
        assert_equal [roaring64_payload $bits] [r bitexport bi:ref]
        assert_equal [roaring64_payload $bits] [r bitexport bi:ref FORMAT ROARING64]
        assert_equal [roaring32_payload $bits] [r bitexport bi:ref FORMAT ROARING32]
        # An empty range still is a valid, empty payload.
        assert_equal [roaring64_payload {}] [r bitexport bi:ref RANGE 6 65536]
        assert_equal [roaring32_payload {}] [r bitexport bi:ref RANGE 7 2 FORMAT ROARING32]
    }

    test {BITIMPORT ORs into a native bitmap and keeps its TTL and length} {
        r del bi:merge
        r bitimport bi:merge [roaring64_payload {0 100 200000}]
        r pexpire bi:merge 600000
        set expire [r pexpiretime bi:merge]
        set len [bitimport_logical_len bi:merge]

        # Bits already set are kept, new ones are added.
        assert_equal OK [r bitimport bi:merge [roaring64_payload {100 7 65536}]]
        assert_equal {0 7 100 65536 200000} [r bitrangeintarray bi:merge 0 -1 BIT]
        # A payload below the end never shrinks the value.
        assert_equal $len [bitimport_logical_len bi:merge]
        assert_equal $expire [r pexpiretime bi:merge]

        # A higher bit extends the value.
        assert_equal OK [r bitimport bi:merge [roaring32_payload {300001}] FORMAT ROARING32]
        assert_equal [expr {300001 / 8 + 1}] [bitimport_logical_len bi:merge]
        assert_equal $expire [r pexpiretime bi:merge]

        # Importing bits already set changes nothing.
        set digest [r debug digest-value bi:merge]
        assert_equal OK [r bitimport bi:merge [roaring64_payload {0 7}]]
        assert_equal OK [r bitimport bi:merge [roaring64_payload {}]]
        assert_equal $digest [r debug digest-value bi:merge]
    }

    test {BITIMPORT and BITEXPORT reject string keys} {
        r del bi:str bi:strbits bi:int
        r set bi:str [binary format H* ff00]
        r pexpire bi:str 600000
        set expire [r pexpiretime bi:str]
        r setbit bi:strbits 70000 1
        r set bi:int 1
        foreach mode {no yes} {
            r config set bitmap-default-roaring $mode
            foreach key {bi:str bi:strbits bi:int} {
                set digest [r debug digest-value $key]
                assert_error {*WRONGTYPE*} {r bitimport $key [roaring64_payload {3 9}]}
                assert_error {*WRONGTYPE*} {r bitimport $key [roaring64_payload {}]}
                assert_error {*WRONGTYPE*} {r bitexport $key}
                assert_error {*WRONGTYPE*} {r bitexport $key RANGE 0 7 FORMAT ROARING32}
                assert_equal string [r type $key]
                assert_equal $digest [r debug digest-value $key]
            }
        }
        r config set bitmap-default-roaring no
        assert_equal $expire [r pexpiretime bi:str]

        # Converted to a native bitmap, the same value is accepted.
        convert_string_bitmap_to_roaring r bi:str
        assert_equal OK [r bitimport bi:str [roaring64_payload {3 9}]]
        assert_equal {0 1 2 3 4 5 6 7 9} [r bitrangeintarray bi:str 0 -1]
        assert_equal $expire [r pexpiretime bi:str]
    }

    test {BITIMPORT is independent of bitmap-default-roaring} {
        foreach mode {no yes} {
            r config set bitmap-default-roaring $mode
            r del bi:cfg
            assert_equal OK [r bitimport bi:cfg [roaring64_payload {42}]]
            assert_equal bitmap [r type bi:cfg]
        }
        r config set bitmap-default-roaring no
    }

    test {BITIMPORT with an empty payload does not create the key} {
        r del bi:empty
        assert_equal OK [r bitimport bi:empty [roaring64_payload {}]]
        assert_equal OK [r bitimport bi:empty [roaring32_payload {}] FORMAT ROARING32]
        assert_equal 0 [r exists bi:empty]
    }

    test {BITIMPORT rejects malformed payloads without touching the key} {
        r del bi:bad
        r bitimport bi:bad [roaring64_payload {1 2 3}]
        set digest [r debug digest-value bi:bad]
        set good [roaring64_payload {70000}]
        set good32 [roaring32_payload {70000}]

        foreach {payload format} [list \
            {} ROARING64 \
            garbage ROARING64 \
            [string range $good 0 end-1] ROARING64 \
            "${good}x" ROARING64 \
            $good32 ROARING64 \
            [string range $good32 0 end-1] ROARING32 \
            "${good32}x" ROARING32 \
            $good ROARING32 \
        ] {
            assert_error "*not a valid $format portable bitmap*" {
                r bitimport bi:bad $payload FORMAT $format
            }
        }
        # Array values must be strictly increasing.
        set unsorted [binary format iississs 12346 1 0 2 16 5 3 4]
        assert_error {*not a valid ROARING32*} {
            r bitimport bi:bad $unsorted FORMAT ROARING32
        }
        assert_equal $digest [r debug digest-value bi:bad]
        assert_equal {1 2 3} [r bitrangeintarray bi:bad 0 -1]
    }

    test {BITIMPORT and BITEXPORT argument and type errors} {
        r del bi:args bi:list
        r rpush bi:list a
        assert_error {*wrong number of arguments*} {r bitimport bi:args}
        assert_error {*wrong number of arguments*} {r bitexport}
        assert_error {*syntax error*} {r bitimport bi:args [roaring64_payload {1}] FORMAT}
        assert_error {*syntax error*} {r bitimport bi:args [roaring64_payload {1}] FORMAT ROARING16}
        assert_error {*syntax error*} {r bitimport bi:args [roaring64_payload {1}] REPLACE}
        assert_error {*syntax error*} {r bitexport bi:args RANGE 1}
        assert_error {*syntax error*} {r bitexport bi:args FORMAT}
        assert_error {*not an integer*} {r bitexport bi:args RANGE a 1}
        assert_error {*non-negative*} {r bitexport bi:args RANGE -1 1}
        assert_equal 0 [r exists bi:args]

        assert_error {*WRONGTYPE*} {r bitimport bi:list [roaring64_payload {1}]}
        assert_error {*WRONGTYPE*} {r bitexport bi:list}
        assert_equal {} [r bitexport bi:args]
        assert_equal {} [r bitexport bi:args RANGE 0 10 FORMAT ROARING32]
    }

    test {BITIMPORT keeps the proto-max-bulk-len offset limit} {
        r del bi:limit
        set oldval [lindex [r config get proto-max-bulk-len] 1]
        r config set proto-max-bulk-len 1048576
        # The last representable bit is accepted, the next one is not.
        assert_equal OK [r bitimport bi:limit [roaring64_payload {8388607}]]
        assert_error {*bit offset is out of range*} {
            r bitimport bi:limit [roaring64_payload {1 8388608}]
        }
        assert_error {*bit offset is out of range*} {
            r bitimport bi:limit [roaring32_payload {8388608}] FORMAT ROARING32
        }
        assert_equal {8388607} [r bitrangeintarray bi:limit 0 -1 BIT]
        r config set proto-max-bulk-len $oldval
    }

    test {BITEXPORT ROARING32 fails only on exported offsets of 2^32 and above} {
        set oldval [config_get_set proto-max-bulk-len [expr {536870912 + 1}]]
        set wide 4294967296
        r del bi:wide
        assert_equal OK [r bitimport bi:wide [roaring64_payload [list 3 4294967295 $wide]]]
        assert_equal [list 3 4294967295 $wide] [r bitrangeintarray bi:wide 0 -1 BIT]
        assert_error {*ROARING32 cannot encode*} {r bitexport bi:wide FORMAT ROARING32}
        assert_error {*ROARING32 cannot encode*} {
            r bitexport bi:wide RANGE 4294967295 $wide FORMAT ROARING32
        }
        assert_equal [roaring32_payload {3 4294967295}] \
            [r bitexport bi:wide RANGE 0 4294967295 FORMAT ROARING32]
        assert_equal [roaring64_payload [list $wide]] [r bitexport bi:wide RANGE $wide $wide]
        # The 32-bit layout cannot express offsets above 2^32 - 1 on import.
        r config set proto-max-bulk-len $oldval
        r del bi:wide
    }

    test {BITEXPORT RANGE trims containers at both ends} {
        r del bi:range
        set bits {}
        for {set i 0} {$i < 300} {incr i} { lappend bits [expr {$i * 977}] }
        r bitimport bi:range [roaring64_payload $bits]
        # A short run, a dense chunk (BITSET) and a long run (RUN).
        r bitfield bi:range SET u32 [expr {5 * 65536}] 4294967295
        for {set i 0} {$i < 5000} {incr i} { r setbit bi:range [expr {7 * 65536 + 2 * $i}] 1 }
        r del bi:range:full
        r setrange bi:range:full [expr {9 * 8192 + 100}] [binary format H* [string repeat ff 400]]
        convert_string_bitmap_to_roaring r bi:range:full
        r bitimport bi:range [r bitexport bi:range:full]
        foreach {start end} [list 0 0 1 976 977 977 976 1954 65535 65536 \
            1000 300000 [expr {5 * 65536 + 3}] [expr {5 * 65536 + 30}] \
            [expr {7 * 65536 + 1}] [expr {7 * 65536 + 9001}] \
            [expr {9 * 65536 + 795}] [expr {9 * 65536 + 805}] \
            [expr {9 * 65536 + 1000}] [expr {9 * 65536 + 1200}] \
            [expr {9 * 65536}] [expr {10 * 65536 - 1}] \
            0 9223372036854775807 9223372036854775807 9223372036854775807] {
            set expected [r bitrangeintarray bi:range $start $end BIT]
            r del bi:range:out
            r bitimport bi:range:out [r bitexport bi:range RANGE $start $end]
            assert_equal $expected [r bitrangeintarray bi:range:out 0 -1 BIT]
            r del bi:range:out
            r bitimport bi:range:out [r bitexport bi:range RANGE $start $end FORMAT ROARING32] FORMAT ROARING32
            assert_equal $expected [r bitrangeintarray bi:range:out 0 -1 BIT]
        }
    }

    test {BITEXPORT and BITIMPORT copy a bitmap in chunks} {
        r del bi:chunk:src bi:chunk:dst
        set bits {}
        for {set i 0} {$i < 2000} {incr i} {
            lappend bits [expr {int(rand() * 4000000)}]
        }
        lappend bits 3999999 ;# Leave no trailing zero byte.
        foreach b $bits { r setbit bi:chunk:src $b 1 }
        convert_string_bitmap_to_roaring r bi:chunk:src

        set step 300000
        for {set start 0} {$start < 4000000} {incr start $step} {
            set payload [r bitexport bi:chunk:src RANGE $start [expr {$start + $step - 1}]]
            r bitimport bi:chunk:dst $payload
        }
        assert_equal [r bitrangeintarray bi:chunk:src 0 -1] \
            [r bitrangeintarray bi:chunk:dst 0 -1]
        assert_equal [r bitcount bi:chunk:src] [r bitcount bi:chunk:dst]
        assert_equal [r debug digest-value bi:chunk:src] [r debug digest-value bi:chunk:dst]
    }

    test {BITIMPORT reuses container slots freed by clearing bits} {
        # Clearing the only bit of a chunk frees its container slot. New
        # chunks then reuse the slot without overwriting later containers.
        r del bi:holes
        r bitimport bi:holes [roaring64_payload {0 65536 131072 196608}]
        r setbit bi:holes 65536 0
        r setbit bi:holes 0 0
        assert_equal OK [r bitimport bi:holes [roaring64_payload {262144 327680 393216 458752}]]
        assert_equal {131072 196608 262144 327680 393216 458752} \
            [r bitrangeintarray bi:holes 0 -1 BIT]
        assert_equal OK [r bitimport bi:holes [roaring64_payload {0 65536}]]
        assert_equal {0 65536 131072 196608 262144 327680 393216 458752} \
            [r bitrangeintarray bi:holes 0 -1 BIT]
        r debug reload
        assert_equal {0 65536 131072 196608 262144 327680 393216 458752} \
            [r bitrangeintarray bi:holes 0 -1 BIT]
    }

    if {[string match {*jemalloc*} [s mem_allocator]]} {
        test {BITIMPORT keeps tracked memory usage equal to a full recount} {
            # bi:mem:a has its allocation size tracked across the merges;
            # bi:mem:b gets the same writes and is only measured at the end,
            # by walking every container. Both must agree.
            r del bi:mem:a bi:mem:b
            set base {}
            for {set c 0} {$c < 6} {incr c} { lappend base [expr {$c * 65536 + 1}] }
            foreach key {bi:mem:a bi:mem:b} {
                assert_equal OK [r bitimport $key [roaring64_payload $base]]
            }
            r memory usage bi:mem:a

            # Two halves of a dense chunk: the second turns its array
            # container into a bitset container.
            set dense1 {}
            set dense2 {}
            for {set i 0} {$i < 3000} {incr i} {
                lappend dense1 [expr {2 * 65536 + 2 * $i}]
                lappend dense2 [expr {2 * 65536 + 2 * $i + 1}]
            }
            set merges [list \
                [list 2 [expr {5 * 65536 + 9}]] \
                $dense1 \
                $dense2 \
                [list 3 [expr {9 * 65536}] [expr {(1 << 31) + 5}]] \
                [list 1 [expr {5 * 65536 + 1}]] \
            ]
            foreach bits $merges {
                foreach key {bi:mem:a bi:mem:b} {
                    assert_equal OK [r bitimport $key [roaring64_payload $bits]]
                }
            }
            assert_equal [r bitexport bi:mem:a] [r bitexport bi:mem:b]
            assert_equal [r memory usage bi:mem:b] [r memory usage bi:mem:a]
        }
    }

    test {BITIMPORT emits keyspace events} {
        r del bi:ev:new bi:ev:str bi:ev:merge
        r set bi:ev:str [binary format H* 80]
        r bitimport bi:ev:merge [roaring64_payload {1}]
        r config set notify-keyspace-events Ecnb
        set rd [redis_deferring_client]
        $rd psubscribe __keyevent@*__:*
        $rd read

        r bitimport bi:ev:new [roaring64_payload {1}]
        catch {r bitimport bi:ev:str [roaring64_payload {9}]} ;# WRONGTYPE: no event
        r bitimport bi:ev:merge [roaring64_payload {1}] ;# no-op: no event
        r bitimport bi:ev:merge [roaring64_payload {2}]
        r bitimport bi:ev:empty [roaring64_payload {}]   ;# no key: no event
        r setbit bi:ev:merge 3 1

        set got {}
        for {set i 0} {$i < 4} {incr i} {
            lassign [$rd read] _ _ channel key
            lappend got [lindex [split $channel :] end] $key
        }
        assert_equal [list new bi:ev:new bitimport bi:ev:new \
                           bitimport bi:ev:merge setbit bi:ev:merge] $got
        $rd close
        r config set notify-keyspace-events {}
    }

    test {BITIMPORT invalidates WATCH only when it writes} {
        r del bi:watch
        r bitimport bi:watch [roaring64_payload {1}]
        r watch bi:watch
        r bitimport bi:watch [roaring64_payload {1}]
        r multi
        r ping
        assert_equal PONG [r exec]

        r watch bi:watch
        r bitimport bi:watch [roaring64_payload {2}]
        r multi
        r ping
        assert_equal {} [r exec]
    }

    test {BITIMPORT and BITEXPORT round-trip random bitmaps} {
        for {set iter 0} {$iter < 20} {incr iter} {
            r del bi:rt bi:rt:copy
            set n [expr {int(rand() * 3000)}]
            set span [expr {int(rand() * 2000000) + 1}]
            for {set i 0} {$i < $n} {incr i} {
                r setbit bi:rt [expr {int(rand() * $span)}] 1
            }
            if {$n == 0} { r setbit bi:rt 0 1 }
            convert_string_bitmap_to_roaring r bi:rt
            foreach format {ROARING64 ROARING32} {
                r del bi:rt:copy
                r bitimport bi:rt:copy [r bitexport bi:rt FORMAT $format] FORMAT $format
                assert_equal [r bitrangeintarray bi:rt 0 -1] [r bitrangeintarray bi:rt:copy 0 -1]
            }
        }
    }
}

start_server {tags {"bitmap" "bitmap-roaring" "needs:debug" "external:skip" "cluster:skip" "logreqres:skip"} overrides {appendonly yes appendfsync always save {} aof-use-rdb-preamble no}} {
    test {BITIMPORT replays from the AOF} {
        r del bi:aof:new bi:aof:ttl bi:aof:merge
        r bitimport bi:aof:new [roaring32_payload {1 70000}] FORMAT ROARING32
        r bitimport bi:aof:ttl [roaring64_payload {0 3}]
        r pexpire bi:aof:ttl 600000
        r bitimport bi:aof:ttl [roaring64_payload {12 100000}]
        r bitimport bi:aof:merge [roaring64_payload {5}]
        r bitimport bi:aof:merge [roaring64_payload {5 6 1000000}]

        set digests {}
        foreach key {bi:aof:new bi:aof:ttl bi:aof:merge} {
            lappend digests [r debug digest-value $key]
        }
        set expire [r pexpiretime bi:aof:ttl]

        r debug loadaof
        foreach key {bi:aof:new bi:aof:ttl bi:aof:merge} digest $digests {
            assert_equal bitmap [r type $key]
            assert_equal $digest [r debug digest-value $key]
        }
        assert_equal $expire [r pexpiretime bi:aof:ttl]
    }
}

start_server {tags {"bitmap" "bitmap-roaring" "needs:debug" "external:skip" "cluster:skip"} overrides {key-memory-histograms yes}} {
    test {BITIMPORT that adds no bits keeps per-slot memory stats in step} {
        # Consecutive bits import as a run container. Merging it into itself
        # adds nothing but grows the target's run array, which the slot's
        # alloc_size must follow. The assertion panics on any mismatch.
        r debug allocsize-slots-assert 1
        r del bi:slotmem
        set run {}
        for {set i 0} {$i < 100} {incr i} { lappend run $i }
        for {set i 0} {$i < 3} {incr i} {
            assert_equal OK [r bitimport bi:slotmem [roaring64_payload $run]]
        }
        assert_equal 100 [r bitcount bi:slotmem]
        assert_equal 1 [r del bi:slotmem]
        assert_equal PONG [r ping]
        r debug allocsize-slots-assert 0
    }
}

start_server {tags {"bitmap" "bitmap-roaring" "repl" "external:skip" "cluster:skip"}} {
    start_server {} {
        set master [srv -1 client]
        set master_host [srv -1 host]
        set master_port [srv -1 port]
        set replica [srv 0 client]

        test {BITIMPORT replicates} {
            $replica replicaof $master_host $master_port
            wait_for_condition 50 100 {
                [s 0 master_link_status] eq {up}
            } else {
                fail "replica did not connect"
            }

            $master bitimport bi:repl [roaring64_payload {1 2 3 200000}]
            $master set bi:repl:str [binary format H* 01]
            assert_error {*WRONGTYPE*} {$master bitimport bi:repl:str [roaring64_payload {0}]}
            $master bitimport bi:repl [roaring64_payload {2 4}]
            wait_for_ofs_sync $master $replica

            assert_equal {1 2 3 4 200000} [$replica bitrangeintarray bi:repl 0 -1]
            assert_equal string [$replica type bi:repl:str]
            assert_equal [$master bitexport bi:repl] [$replica bitexport bi:repl]
        }
    }
}
