start_server {tags {"hash"}} {
    r config set hash-max-listpack-value 64
    r config set hash-max-listpack-entries 512

    test {HSET/HLEN - Small hash creation} {
        array set smallhash {}
        for {set i 0} {$i < 8} {incr i} {
            set key __avoid_collisions__[randstring 0 8 alpha]
            set val __avoid_collisions__[randstring 0 8 alpha]
            if {[info exists smallhash($key)]} {
                incr i -1
                continue
            }
            r hset smallhash $key $val
            set smallhash($key) $val
        }
        list [r hlen smallhash]
    } {8}

    test {Is the small hash encoded with a listpack?} {
        assert_encoding [small_hash_encoding] smallhash
    }

    proc create_hash {key entries} {
        r del $key
        foreach entry $entries {
            r hset $key [lindex $entry 0] [lindex $entry 1]
        }
    }

    proc get_keys {l} {
        set res {}
        foreach entry $l {
            set key [lindex $entry 0]
            lappend res $key
        }
        return $res
    }

    foreach {type contents} "hashpack {{a 1} {b 2} {c 3}} listpack {{a 1} {b 2} {c 3}} hashtable {{a 1} {b 2} {[randstring 70 90 alpha] 3}}" {
        set original_max_value [lindex [r config get hash-max-ziplist-value] 1]
        r config set hash-max-ziplist-value 10
        r config set hash-hashpack-encoding [expr {$type eq "listpack" ? "no" : "yes"}]
        create_hash myhash $contents
        r config set hash-hashpack-encoding yes
        assert_encoding $type myhash

        # coverage for kvobjComputeSize
        assert_morethan [memory_usage myhash] 0

        test "HRANDFIELD - $type" {
            unset -nocomplain myhash
            array set myhash {}
            for {set i 0} {$i < 100} {incr i} {
                set key [r hrandfield myhash]
                set myhash($key) 1
            }
            assert_equal [lsort [get_keys $contents]] [lsort [array names myhash]]
        }
        r config set hash-max-ziplist-value $original_max_value
    }

    test "HRANDFIELD with RESP3" {
        r hello 3
        set res [r hrandfield myhash 3 withvalues]
        assert_equal [llength $res] 3
        assert_equal [llength [lindex $res 1]] 2

        set res [r hrandfield myhash 3]
        assert_equal [llength $res] 3
        assert_equal [llength [lindex $res 1]] 1
        r hello 2
    }

    test "HRANDFIELD count of 0 is handled correctly" {
        r hrandfield myhash 0
    } {}

    test "HRANDFIELD count overflow" {
        r hmset myhash a 1
        assert_error {*value is out of range*} {r hrandfield myhash -9223372036854770000 withvalues}
        assert_error {*value is out of range*} {r hrandfield myhash -9223372036854775808 withvalues}
        assert_error {*value is out of range*} {r hrandfield myhash -9223372036854775808}
    } {}

    test "HRANDFIELD with <count> against non existing key" {
        r hrandfield nonexisting_key 100
    } {}

    # Make sure we can distinguish between an empty array and a null response
    r readraw 1

    test "HRANDFIELD count of 0 is handled correctly - emptyarray" {
        r hrandfield myhash 0
    } {*0}

    test "HRANDFIELD with <count> against non existing key - emptyarray" {
        r hrandfield nonexisting_key 100
    } {*0}

    r readraw 0

    foreach {type contents} "
        hashtable {{a 1} {b 2} {c 3} {d 4} {e 5} {6 f} {7 g} {8 h} {9 i} {[randstring 70 90 alpha] 10}}
        hashpack {{a 1} {b 2} {c 3} {d 4} {e 5} {6 f} {7 g} {8 h} {9 i} {10 j}}
        listpack {{a 1} {b 2} {c 3} {d 4} {e 5} {6 f} {7 g} {8 h} {9 i} {10 j}} " {
        test "HRANDFIELD with <count> - $type" {
            set original_max_value [lindex [r config get hash-max-ziplist-value] 1]
            r config set hash-max-ziplist-value 10
            r config set hash-hashpack-encoding [expr {$type eq "listpack" ? "no" : "yes"}]
            create_hash myhash $contents
            r config set hash-hashpack-encoding yes
            assert_encoding $type myhash

            # create a dict for easy lookup
            set mydict [dict create {*}[r hgetall myhash]]

            # We'll stress different parts of the code, see the implementation
            # of HRANDFIELD for more information, but basically there are
            # four different code paths.

            # PATH 1: Use negative count.

            # 1) Check that it returns repeated elements with and without values.
            set res [r hrandfield myhash -20]
            assert_equal [llength $res] 20
            set res [r hrandfield myhash -1001]
            assert_equal [llength $res] 1001
            # again with WITHVALUES
            set res [r hrandfield myhash -20 withvalues]
            assert_equal [llength $res] 40
            set res [r hrandfield myhash -1001 withvalues]
            assert_equal [llength $res] 2002

            # Test random uniform distribution
            # df = 9, 40 means 0.00001 probability
            set res [r hrandfield myhash -1000]
            assert_lessthan [chi_square_value $res] 40

            # 2) Check that all the elements actually belong to the original hash.
            foreach {key val} $res {
                assert {[dict exists $mydict $key]}
            }

            # 3) Check that eventually all the elements are returned.
            #    Use both WITHVALUES and without
            unset -nocomplain auxset
            set iterations 1000
            while {$iterations != 0} {
                incr iterations -1
                if {[expr {$iterations % 2}] == 0} {
                    set res [r hrandfield myhash -3 withvalues]
                    foreach {key val} $res {
                        dict append auxset $key $val
                    }
                } else {
                    set res [r hrandfield myhash -3]
                    foreach key $res {
                        dict append auxset $key $val
                    }
                }
                if {[lsort [dict keys $mydict]] eq
                    [lsort [dict keys $auxset]]} {
                    break;
                }
            }
            assert {$iterations != 0}

            # PATH 2: positive count (unique behavior) with requested size
            # equal or greater than set size.
            foreach size {10 20} {
                set res [r hrandfield myhash $size]
                assert_equal [llength $res] 10
                assert_equal [lsort $res] [lsort [dict keys $mydict]]

                # again with WITHVALUES
                set res [r hrandfield myhash $size withvalues]
                assert_equal [llength $res] 20
                assert_equal [lsort $res] [lsort $mydict]
            }

            # PATH 3: Ask almost as elements as there are in the set.
            # In this case the implementation will duplicate the original
            # set and will remove random elements up to the requested size.
            #
            # PATH 4: Ask a number of elements definitely smaller than
            # the set size.
            #
            # We can test both the code paths just changing the size but
            # using the same code.
            foreach size {8 2} {
                set res [r hrandfield myhash $size]
                assert_equal [llength $res] $size
                # again with WITHVALUES
                set res [r hrandfield myhash $size withvalues]
                assert_equal [llength $res] [expr {$size * 2}]

                # 1) Check that all the elements actually belong to the
                # original set.
                foreach ele [dict keys $res] {
                    assert {[dict exists $mydict $ele]}
                }

                # 2) Check that eventually all the elements are returned.
                #    Use both WITHVALUES and without
                unset -nocomplain auxset
                unset -nocomplain allkey
                set iterations [expr {1000 / $size}]
                set all_ele_return false
                while {$iterations != 0} {
                    incr iterations -1
                    if {[expr {$iterations % 2}] == 0} {
                        set res [r hrandfield myhash $size withvalues]
                        foreach {key value} $res {
                            dict append auxset $key $value
                            lappend allkey $key
                        }
                    } else {
                        set res [r hrandfield myhash $size]
                        foreach key $res {
                            dict append auxset $key
                            lappend allkey $key
                        }
                    }
                    if {[lsort [dict keys $mydict]] eq
                        [lsort [dict keys $auxset]]} {
                        set all_ele_return true
                    }
                }
                assert_equal $all_ele_return true
                # df = 9, 40 means 0.00001 probability
                assert_lessthan [chi_square_value $allkey] 40
            }
        }
        r config set hash-max-ziplist-value $original_max_value
    }


    test {HSET/HLEN - Big hash creation} {
        array set bighash {}
        for {set i 0} {$i < 1024} {incr i} {
            set key __avoid_collisions__[randstring 0 8 alpha]
            set val __avoid_collisions__[randstring 0 8 alpha]
            if {[info exists bighash($key)]} {
                incr i -1
                continue
            }
            r hset bighash $key $val
            set bighash($key) $val
        }
        list [r hlen bighash]
    } {1024}

    test {Is the big hash encoded with an hash table?} {
        assert_encoding hashtable bighash
    }

    test {HGET against the small hash} {
        set err {}
        foreach k [array names smallhash *] {
            if {$smallhash($k) ne [r hget smallhash $k]} {
                set err "$smallhash($k) != [r hget smallhash $k]"
                break
            }
        }
        set _ $err
    } {}

    test {HGET against the big hash} {
        set err {}
        foreach k [array names bighash *] {
            if {$bighash($k) ne [r hget bighash $k]} {
                set err "$bighash($k) != [r hget bighash $k]"
                break
            }
        }
        set _ $err
    } {}

    test {HGET against non existing key} {
        set rv {}
        lappend rv [r hget smallhash __123123123__]
        lappend rv [r hget bighash __123123123__]
        set _ $rv
    } {{} {}}

    test {HSET in update and insert mode} {
        set rv {}
        set k [lindex [array names smallhash *] 0]
        lappend rv [r hset smallhash $k newval1]
        set smallhash($k) newval1
        lappend rv [r hget smallhash $k]
        lappend rv [r hset smallhash __foobar123__ newval]
        set k [lindex [array names bighash *] 0]
        lappend rv [r hset bighash $k newval2]
        set bighash($k) newval2
        lappend rv [r hget bighash $k]
        lappend rv [r hset bighash __foobar123__ newval]
        lappend rv [r hdel smallhash __foobar123__]
        lappend rv [r hdel bighash __foobar123__]
        set _ $rv
    } {0 newval1 1 0 newval2 1 1 1}

    test {HSET fresh wide build (batch fast path) - basic} {
        r del fresh
        set args {}
        for {set i 0} {$i < 64} {incr i} { lappend args f$i v$i }
        assert_equal 64 [r hset fresh {*}$args]
        assert_equal 64 [r hlen fresh]
        assert_encoding [small_hash_encoding] fresh
        assert_equal v0 [r hget fresh f0]
        assert_equal v63 [r hget fresh f63]
    }

    test {HSET fresh wide build - in-command duplicate fields are last-wins} {
        r del freshdup
        # >=5 distinct fields so the fresh-build fast path engages; f1 repeats
        # (a->c->d) to exercise the fast-path dedup: created counts unique fields only.
        assert_equal 5 [r hset freshdup f1 a f2 b f3 x f4 y f1 c f5 z f1 d]
        assert_equal 5 [r hlen freshdup]
        assert_equal d [r hget freshdup f1]
        assert_equal b [r hget freshdup f2]
        assert_equal z [r hget freshdup f5]
    }

    test {HSET fresh wide build - dedup keys on raw field bytes (123 vs 0123 distinct)} {
        # The fast path dedups fields through a dict keyed on the raw field sds
        # (byte compare), while listpack int-encoding happens per entry at append.
        # "123" int-encodes and "0123" stays a string: they must remain two fields.
        # >=5 distinct fields so the fresh-build fast path engages.
        r del freshint
        assert_equal 5 [r hset freshint 123 x 0123 y 5 a 05 b 999 c]
        assert_equal 5 [r hlen freshint]
        assert_equal x [r hget freshint 123]
        assert_equal y [r hget freshint 0123]
        assert_equal b [r hget freshint 05]
    }

    test {HSET fresh build crossing hash-max-listpack-entries converts to hashtable} {
        # hashTypeTryConversion runs before the fast-path gate, so a build that
        # exceeds the entry limit is hashtable and never enters the fast path.
        set prev [lindex [r config get hash-max-listpack-entries] 1]
        r config set hash-max-listpack-entries 128
        r del freshbig
        set args {}
        for {set i 0} {$i < 200} {incr i} { lappend args f$i v$i }
        assert_equal 200 [r hset freshbig {*}$args]
        assert_equal 200 [r hlen freshbig]
        assert_encoding hashtable freshbig
        assert_equal v199 [r hget freshbig f199]
        r config set hash-max-listpack-entries $prev
    }

    test {HMSET fresh wide build returns OK and stores all fields} {
        r del freshhmset
        set args {}
        for {set i 0} {$i < 32} {incr i} { lappend args g$i w$i }
        assert_equal {OK} [r hmset freshhmset {*}$args]
        assert_equal 32 [r hlen freshhmset]
        assert_equal w31 [r hget freshhmset g31]
    }

    test {HSET fresh wide build above the stack threshold (300 fields) stays listpack} {
        # 300 > HSET_LP_STACK_PAIRS(128) but < default hash-max-listpack-entries(512):
        # exercises the heap-allocated pairs[] path; stays listpack.
        r del freshheap
        set args {}
        for {set i 0} {$i < 300} {incr i} { lappend args f$i v$i }
        assert_equal 300 [r hset freshheap {*}$args]
        assert_equal 300 [r hlen freshheap]
        assert_encoding [small_hash_encoding] freshheap
        assert_equal v0 [r hget freshheap f0]
        assert_equal v299 [r hget freshheap f299]
    }

    test {HSET fresh wide build - wide command with one duplicate field, last-wins} {
        r del freshwidedup
        set args {}
        for {set i 0} {$i < 60} {incr i} { lappend args k$i u$i }
        # repeat k0 at the tail with a new value -> dict collapses it last-wins
        lappend args k0 LAST
        assert_equal 60 [r hset freshwidedup {*}$args]
        assert_equal 60 [r hlen freshwidedup]
        assert_encoding [small_hash_encoding] freshwidedup
        assert_equal LAST [r hget freshwidedup k0]
        assert_equal u59 [r hget freshwidedup k59]
    }

    test {HSET fresh build with an over-limit value converts to hashtable} {
        set prev [lindex [r config get hash-max-listpack-value] 1]
        r config set hash-max-listpack-value 64
        r del freshbigval
        set big [string repeat x 100]
        assert_equal 2 [r hset freshbigval f1 v1 f2 $big]
        assert_encoding hashtable freshbigval
        assert_equal $big [r hget freshbigval f2]
        r config set hash-max-listpack-value $prev
    }

    test {HSET fresh wide build is byte-identical to the per-field path} {
        # The fast path must produce exactly the listpack the per-field loop would:
        # same fields, same first-occurrence order, same last-wins values.
        # (Delete keys one at a time -- they may live in different cluster slots.)
        r del fastp
        r del perfieldp
        # Fast path: one wide HSET (incl. a duplicate field to exercise last-wins).
        r hset fastp a 1 b 2 c 3 a 9 d 4
        # Per-field path: separate single-field HSETs (numfields==1 each -> not fast).
        foreach {f v} {a 1 b 2 c 3 a 9 d 4} { r hset perfieldp $f $v }
        assert_encoding [small_hash_encoding] fastp
        assert_encoding [small_hash_encoding] perfieldp
        # HGETALL list equality checks both content AND physical order.
        assert_equal [r hgetall fastp] [r hgetall perfieldp]
        assert_equal [r debug digest-value fastp] [r debug digest-value perfieldp]
    } {} {needs:debug}

    test {HSETNX target key missing - small hash} {
        r hsetnx smallhash __123123123__ foo
        r hget smallhash __123123123__
    } {foo}

    test {HSETNX target key exists - small hash} {
        r hsetnx smallhash __123123123__ bar
        set result [r hget smallhash __123123123__]
        r hdel smallhash __123123123__
        set _ $result
    } {foo}

    test {HSETNX target key missing - big hash} {
        r hsetnx bighash __123123123__ foo
        r hget bighash __123123123__
    } {foo}

    test {HSETNX target key exists - big hash} {
        r hsetnx bighash __123123123__ bar
        set result [r hget bighash __123123123__]
        r hdel bighash __123123123__
        set _ $result
    } {foo}

    test {HSET/HMSET wrong number of args} {
        assert_error {*wrong number of arguments for 'hset' command} {r hset smallhash key1 val1 key2}
        assert_error {*wrong number of arguments for 'hmset' command} {r hmset smallhash key1 val1 key2}
    }

    test {HMSET - small hash} {
        set args {}
        foreach {k v} [array get smallhash] {
            set newval [randstring 0 8 alpha]
            set smallhash($k) $newval
            lappend args $k $newval
        }
        r hmset smallhash {*}$args
    } {OK}

    test {HMSET - big hash} {
        set args {}
        foreach {k v} [array get bighash] {
            set newval [randstring 0 8 alpha]
            set bighash($k) $newval
            lappend args $k $newval
        }
        r hmset bighash {*}$args
    } {OK}

    test {HMGET against non existing key and fields} {
        set rv {}
        lappend rv [r hmget doesntexist __123123123__ __456456456__]
        lappend rv [r hmget smallhash __123123123__ __456456456__]
        lappend rv [r hmget bighash __123123123__ __456456456__]
        set _ $rv
    } {{{} {}} {{} {}} {{} {}}}

    test {Hash commands against wrong type} {
        r set wrongtype somevalue
        assert_error "WRONGTYPE Operation against a key*" {r hmget wrongtype field1 field2}
        assert_error "WRONGTYPE Operation against a key*" {r hrandfield wrongtype}
        assert_error "WRONGTYPE Operation against a key*" {r hget wrongtype field1}
        assert_error "WRONGTYPE Operation against a key*" {r hgetall wrongtype}
        assert_error "WRONGTYPE Operation against a key*" {r hdel wrongtype field1}
        assert_error "WRONGTYPE Operation against a key*" {r hincrby wrongtype field1 2}
        assert_error "WRONGTYPE Operation against a key*" {r hincrbyfloat wrongtype field1 2.5}
        assert_error "WRONGTYPE Operation against a key*" {r hstrlen wrongtype field1}
        assert_error "WRONGTYPE Operation against a key*" {r hvals wrongtype}
        assert_error "WRONGTYPE Operation against a key*" {r hkeys wrongtype}
        assert_error "WRONGTYPE Operation against a key*" {r hexists wrongtype field1}
        assert_error "WRONGTYPE Operation against a key*" {r hset wrongtype field1 val1}
        assert_error "WRONGTYPE Operation against a key*" {r hmset wrongtype field1 val1 field2 val2}
        assert_error "WRONGTYPE Operation against a key*" {r hsetnx wrongtype field1 val1}
        assert_error "WRONGTYPE Operation against a key*" {r hlen wrongtype}
        assert_error "WRONGTYPE Operation against a key*" {r hscan wrongtype 0}
        assert_error "WRONGTYPE Operation against a key*" {r hgetdel wrongtype fields 1 a}
    }

    test {HMGET - small hash} {
        set keys {}
        set vals {}
        foreach {k v} [array get smallhash] {
            lappend keys $k
            lappend vals $v
        }
        set err {}
        set result [r hmget smallhash {*}$keys]
        if {$vals ne $result} {
            set err "$vals != $result"
            break
        }
        set _ $err
    } {}

    test {HMGET - big hash} {
        set keys {}
        set vals {}
        foreach {k v} [array get bighash] {
            lappend keys $k
            lappend vals $v
        }
        set err {}
        set result [r hmget bighash {*}$keys]
        if {$vals ne $result} {
            set err "$vals != $result"
            break
        }
        set _ $err
    } {}

    test {HKEYS - small hash} {
        lsort [r hkeys smallhash]
    } [lsort [array names smallhash *]]

    test {HKEYS - big hash} {
        lsort [r hkeys bighash]
    } [lsort [array names bighash *]]

    test {HVALS - small hash} {
        set vals {}
        foreach {k v} [array get smallhash] {
            lappend vals $v
        }
        set _ [lsort $vals]
    } [lsort [r hvals smallhash]]

    test {HVALS - big hash} {
        set vals {}
        foreach {k v} [array get bighash] {
            lappend vals $v
        }
        set _ [lsort $vals]
    } [lsort [r hvals bighash]]

    test {HGETALL - small hash} {
        lsort [r hgetall smallhash]
    } [lsort [array get smallhash]]

    test {HGETALL - big hash} {
        lsort [r hgetall bighash]
    } [lsort [array get bighash]]

    test {HGETALL against non-existing key} {
        r del htest
        r hgetall htest
    } {}

    test {HDEL and return value} {
        set rv {}
        lappend rv [r hdel smallhash nokey]
        lappend rv [r hdel bighash nokey]
        set k [lindex [array names smallhash *] 0]
        lappend rv [r hdel smallhash $k]
        lappend rv [r hdel smallhash $k]
        lappend rv [r hget smallhash $k]
        unset smallhash($k)
        set k [lindex [array names bighash *] 0]
        lappend rv [r hdel bighash $k]
        lappend rv [r hdel bighash $k]
        lappend rv [r hget bighash $k]
        unset bighash($k)
        set _ $rv
    } {0 0 1 0 {} 1 0 {}}

    test {HDEL - more than a single value} {
        set rv {}
        r del myhash
        r hmset myhash a 1 b 2 c 3
        assert_equal 0 [r hdel myhash x y]
        assert_equal 2 [r hdel myhash a c f]
        r hgetall myhash
    } {b 2}

    test {HDEL - hash becomes empty before deleting all specified fields} {
        r del myhash
        r hmset myhash a 1 b 2 c 3
        assert_equal 3 [r hdel myhash a b c d e]
        assert_equal 0 [r exists myhash]
    }

    test {HEXISTS} {
        set rv {}
        set k [lindex [array names smallhash *] 0]
        lappend rv [r hexists smallhash $k]
        lappend rv [r hexists smallhash nokey]
        set k [lindex [array names bighash *] 0]
        lappend rv [r hexists bighash $k]
        lappend rv [r hexists bighash nokey]
    } {1 0 1 0}

    test {Is a ziplist encoded Hash promoted on big payload?} {
        r hset smallhash foo [string repeat a 1024]
        r debug object smallhash
    } {*hashtable*} {needs:debug}

    test {HINCRBY against non existing database key} {
        r del htest
        list [r hincrby htest foo 2]
    } {2}

    test {HINCRBY HINCRBYFLOAT against non-integer increment value} {
        r del incrhash
        r hset incrhash field 5
        assert_error "*value is not an integer*" {r hincrby incrhash field v}
        assert_error "*value is not a*" {r hincrbyfloat incrhash field v}
    }

    test {HINCRBY against non existing hash key} {
        set rv {}
        r hdel smallhash tmp
        r hdel bighash tmp
        lappend rv [r hincrby smallhash tmp 2]
        lappend rv [r hget smallhash tmp]
        lappend rv [r hincrby bighash tmp 2]
        lappend rv [r hget bighash tmp]
    } {2 2 2 2}

    test {HINCRBY against hash key created by hincrby itself} {
        set rv {}
        lappend rv [r hincrby smallhash tmp 3]
        lappend rv [r hget smallhash tmp]
        lappend rv [r hincrby bighash tmp 3]
        lappend rv [r hget bighash tmp]
    } {5 5 5 5}

    test {HINCRBY against hash key originally set with HSET} {
        r hset smallhash tmp 100
        r hset bighash tmp 100
        list [r hincrby smallhash tmp 2] [r hincrby bighash tmp 2]
    } {102 102}

    test {HINCRBY over 32bit value} {
        r hset smallhash tmp 17179869184
        r hset bighash tmp 17179869184
        list [r hincrby smallhash tmp 1] [r hincrby bighash tmp 1]
    } {17179869185 17179869185}

    test {HINCRBY over 32bit value with over 32bit increment} {
        r hset smallhash tmp 17179869184
        r hset bighash tmp 17179869184
        list [r hincrby smallhash tmp 17179869184] [r hincrby bighash tmp 17179869184]
    } {34359738368 34359738368}

    test {HINCRBY fails against hash value with spaces (left)} {
        r hset smallhash str " 11"
        r hset bighash str " 11"
        catch {r hincrby smallhash str 1} smallerr
        catch {r hincrby bighash str 1} bigerr
        set rv {}
        lappend rv [string match "ERR *not an integer*" $smallerr]
        lappend rv [string match "ERR *not an integer*" $bigerr]
    } {1 1}

    test {HINCRBY fails against hash value with spaces (right)} {
        r hset smallhash str "11 "
        r hset bighash str "11 "
        catch {r hincrby smallhash str 1} smallerr
        catch {r hincrby bighash str 1} bigerr
        set rv {}
        lappend rv [string match "ERR *not an integer*" $smallerr]
        lappend rv [string match "ERR *not an integer*" $bigerr]
    } {1 1}

    test {HINCRBY can detect overflows} {
        set e {}
        r hset hash n -9223372036854775484
        assert {[r hincrby hash n -1] == -9223372036854775485}
        catch {r hincrby hash n -10000} e
        set e
    } {*overflow*}

    test {HINCRBYFLOAT against non existing database key} {
        r del htest
        list [r hincrbyfloat htest foo 2.5]
    } {2.5}

    test {HINCRBYFLOAT against non existing hash key} {
        set rv {}
        r hdel smallhash tmp
        r hdel bighash tmp
        lappend rv [roundFloat [r hincrbyfloat smallhash tmp 2.5]]
        lappend rv [roundFloat [r hget smallhash tmp]]
        lappend rv [roundFloat [r hincrbyfloat bighash tmp 2.5]]
        lappend rv [roundFloat [r hget bighash tmp]]
    } {2.5 2.5 2.5 2.5}

    test {HINCRBYFLOAT against hash key created by hincrby itself} {
        set rv {}
        lappend rv [roundFloat [r hincrbyfloat smallhash tmp 3.5]]
        lappend rv [roundFloat [r hget smallhash tmp]]
        lappend rv [roundFloat [r hincrbyfloat bighash tmp 3.5]]
        lappend rv [roundFloat [r hget bighash tmp]]
    } {6 6 6 6}

    test {HINCRBYFLOAT against hash key originally set with HSET} {
        r hset smallhash tmp 100
        r hset bighash tmp 100
        list [roundFloat [r hincrbyfloat smallhash tmp 2.5]] \
             [roundFloat [r hincrbyfloat bighash tmp 2.5]]
    } {102.5 102.5}

    test {HINCRBYFLOAT over 32bit value} {
        r hset smallhash tmp 17179869184
        r hset bighash tmp 17179869184
        list [r hincrbyfloat smallhash tmp 1] \
             [r hincrbyfloat bighash tmp 1]
    } {17179869185 17179869185}

    test {HINCRBYFLOAT over 32bit value with over 32bit increment} {
        r hset smallhash tmp 17179869184
        r hset bighash tmp 17179869184
        list [r hincrbyfloat smallhash tmp 17179869184] \
             [r hincrbyfloat bighash tmp 17179869184]
    } {34359738368 34359738368}

    test {HINCRBYFLOAT fails against hash value with spaces (left)} {
        r hset smallhash str " 11"
        r hset bighash str " 11"
        catch {r hincrbyfloat smallhash str 1} smallerr
        catch {r hincrbyfloat bighash str 1} bigerr
        set rv {}
        lappend rv [string match "ERR *not*float*" $smallerr]
        lappend rv [string match "ERR *not*float*" $bigerr]
    } {1 1}

    test {HINCRBYFLOAT fails against hash value with spaces (right)} {
        r hset smallhash str "11 "
        r hset bighash str "11 "
        catch {r hincrbyfloat smallhash str 1} smallerr
        catch {r hincrbyfloat bighash str 1} bigerr
        set rv {}
        lappend rv [string match "ERR *not*float*" $smallerr]
        lappend rv [string match "ERR *not*float*" $bigerr]
    } {1 1}

    test {HINCRBYFLOAT fails against hash value that contains a null-terminator in the middle} {
        r hset h f "1\x002"
        catch {r hincrbyfloat h f 1} err
        set rv {}
        lappend rv [string match "ERR *not*float*" $err]
    } {1}

    test {HSTRLEN against the small hash} {
        set err {}
        foreach k [array names smallhash *] {
            if {[string length $smallhash($k)] ne [r hstrlen smallhash $k]} {
                set err "[string length $smallhash($k)] != [r hstrlen smallhash $k]"
                break
            }
        }
        set _ $err
    } {}

    test {HSTRLEN against the big hash} {
        set err {}
        foreach k [array names bighash *] {
            if {[string length $bighash($k)] ne [r hstrlen bighash $k]} {
                set err "[string length $bighash($k)] != [r hstrlen bighash $k]"
                puts "HSTRLEN and logical length mismatch:"
                puts "key: $k"
                puts "Logical content: $bighash($k)"
                puts "Server  content: [r hget bighash $k]"
            }
        }
        set _ $err
    } {}

    test {HSTRLEN against non existing field} {
        set rv {}
        lappend rv [r hstrlen smallhash __123123123__]
        lappend rv [r hstrlen bighash __123123123__]
        set _ $rv
    } {0 0}

    test {HSTRLEN corner cases} {
        set vals {
            -9223372036854775808 9223372036854775807 9223372036854775808
            {} 0 -1 x
        }
        foreach v $vals {
            r hmset smallhash field $v
            r hmset bighash field $v
            set len1 [string length $v]
            set len2 [r hstrlen smallhash field]
            set len3 [r hstrlen bighash field]
            assert {$len1 == $len2}
            assert {$len2 == $len3}
        }
    }

    test {HINCRBYFLOAT over hash-max-listpack-value encoded with a listpack} {
        set original_max_value [lindex [r config get hash-max-ziplist-value] 1]
        r config set hash-max-listpack-value 8
        
        # hash's value exceeds hash-max-listpack-value
        r del smallhash
        r del bighash
        r hset smallhash tmp 0
        r hset bighash tmp 0
        r hincrbyfloat smallhash tmp 0.000005
        r hincrbyfloat bighash tmp 0.0000005
        assert_encoding [small_hash_encoding] smallhash
        assert_encoding hashtable bighash

        # hash's field exceeds hash-max-listpack-value
        r del smallhash
        r del bighash
        r hincrbyfloat smallhash abcdefgh 1
        r hincrbyfloat bighash abcdefghi 1
        assert_encoding [small_hash_encoding] smallhash
        assert_encoding hashtable bighash

        r config set hash-max-listpack-value $original_max_value
    }

    test {HGETDEL input validation} {
        r del key1
        assert_error "*wrong number of arguments*" {r hgetdel}
        assert_error "*wrong number of arguments*" {r hgetdel key1}
        assert_error "*wrong number of arguments*" {r hgetdel key1 FIELDS}
        assert_error "*wrong number of arguments*" {r hgetdel key1 FIELDS 0}
        assert_error "*wrong number of arguments*" {r hgetdel key1 FIELDX}
        assert_error "*argument FIELDS is missing*" {r hgetdel key1 XFIELDX 1 a}
        assert_error "*numfields*parameter*must match*number of arguments*" {r hgetdel key1 FIELDS 2 a}
        assert_error "*numfields*parameter*must match*number of arguments*" {r hgetdel key1 FIELDS 2 a b c}
        assert_error "*Number of fields must be a positive integer*" {r hgetdel key1 FIELDS 0 a}
        assert_error "*Number of fields must be a positive integer*" {r hgetdel key1 FIELDS -1 a}
        assert_error "*Number of fields must be a positive integer*" {r hgetdel key1 FIELDS b a}
        assert_error "*Number of fields must be a positive integer*" {r hgetdel key1 FIELDS 9223372036854775808 a}
    }

    foreach type {hashpack listpack ht} {
        set orig_config [lindex [r config get hash-max-listpack-entries] 1]
        r del key1
        r config set hash-hashpack-encoding [expr {$type eq "listpack" ? "no" : "yes"}]

        if {$type == "hashpack" || $type == "listpack"} {
            r config set hash-max-listpack-entries $orig_config
            r hset key1 f1 1 f2 2 f3 3 strfield strval
            assert_encoding $type key1
        } else {
            r config set hash-max-listpack-entries 0
            r hset key1 f1 1 f2 2 f3 3 strfield strval
            assert_encoding hashtable key1
        }

        test {HGETDEL basic test} {
            r del key1
            r hset key1 f1 1 f2 2 f3 3 strfield strval
            assert_equal [r hgetdel key1 fields 1 f2] 2
            assert_equal [r hlen key1] 3
            assert_equal [r hget key1 f1] 1
            assert_equal [r hget key1 f2] ""
            assert_equal [r hget key1 f3] 3
            assert_equal [r hget key1 strfield] strval

            assert_equal [r hgetdel key1 fields 1 f1] 1
            assert_equal [lsort [r hgetall key1]] [lsort "f3 3 strfield strval"]
            assert_equal [r hgetdel key1 fields 1 f3] 3
            assert_equal [r hgetdel key1 fields 1 strfield] strval
            assert_equal [r hgetall key1] ""
            assert_equal [r exists key1] 0
        }

        test {HGETDEL test with non existing fields} {
             r del key1
             r hset key1 f1 1 f2 2 f3 3
             assert_equal [r hgetdel key1 fields 4 x1 x2 x3 x4] "{} {} {} {}"
             assert_equal [r hgetdel key1 fields 4 x1 x2 f3 x4] "{} {} 3 {}"
             assert_equal [lsort [r hgetall key1]] [lsort "f1 1 f2 2"]
             assert_equal [r hgetdel key1 fields 3 f1 f2 f3] "1 2 {}"
             assert_equal [r hgetdel key1 fields 3 f1 f2 f3] "{} {} {}"
        }

        r config set hash-max-listpack-entries $orig_config
        r config set hash-hashpack-encoding yes
    }

    test {HGETDEL propagated as HDEL command to replica} {
        set repl [attach_to_replication_stream]
        r hset key1 f1 v1 f2 v2 f3 v3 f4 v4 f5 v5
        r hgetdel key1 fields 1 f1
        r hgetdel key1 fields 2 f2 f3

        # make sure non-existing fields are not replicated
        r hgetdel key1 fields 2 f7 f8

        # delete more
        r hgetdel key1 fields 3 f4 f5 f6

        assert_replication_stream $repl {
            {select *}
            {hset key1 f1 v1 f2 v2 f3 v3 f4 v4 f5 v5}
            {hdel key1 f1}
            {hdel key1 f2 f3}
            {hdel key1 f4 f5 f6}
        }
        close_replication_stream $repl
    } {} {needs:repl}

    test {Hash ziplist regression test for large keys} {
        r hset hash kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk a
        r hset hash kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk b
        r hget hash kkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkkk
    } {b}

    foreach size {10 512} {
        test "Hash fuzzing #1 - $size fields" {
            for {set times 0} {$times < 10} {incr times} {
                catch {unset hash}
                array set hash {}
                r del hash

                # Create
                for {set j 0} {$j < $size} {incr j} {
                    set field [randomValue]
                    set value [randomValue]
                    r hset hash $field $value
                    set hash($field) $value
                }

                # Verify
                foreach {k v} [array get hash] {
                    assert_equal $v [r hget hash $k]
                }
                assert_equal [array size hash] [r hlen hash]
            }
        }

        test "Hash fuzzing #2 - $size fields" {
            for {set times 0} {$times < 10} {incr times} {
                catch {unset hash}
                array set hash {}
                r del hash

                # Create
                for {set j 0} {$j < $size} {incr j} {
                    randpath {
                        set field [randomValue]
                        set value [randomValue]
                        r hset hash $field $value
                        set hash($field) $value
                    } {
                        set field [randomSignedInt 512]
                        set value [randomSignedInt 512]
                        r hset hash $field $value
                        set hash($field) $value
                    } {
                        randpath {
                            set field [randomValue]
                        } {
                            set field [randomSignedInt 512]
                        }
                        r hdel hash $field
                        unset -nocomplain hash($field)
                    }
                }

                # Verify
                foreach {k v} [array get hash] {
                    assert_equal $v [r hget hash $k]
                }
                assert_equal [array size hash] [r hlen hash]
            }
        }
    }

    test {Stress test the hash ziplist -> hashtable encoding conversion} {
        r config set hash-max-ziplist-entries 32
        for {set j 0} {$j < 100} {incr j} {
            r del myhash
            for {set i 0} {$i < 64} {incr i} {
                r hset myhash [randomValue] [randomValue]
            }
            assert_encoding hashtable myhash
        }
    }

    # The following test can only be executed if we don't use Valgrind, and if
    # we are using x86_64 architecture, because:
    #
    # 1) Valgrind has floating point limitations, no support for 80 bits math.
    # 2) Other archs may have the same limits.
    #
    # 1.23 cannot be represented correctly with 64 bit doubles, so we skip
    # the test, since we are only testing pretty printing here and is not
    # a bug if the program outputs things like 1.299999...
    if {!$::valgrind && [string match *x86_64* [exec uname -a]]} {
        test {Test HINCRBYFLOAT for correct float representation (issue #2846)} {
            r del myhash
            assert {[r hincrbyfloat myhash float 1.23] eq {1.23}}
            assert {[r hincrbyfloat myhash float 0.77] eq {2}}
            assert {[r hincrbyfloat myhash float -0.1] eq {1.9}}
        }
    }

    test {Hash ziplist of various encodings} {
        r del k
        config_set hash-max-ziplist-entries 1000000000
        config_set hash-max-ziplist-value 1000000000
        r hset k ZIP_INT_8B 127
        r hset k ZIP_INT_16B 32767
        r hset k ZIP_INT_32B 2147483647
        r hset k ZIP_INT_64B 9223372036854775808
        r hset k ZIP_INT_IMM_MIN 0
        r hset k ZIP_INT_IMM_MAX 12
        r hset k ZIP_STR_06B [string repeat x 31]
        r hset k ZIP_STR_14B [string repeat x 8191]
        r hset k ZIP_STR_32B [string repeat x 65535]
        set k [r hgetall k]
        set dump [r dump k]

        # will be converted to dict at RESTORE
        config_set hash-max-ziplist-entries 2
        config_set sanitize-dump-payload no mayfail
        r restore kk 0 $dump
        set kk [r hgetall kk]

        # make sure the values are right
        assert_equal [lsort $k] [lsort $kk]
        assert_equal [dict get $k ZIP_STR_06B] [string repeat x 31]
        set k [dict remove $k ZIP_STR_06B]
        assert_equal [dict get $k ZIP_STR_14B] [string repeat x 8191]
        set k [dict remove $k ZIP_STR_14B]
        assert_equal [dict get $k ZIP_STR_32B] [string repeat x 65535]
        set k [dict remove $k ZIP_STR_32B]
        set _ $k
    } {ZIP_INT_8B 127 ZIP_INT_16B 32767 ZIP_INT_32B 2147483647 ZIP_INT_64B 9223372036854775808 ZIP_INT_IMM_MIN 0 ZIP_INT_IMM_MAX 12}

    test {Hash ziplist of various encodings - sanitize dump} {
        config_set sanitize-dump-payload yes mayfail
        r restore kk 0 $dump replace
        set k [r hgetall k]
        set kk [r hgetall kk]

        # make sure the values are right
        assert_equal [lsort $k] [lsort $kk]
        assert_equal [dict get $k ZIP_STR_06B] [string repeat x 31]
        set k [dict remove $k ZIP_STR_06B]
        assert_equal [dict get $k ZIP_STR_14B] [string repeat x 8191]
        set k [dict remove $k ZIP_STR_14B]
        assert_equal [dict get $k ZIP_STR_32B] [string repeat x 65535]
        set k [dict remove $k ZIP_STR_32B]
        set _ $k
    } {ZIP_INT_8B 127 ZIP_INT_16B 32767 ZIP_INT_32B 2147483647 ZIP_INT_64B 9223372036854775808 ZIP_INT_IMM_MIN 0 ZIP_INT_IMM_MAX 12}

    test {KEYS command return expired keys when allow_access_expired is 1} {
        r flushall
        r debug set-allow-access-expired 1
        r debug set-active-expire 0
        r set key1 value1
        r pexpire key1 1
        after 2
        assert_equal {key1} [r keys *]
        r debug set-allow-access-expired 0
        r debug set-active-expire 1
    } {OK} {needs:debug}

    # On some platforms strtold("+inf") with valgrind returns a non-inf result
    if {!$::valgrind} {
        test {HINCRBYFLOAT does not allow NaN or Infinity} {
            assert_error "*value is NaN or Infinity*" {r hincrbyfloat hfoo field +inf}
            assert_equal 0 [r exists hfoo]
        }
    }
}

