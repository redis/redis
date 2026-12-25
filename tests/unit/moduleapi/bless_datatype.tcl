set testmodule [file normalize tests/modules/datatype.so]

start_server {tags {"modules" "bless" "external:skip"}} {
    r module load $testmodule

    test {BLESS: NO-EVICT survives RM_ModuleTypeSetValue on an existing key} {
        r flushall
        r datatype.set k 1 a
        assert_equal 1 [r bless set k no-evict]
        r datatype.set k 2 b
        assert_equal {2 b} [r datatype.get k]
        assert_equal {NO-EVICT} [r bless get k]
        assert_equal {k} [lindex [r bless scan 0 no-evict] 1]
        assert_equal 1 [s blessed_keys]
    }

    test {BLESS: blessed module key is not evicted after its value is replaced} {
        r flushall
        r config set maxmemory 0
        r config set maxmemory-policy allkeys-lru
        r datatype.set precious 1 a
        r bless set precious no-evict
        r datatype.set precious 2 b
        set used [s used_memory]
        r config set maxmemory [expr {$used + 1000000}]
        for {set j 0} {$j < 4000} {incr j} {
            r set flood:$j [string repeat y 2000]
        }
        r config set maxmemory 0
        assert {[s evicted_keys] > 0}
        assert_equal 1 [r exists precious]
    }

    test {BLESS: RM_ModuleTypeSetValue survives metadata set on NEW notification} {
        r flushall
        r datatype.set bless_notify 1 a
        assert_equal 1 [r bless set bless_notify no-evict]

        set notify_module [file normalize tests/modules/keymeta_notify.so]
        r module load $notify_module
        r datatype.set bless_notify 2 b

        assert_equal {2 b} [r datatype.get bless_notify]
        assert_equal {notified} [r keymetanotify.get bless_notify]
        assert_equal {NO-EVICT} [r bless get bless_notify]
        assert_equal 1 [s blessed_keys]
        r module unload keymetanotify
    }
}

start_cluster 1 0 {tags {modules bless external:skip cluster}} {
    R 0 module load [file normalize tests/modules/datatype.so]
    R 0 module load [file normalize tests/modules/keymeta_notify.so]
    R 0 config set cluster-slot-stats-enabled mem

    foreach type {string module} {
        test "NEW notification metadata does not inflate slot memory after deletion ($type)" {
            R 0 flushall
            # Keep this slot populated so deleting the tested key cannot reset its stats.
            R 0 set {control{bless_notify}} value
            set control_memory [R 0 memory usage {control{bless_notify}}]
            if {$type eq "string"} {
                R 0 set bless_notify value
            } else {
                R 0 datatype.set bless_notify 1 a
            }
            assert_equal {notified} [R 0 keymetanotify.get bless_notify]
            set slot [R 0 cluster keyslot bless_notify]
            assert_equal 1 [R 0 del bless_notify]
            set stats [lindex [lindex [R 0 cluster slot-stats slotsrange $slot $slot] 0] 1]
            assert_equal 1 [dict get $stats key-count]
            assert_equal $control_memory [dict get $stats memory-bytes]
        }
    }
}