start_server {tags {"hash needs:debug"}} {
    r config set hash-max-listpack-value 64
    r config set hash-max-listpack-entries 512

    # Create 'key' with one sentinel field (the commands below never touch
    # it) in the given encoding: a hash's encoding is decided when it is
    # created, so the config only matters for this HSET.
    proc hpk_create {key enc} {
        r del $key
        switch $enc {
            hashpack     { r config set hash-hashpack-encoding yes }
            listpack  { r config set hash-hashpack-encoding no }
            hashtable { r config set hash-max-listpack-entries 0 }
        }
        r hset $key __sentinel__ s
        r config set hash-hashpack-encoding yes
        r config set hash-max-listpack-entries 512
        assert_encoding $enc $key
    }

    # The reply of a command on each of the three keys, or ERR:<message>.
    proc hpk_cmd {keys args} {
        set replies {}
        foreach k $keys {
            set cmd [lmap a $args {expr {$a eq "KEY" ? $k : $a}}]
            if {[catch {r {*}$cmd} reply]} { set reply "ERR:[lindex [split $reply] 0]" }
            lappend replies $reply
        }
        return $replies
    }

    test {hashpack, listpack and hashtable give the same replies to random commands} {
        set fields {0 1 -1 7 007 +1 -0 " 1" "1 " 00 127 128 -128 -129 32767 32768
                    65536 2147483647 2147483648 -2147483649 9223372036854775807
                    -9223372036854775808 9223372036854775808 -9223372036854775809
                    "" "x\x00y" a b field field:000001 [string repeat F 64]}
        for {set i 0} {$i < 120} {incr i} { lappend fields "f$i" }
        set values {0 1 -1 7 007 +1 -0 100 -100 70000 -70000 2147483648
                    9223372036854775807 -9223372036854775808 "" "x\x00y" 1.5 abc
                    [string repeat V 64]}
        set keys {hk:hp hk:lp hk:ht}
        set encs {hashpack listpack hashtable}
        foreach k $keys e $encs { hpk_create $k $e }
        set rnd_field {lindex $fields [expr {int(rand()*[llength $fields])}]}
        set rnd_value {expr {rand() < 0.3 ? [randstring 0 64 binary] : [lindex $values [expr {int(rand()*[llength $values])}]]}}

        for {set iter 0} {$iter < 2000} {incr iter} {
            set f [eval $rnd_field]
            set f2 [eval $rnd_field]
            set v [eval $rnd_value]
            set v2 [eval $rnd_value]
            set op [expr {int(rand()*14)}]
            switch $op {
                0 { set cmd [list hset KEY $f $v] }
                1 { set cmd [list hset KEY $f $v $f2 $v2 $f $v2] }
                2 { set cmd [list hsetnx KEY $f $v] }
                3 { set cmd [list hdel KEY $f $f2] }
                4 { set cmd [list hincrby KEY $f [expr {int(rand()*2000)-1000}]] }
                5 { set cmd [list hincrbyfloat KEY $f 1.25] }
                6 { set cmd [list hget KEY $f] }
                7 { set cmd [list hmget KEY $f $f2 nosuchfield] }
                8 { set cmd [list hexists KEY $f] }
                9 { set cmd [list hstrlen KEY $f] }
                10 { set cmd [list hgetdel KEY FIELDS 2 $f $f2] }
                11 { set cmd [list hgetex KEY FIELDS 1 $f] }
                12 { set cmd [list hsetex KEY FIELDS 1 $f $v] }
                13 { set cmd [list httl KEY FIELDS 2 $f $f2] }
            }
            set r [hpk_cmd $keys {*}$cmd]
            if {[lindex $r 0] ne [lindex $r 1] || [lindex $r 0] ne [lindex $r 2]} {
                fail "replies differ for '$cmd': $r"
            }
            # Same pairs in the same order as a listpack, same pairs as a hashtable.
            set all [hpk_cmd $keys hgetall KEY]
            assert_equal [lindex $all 0] [lindex $all 1]
            assert_equal [lsort [lindex $all 0]] [lsort [lindex $all 2]]
            assert_equal [lindex [r hscan hk:hp 0] 1] [lindex [r hscan hk:lp 0] 1]
            set d [hpk_cmd $keys debug digest-value KEY]
            assert_equal [lindex $d 0] [lindex $d 1]
            assert_equal [lindex $d 0] [lindex $d 2]
            foreach k $keys e $encs { assert_encoding $e $k }
            if {$iter % 200 == 0} {
                set n [r hlen hk:hp]
                assert_equal [llength [r hrandfield hk:hp 5]] [expr {min(5, $n)}]
                assert_equal [llength [r hrandfield hk:hp -7 withvalues]] 14
                foreach fld [r hrandfield hk:hp 100] { assert_equal 1 [r hexists hk:hp $fld] }
            }
        }
    }

    test {hashpack: integer fields and values keep their exact form} {
        r del h
        r hset h 7 a 007 b +7 c -0 d 0 e 9223372036854775807 f -9223372036854775808 g 9223372036854775808 h
        assert_encoding hashpack h
        assert_equal {a b c d e f g h} [r hmget h 7 007 +7 -0 0 9223372036854775807 -9223372036854775808 9223372036854775808]
        assert_equal {} [r hget h 07]
        r hset h n 127 m -129 p 007 q 1.0
        assert_equal {127 -129 007 1.0} [r hmget h n m p q]
        assert_equal 128 [r hincrby h n 1]
        assert_equal 0 [r hincrby h m 129]
        assert_equal 9223372036854775807 [r hincrby h m 9223372036854775807]
        assert_error {*overflow*} {r hincrby h m 1}
        assert_equal 3 [r hstrlen h p]
        r hset h e ""
        assert_equal {} [r hget h e]
        assert_equal 0 [r hstrlen h e]
        assert_encoding hashpack h
    }

    test {hashpack: conversions on the limits, field expiration and templates} {
        foreach k {h1 h2 h3 h4} { r del $k }
        r hset h1 a 1
        r hset h1 big [string repeat x 65]
        assert_encoding hashtable h1

        r config set hash-max-listpack-entries 4
        r hset h2 a 1 b 2 c 3 d 4
        assert_encoding hashpack h2
        r hset h2 e 5
        assert_encoding hashtable h2
        r config set hash-max-listpack-entries 512

        r hset h3 a 1 b 2
        r hexpire h3 100 FIELDS 1 a
        assert_encoding listpackex h3
        assert_equal {1 2} [r hmget h3 a b]
        r del h3
        r hset h3 a 1 b 2
        r hsetex h3 EX 100 FIELDS 1 c 3
        assert_encoding listpackex h3
        assert_equal {1 2 3} [r hmget h3 a b c]

        # The limits raised past what a hashpack holds: existing hashpacks go on
        # as listpacks, new small hashes are listpacks.
        r hset h4 a 1
        r config set hash-max-listpack-value 200
        assert_equal listpack [small_hash_encoding]
        r hset h4 b [string repeat y 150]
        assert_encoding listpack h4
        assert_equal 150 [r hstrlen h4 b]
        r del h4
        r hset h4 a 1
        assert_encoding listpack h4
        r config set hash-max-listpack-value 64

        # To a template and back.
        r config set hash-min-template-entries 2
        r del t1
        r hset t1 a 1
        assert_encoding hashpack t1
        r hset t1 b 2
        assert_encoding template-listpack t1
        assert_equal {1 2} [r hmget t1 a b]
        r config set hash-min-template-entries 0
        r hexpire t1 100 FIELDS 1 a
        assert_encoding listpackex t1
        assert_equal {1 2} [r hmget t1 a b]
    }

    # Run 'body', then put the configs these tests change back to this
    # block's values even if an assertion in 'body' failed, so one failure
    # doesn't spill into the tests after it.
    proc hpk_restoring_configs {body} {
        set code [catch {uplevel 1 $body} msg opts]
        r config set hash-hashpack-encoding yes
        r config set hash-max-listpack-value 64
        r config set hash-max-listpack-entries 512
        return -options $opts $msg
    }

    test {hashpack: HINCRBY converts the hash when the result outgrows hash-max-listpack-value} {
        hpk_restoring_configs {
            # Same encodings as a listpack gets, through the generic path.
            foreach {packed enc} {yes hashpack no listpack} {
                r config set hash-hashpack-encoding $packed
                r del h
                r config set hash-max-listpack-value 3
                r hset h f 998
                assert_encoding $enc h
                assert_equal 999 [r hincrby h f 1]
                assert_encoding $enc h
                assert_equal 1000 [r hincrby h f 1]
                assert_encoding hashtable h
                assert_equal 1000 [r hget h f]

                # A negative result counts its sign.
                r del h
                r hset h f -99
                assert_equal -100 [r hincrby h f -1]
                assert_encoding hashtable h

                # A field over the limit, written before the limit was lowered.
                r config set hash-max-listpack-value 64
                r del h
                r hset h longfield 1
                assert_encoding $enc h
                r config set hash-max-listpack-value 3
                assert_equal 2 [r hincrby h longfield 1]
                assert_encoding hashtable h
            }
        }
    }

    test {hashpack: HINCRBY converts the hash when hash-max-listpack-entries is lowered below its pairs} {
        hpk_restoring_configs {
            # An overwrite converts it too, as any write, the same as a
            # listpack's. At the limit it stays.
            foreach {packed enc} {yes hashpack no listpack} {
                r config set hash-hashpack-encoding $packed
                r config set hash-max-listpack-entries 512
                r del h
                r hset h a 1 b 2
                assert_encoding $enc h
                r config set hash-max-listpack-entries 2
                assert_equal 2 [r hincrby h a 1]
                assert_encoding $enc h
                r config set hash-max-listpack-entries 1
                assert_equal 3 [r hincrby h a 1]
                assert_encoding hashtable h
                assert_equal {3 2} [r hmget h a b]
            }
        }
    }

    test {hashpack: a full hashpack takes an overwrite and stays a hashpack} {
        hpk_restoring_configs {
            set pairs {}
            for {set i 0} {$i < 65535} {incr i} { lappend pairs f$i $i }
            r config set hash-max-listpack-entries 65535
            r del h
            r hset h {*}$pairs
            assert_encoding hashpack h
            assert_equal 0 [r hset h f0 changed f65534 also]
            assert_encoding hashpack h
            assert_equal 2 [r hincrby h f1 1]
            assert_encoding hashpack h
            assert_equal {changed 2 also} [r hmget h f0 f1 f65534]
            # A new field goes past hash-max-listpack-entries.
            assert_equal 1 [r hset h new 1]
            assert_encoding hashtable h
            assert_equal 65536 [r hlen h]

            # With the limit raised past what a hashpack holds, a new field makes
            # the full hashpack a listpack, and an overwrite still leaves it alone.
            r del h
            r hset h {*}$pairs
            assert_encoding hashpack h
            r config set hash-max-listpack-entries 70000
            assert_equal 0 [r hset h f2 changed]
            assert_encoding hashpack h
            assert_equal 1 [r hset h new 1]
            assert_encoding listpack h
            assert_equal {changed 1} [r hmget h f2 new]
            assert_equal 65536 [r hlen h]
            r del h
        }
    }

    test {hashpack: a DUMP payload carries RDB version 18 or later, the first with type 38} {
        r del h
        r hset h a 1
        set payload [r dump h]
        binary scan $payload c type
        assert_equal 38 $type
        # The payload ends with the 2-byte RDB version and an 8-byte CRC64.
        binary scan [string range $payload end-9 end-8] su ver
        assert {$ver >= 18}
    }

    test {hashpack: DEBUG RELOAD, DUMP/RESTORE and COPY keep the encoding and the contents} {
        r flushall
        r hset h{t} a 1 b hello 3 -4 "" empty
        set before [r hgetall h{t}]
        set digest [r debug digest-value h{t}]
        r debug reload
        assert_encoding hashpack h{t}
        assert_equal $before [r hgetall h{t}]
        set payload [r dump h{t}]
        binary scan $payload c type
        assert_equal 38 $type
        r restore h2 0 $payload
        assert_encoding hashpack h2
        assert_equal $before [r hgetall h2]
        r copy h{t} h3{t}
        assert_encoding hashpack h3{t}
        r hset h3{t} a changed
        assert_equal 1 [r hget h{t} a]
        assert_equal $digest [r debug digest-value h{t}]
    }

    test {hashpack: a listpack payload restores as a hashpack, and back with the config off} {
        r flushall
        r config set hash-hashpack-encoding no
        r hset lp a 1 b 2 c three
        assert_encoding listpack lp
        set lppayload [r dump lp]
        binary scan $lppayload c type
        assert_equal 16 $type
        r config set hash-hashpack-encoding yes
        r restore hp 0 $lppayload
        assert_encoding hashpack hp
        assert_equal [r hgetall lp] [r hgetall hp]
        set hppayload [r dump hp]
        r config set hash-hashpack-encoding no
        r restore lp2 0 $hppayload
        assert_encoding listpack lp2
        assert_equal [r hgetall lp] [r hgetall lp2]
        # Existing hashpacks keep working with the config off.
        r hset hp d 4
        assert_encoding hashpack hp
        assert_equal 4 [r hget hp d]
        r debug reload
        assert_encoding listpack hp
        assert_equal {1 2 three 4} [r hmget hp a b c d]
        r config set hash-hashpack-encoding yes
    }

    test {hashpack and templates: random commands keep the contents} {
        # Keys move between hashpack, template-listpack, template-array (a long
        # value), listpackex (a field TTL) and hashtable; the contents must
        # follow a reference through every move.
        r flushall
        r config set hash-min-template-entries 2
        array set ref {}
        set pool {a b c d e x y 1 2 007 -0}
        set seen {}
        for {set i 0} {$i < 3000} {incr i} {
            set k "tk:[expr {int(rand()*20)}]{t}"
            if {![info exists ref($k)]} { set ref($k) [dict create] }
            set f [lindex $pool [expr {int(rand()*[llength $pool])}]]
            switch [expr {int(rand()*7)}] {
                0 - 1 - 2 {
                    set v [expr {rand() < 0.05 ? [string repeat v 80] : [randstring 0 10 alpha]}]
                    r hset $k $f $v
                    dict set ref($k) $f $v
                }
                3 {
                    r hdel $k $f
                    dict unset ref($k) $f
                }
                4 {
                    if {[dict exists $ref($k) $f] && [string is integer -strict [dict get $ref($k) $f]]
                        && ![string match {0*} [dict get $ref($k) $f]]} {
                        dict set ref($k) $f [r hincrby $k $f 3]
                    } elseif {![dict exists $ref($k) $f]} {
                        dict set ref($k) $f [r hincrby $k $f 3]
                    }
                }
                5 {
                    if {[dict exists $ref($k) $f] && rand() < 0.3} {
                        r hexpire $k 100000 FIELDS 1 $f
                    }
                }
                6 {
                    if {rand() < 0.05} {
                        set k2 "tk:[expr {int(rand()*20)}]{t}"
                        # COPY leaves the destination alone when the source
                        # does not exist (an emptied hash).
                        if {$k2 ne $k && [r copy $k $k2 replace]} {
                            set ref($k2) $ref($k)
                        }
                    }
                }
            }
            lappend seen [r object encoding $k]
            assert_equal [lsort [dict keys $ref($k)]] [lsort [r hkeys $k]]
            foreach {fld val} [r hgetall $k] { assert_equal [dict get $ref($k) $fld] $val }
            if {$i % 1000 == 999} {
                r debug reload
                foreach key [array names ref] {
                    assert_equal [lsort [dict keys $ref($key)]] [lsort [r hkeys $key]]
                }
            }
        }
        r config set hash-min-template-entries 0
        # Every encoding was visited.
        foreach enc {hashpack template-listpack template-array listpackex hashtable} {
            assert {[lsearch $seen $enc] >= 0}
        }
    }

    test {hashpack: a DUMP payload keeps its fields reachable on another server} {
        r flushall
        set fields {}
        for {set i 0} {$i < 300} {incr i} { lappend fields "fld$i" "val$i" }
        r hset h {*}$fields
        set payload [r dump h]
        start_server {tags {"hash"}} {
            r restore h 0 $payload
            assert_encoding [small_hash_encoding] h
            for {set i 0} {$i < 300} {incr i} { assert_equal "val$i" [r hget h "fld$i"] }
            assert_equal {} [r hget h nosuch]
        }
    }
}
