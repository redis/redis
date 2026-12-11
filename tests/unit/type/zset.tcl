start_server {tags {"zset"}} {
    proc create_zset {key items} {
        r del $key
        foreach {score entry} $items {
            r zadd $key $score $entry
        }
    }

    test {Small ZSET_2 loads preserve signed zero when a long member needs a B+tree} {
        set old_limit [lindex [r config get zset-max-listpack-entries] 1]
        set longmember [string repeat L 65]
        foreach count {2 128 129} {
            foreach longscore {-1 1} {
                r del zero-source{t} zero-restored{t}
                r config set zset-max-listpack-entries 0
                r zadd zero-source{t} $longscore $longmember
                for {set i 1} {$i < $count} {incr i} {
                    r zadd zero-source{t} -0 [format m%03d $i]
                }
                set zero_expected [r zrange zero-source{t} 0 -1 withscores]
                set payload [r dump zero-source{t}]
                r config set zset-max-listpack-entries 128
                r restore zero-restored{t} 0 $payload
                assert_encoding btree zero-restored{t}
                assert_equal $zero_expected [r zrange zero-restored{t} 0 -1 withscores]
                assert_equal $payload [r dump zero-restored{t}]
            }
        }
        r config set zset-max-listpack-entries $old_limit
        r del zero-source{t} zero-restored{t}
    }

    test {Small ZSET_2 loads still select listpack after all members are known} {
        set old_limit [lindex [r config get zset-max-listpack-entries] 1]
        r del small-load-source{t} small-load-restored{t}
        r config set zset-max-listpack-entries 0
        r zadd small-load-source{t} 1 a 2 b 3 c
        set payload [r dump small-load-source{t}]
        r config set zset-max-listpack-entries 128
        r restore small-load-restored{t} 0 $payload
        assert_encoding [small_zset_encoding] small-load-restored{t}
        assert_equal {a 1 b 2 c 3} [r zrange small-load-restored{t} 0 -1 withscores]
        r config set zset-max-listpack-entries $old_limit
        r del small-load-source{t} small-load-restored{t}
    }

    # A helper function to verify either ZPOP* or ZMPOP* response.
    proc verify_pop_response {pop res zpop_expected_response zmpop_expected_response} {
        if {[string match "*ZM*" $pop]} {
            assert_equal $res $zmpop_expected_response
        } else {
            assert_equal $res $zpop_expected_response
        }
    }

    # A helper function to verify either ZPOP* or ZMPOP* response when given one input key.
    proc verify_zpop_response {rd pop key count zpop_expected_response zmpop_expected_response} {
        if {[string match "ZM*" $pop]} {
            lassign [split $pop "_"] pop where

            if {$count == 0} {
                set res [$rd $pop 1 $key $where]
            } else {
                set res [$rd $pop 1 $key $where COUNT $count]
            }
        } else {
            if {$count == 0} {
                set res [$rd $pop $key]
            } else {
                set res [$rd $pop $key $count]
            }
        }
        verify_pop_response $pop $res $zpop_expected_response $zmpop_expected_response
    }

    # A helper function to verify either BZPOP* or BZMPOP* response when given one input key.
    proc verify_bzpop_response {rd pop key timeout count bzpop_expected_response bzmpop_expected_response} {
        if {[string match "BZM*" $pop]} {
            lassign [split $pop "_"] pop where

            if {$count == 0} {
                $rd $pop $timeout 1 $key $where
            } else {
                $rd $pop $timeout 1 $key $where COUNT $count
            }
        } else {
            $rd $pop $key $timeout
        }
        verify_pop_response $pop [$rd read] $bzpop_expected_response $bzmpop_expected_response
    }

    # A helper function to verify either ZPOP* or ZMPOP* response when given two input keys.
    proc verify_bzpop_two_key_response {rd pop key key2 timeout count bzpop_expected_response bzmpop_expected_response} {
        if {[string match "BZM*" $pop]} {
            lassign [split $pop "_"] pop where

            if {$count == 0} {
                $rd $pop $timeout 2 $key $key2 $where
            } else {
                $rd $pop $timeout 2 $key $key2 $where COUNT $count
            }
        } else {
            $rd $pop $key $key2 $timeout
        }
        verify_pop_response $pop [$rd read] $bzpop_expected_response $bzmpop_expected_response
    }

    # A helper function to execute either BZPOP* or BZMPOP* with one input key.
    proc bzpop_command {rd pop key timeout} {
        if {[string match "BZM*" $pop]} {
            lassign [split $pop "_"] pop where
            $rd $pop $timeout 1 $key $where COUNT 1
        } else {
            $rd $pop $key $timeout
        }
    }

    # A helper function to verify nil response in readraw base on RESP version.
    proc verify_nil_response {resp nil_response} {
        if {$resp == 2} {
            assert_equal $nil_response {*-1}
        } elseif {$resp == 3} {
            assert_equal $nil_response {_}
        }
    }

    # A helper function to verify zset score response in readraw base on RESP version.
    proc verify_score_response {rd resp score} {
        if {$resp == 2} {
            assert_equal [$rd read] {$1}
            assert_equal [$rd read] $score
        } elseif {$resp == 3} {
            assert_equal [$rd read] ",$score"
        }
    }

    proc basics {encoding} {
        set original_max_entries [lindex [r config get zset-max-ziplist-entries] 1]
        set original_max_value [lindex [r config get zset-max-ziplist-value] 1]
        set original_packed [lindex [r config get zset-hashpack-encoding] 1]
        if {$encoding == "listpack" || $encoding == "hashpack"} {
            r config set zset-max-ziplist-entries 128
            r config set zset-max-ziplist-value 64
            r config set zset-hashpack-encoding [expr {$encoding eq "hashpack" ? "yes" : "no"}]
        } elseif {$encoding == "btree"} {
            r config set zset-max-ziplist-entries 0
            r config set zset-max-ziplist-value 0
        } else {
            puts "Unknown sorted set encoding"
            exit
        }

        test "Check encoding - $encoding" {
            r del ztmp
            r zadd ztmp 10 x
            assert_encoding $encoding ztmp
        }

        test "ZSET basic ZADD and score update - $encoding" {
            r del ztmp
            r zadd ztmp 10 x
            r zadd ztmp 20 y
            r zadd ztmp 30 z
            assert_equal {x y z} [r zrange ztmp 0 -1]

            r zadd ztmp 1 y
            assert_equal {y x z} [r zrange ztmp 0 -1]
        }

        test "ZSET element can't be set to NaN with ZADD - $encoding" {
            assert_error "*not*float*" {r zadd myzset nan abc}
        }

        test "ZSET element can't be set to NaN with ZINCRBY - $encoding" {
            assert_error "*not*float*" {r zincrby myzset nan abc}
        }

        test "ZADD with options syntax error with incomplete pair - $encoding" {
            r del ztmp
            catch {r zadd ztmp xx 10 x 20} err
            set err
        } {ERR*}

        test "ZADD XX option without key - $encoding" {
            r del ztmp
            assert {[r zadd ztmp xx 10 x] == 0}
            assert {[r type ztmp] eq {none}}
        }

        test "ZADD XX existing key - $encoding" {
            r del ztmp
            r zadd ztmp 10 x
            assert {[r zadd ztmp xx 20 y] == 0}
            assert {[r zcard ztmp] == 1}
        }

        test "ZADD XX returns the number of elements actually added - $encoding" {
            r del ztmp
            r zadd ztmp 10 x
            set retval [r zadd ztmp 10 x 20 y 30 z]
            assert {$retval == 2}
        }

        test "ZADD XX updates existing elements score - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            r zadd ztmp xx 5 foo 11 x 21 y 40 zap
            assert {[r zcard ztmp] == 3}
            assert {[r zscore ztmp x] == 11}
            assert {[r zscore ztmp y] == 21}
        }

        test "ZADD GT updates existing elements when new scores are greater - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            assert {[r zadd ztmp gt ch 5 foo 11 x 21 y 29 z] == 3}
            assert {[r zcard ztmp] == 4}
            assert {[r zscore ztmp x] == 11}
            assert {[r zscore ztmp y] == 21}
            assert {[r zscore ztmp z] == 30}
        }

        test "ZADD LT updates existing elements when new scores are lower - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            assert {[r zadd ztmp lt ch 5 foo 11 x 21 y 29 z] == 2}
            assert {[r zcard ztmp] == 4}
            assert {[r zscore ztmp x] == 10}
            assert {[r zscore ztmp y] == 20}
            assert {[r zscore ztmp z] == 29}
        }

        test "ZADD GT XX updates existing elements when new scores are greater and skips new elements - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            assert {[r zadd ztmp gt xx ch 5 foo 11 x 21 y 29 z] == 2}
            assert {[r zcard ztmp] == 3}
            assert {[r zscore ztmp x] == 11}
            assert {[r zscore ztmp y] == 21}
            assert {[r zscore ztmp z] == 30}
        }

        test "ZADD LT XX updates existing elements when new scores are lower and skips new elements - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            assert {[r zadd ztmp lt xx ch 5 foo 11 x 21 y 29 z] == 1}
            assert {[r zcard ztmp] == 3}
            assert {[r zscore ztmp x] == 10}
            assert {[r zscore ztmp y] == 20}
            assert {[r zscore ztmp z] == 29}
        }

        test "ZADD XX and NX are not compatible - $encoding" {
            r del ztmp
            catch {r zadd ztmp xx nx 10 x} err
            set err
        } {ERR*}

        test "ZADD NX with non existing key - $encoding" {
            r del ztmp
            r zadd ztmp nx 10 x 20 y 30 z
            assert {[r zcard ztmp] == 3}
        }

        test "ZADD NX only add new elements without updating old ones - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            assert {[r zadd ztmp nx 11 x 21 y 100 a 200 b] == 2}
            assert {[r zscore ztmp x] == 10}
            assert {[r zscore ztmp y] == 20}
            assert {[r zscore ztmp a] == 100}
            assert {[r zscore ztmp b] == 200}
        }

        test "ZADD GT and NX are not compatible - $encoding" {
            r del ztmp
            catch {r zadd ztmp gt nx 10 x} err
            set err
        } {ERR*}

        test "ZADD LT and NX are not compatible - $encoding" {
            r del ztmp
            catch {r zadd ztmp lt nx 10 x} err
            set err
        } {ERR*}

        test "ZADD LT and GT are not compatible - $encoding" {
            r del ztmp
            catch {r zadd ztmp lt gt 10 x} err
            set err
        } {ERR*}

        test "ZADD INCR LT/GT replies with nill if score not updated - $encoding" {
            r del ztmp
            r zadd ztmp 28 x
            assert {[r zadd ztmp lt incr 1 x] eq {}}
            assert {[r zscore ztmp x] == 28}
            assert {[r zadd ztmp gt incr -1 x] eq {}}
            assert {[r zscore ztmp x] == 28}
        }

        test "ZADD INCR LT/GT with inf - $encoding" {
            r del ztmp
            r zadd ztmp +inf x -inf y

            assert {[r zadd ztmp lt incr 1 x] eq {}}
            assert {[r zscore ztmp x] == inf}
            assert {[r zadd ztmp gt incr -1 x] eq {}}
            assert {[r zscore ztmp x] == inf}
            assert {[r zadd ztmp lt incr -1 x] eq {}}
            assert {[r zscore ztmp x] == inf}
            assert {[r zadd ztmp gt incr 1 x] eq {}}
            assert {[r zscore ztmp x] == inf}

            assert {[r zadd ztmp lt incr 1 y] eq {}}
            assert {[r zscore ztmp y] == -inf}
            assert {[r zadd ztmp gt incr -1 y] eq {}}
            assert {[r zscore ztmp y] == -inf}
            assert {[r zadd ztmp lt incr -1 y] eq {}}
            assert {[r zscore ztmp y] == -inf}
            assert {[r zadd ztmp gt incr 1 y] eq {}}
            assert {[r zscore ztmp y] == -inf}
        }

        test "ZADD INCR works like ZINCRBY - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            r zadd ztmp INCR 15 x
            assert {[r zscore ztmp x] == 25}
        }

        test "ZADD INCR works with a single score-element pair - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            catch {r zadd ztmp INCR 15 x 10 y} err
            set err
        } {ERR*}

        test "ZADD CH option changes return value to all changed elements - $encoding" {
            r del ztmp
            r zadd ztmp 10 x 20 y 30 z
            assert {[r zadd ztmp 11 x 21 y 30 z] == 0}
            assert {[r zadd ztmp ch 12 x 22 y 30 z] == 2}
        }

        test "ZINCRBY calls leading to NaN result in error - $encoding" {
            r zincrby myzset +inf abc
            assert_error "*NaN*" {r zincrby myzset -inf abc}
        }

        test "ZINCRBY accepts hexadecimal inputs - $encoding" {
            r del zhexa

            # Add some hexadecimal values to the sorted set 'zhexa'
            r zadd zhexa 0x0p+0 "zero"
            r zadd zhexa 0x1p+0 "one"

            # Increment them
            # 0 + 0 = 0
            r zincrby zhexa 0x0p+0 "zero"
            # 1 + 1 = 2
            r zincrby zhexa 0x1p+0 "one"

            assert_equal 0 [r zscore zhexa "zero"]
            assert_equal 2 [r zscore zhexa "one"]
        }

        test "ZINCRBY against invalid incr value - $encoding" {
            r del zincr
            r zadd zincr 1 "one"
            assert_error "*value is not a valid*" {r zincrby zincr v "one"}
            assert_error "*value is not a valid float" {r zincrby zincr 23456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789123456789 "one"}
        }

        test "ZADD - Variadic version base case - $encoding" {
            r del myzset
            list [r zadd myzset 10 a 20 b 30 c] [r zrange myzset 0 -1 withscores]
        } {3 {a 10 b 20 c 30}}

        test "ZADD - Return value is the number of actually added items - $encoding" {
            list [r zadd myzset 5 x 20 b 30 c] [r zrange myzset 0 -1 withscores]
        } {1 {x 5 a 10 b 20 c 30}}

        test "ZADD - Variadic version does not add nothing on single parsing err - $encoding" {
            r del myzset
            catch {r zadd myzset 10 a 20 b 30.badscore c} e
            assert_match {*ERR*not*float*} $e
            r exists myzset
        } {0}

        test "ZADD - Variadic version will raise error on missing arg - $encoding" {
            r del myzset
            catch {r zadd myzset 10 a 20 b 30 c 40} e
            assert_match {*ERR*syntax*} $e
        }

        test "ZINCRBY does not work variadic even if shares ZADD implementation - $encoding" {
            r del myzset
            catch {r zincrby myzset 10 a 20 b 30 c} e
            assert_match {*ERR*wrong*number*arg*} $e
        }

        test "ZCARD basics - $encoding" {
            r del ztmp
            r zadd ztmp 10 a 20 b 30 c
            assert_equal 3 [r zcard ztmp]
            assert_equal 0 [r zcard zdoesntexist]
        }

        test "ZREM removes key after last element is removed - $encoding" {
            r del ztmp
            r zadd ztmp 10 x
            r zadd ztmp 20 y

            assert_equal 1 [r exists ztmp]
            assert_equal 0 [r zrem ztmp z]
            assert_equal 1 [r zrem ztmp y]
            assert_equal 1 [r zrem ztmp x]
            assert_equal 0 [r exists ztmp]
        }

        test "ZREM variadic version - $encoding" {
            r del ztmp
            r zadd ztmp 10 a 20 b 30 c
            assert_equal 2 [r zrem ztmp x y a b k]
            assert_equal 0 [r zrem ztmp foo bar]
            assert_equal 1 [r zrem ztmp c]
            r exists ztmp
        } {0}

        test "ZREM variadic version -- remove elements after key deletion - $encoding" {
            r del ztmp
            r zadd ztmp 10 a 20 b 30 c
            r zrem ztmp a b c d e f g
        } {3}

        test "ZRANGE basics - $encoding" {
            r del ztmp
            r zadd ztmp 1 a
            r zadd ztmp 2 b
            r zadd ztmp 3 c
            r zadd ztmp 4 d

            assert_equal {a b c d} [r zrange ztmp 0 -1]
            assert_equal {a b c} [r zrange ztmp 0 -2]
            assert_equal {b c d} [r zrange ztmp 1 -1]
            assert_equal {b c} [r zrange ztmp 1 -2]
            assert_equal {c d} [r zrange ztmp -2 -1]
            assert_equal {c} [r zrange ztmp -2 -2]

            # out of range start index
            assert_equal {a b c} [r zrange ztmp -5 2]
            assert_equal {a b} [r zrange ztmp -5 1]
            assert_equal {} [r zrange ztmp 5 -1]
            assert_equal {} [r zrange ztmp 5 -2]

            # out of range end index
            assert_equal {a b c d} [r zrange ztmp 0 5]
            assert_equal {b c d} [r zrange ztmp 1 5]
            assert_equal {} [r zrange ztmp 0 -5]
            assert_equal {} [r zrange ztmp 1 -5]

            # withscores
            assert_equal {a 1 b 2 c 3 d 4} [r zrange ztmp 0 -1 withscores]
        }

        test "ZREVRANGE basics - $encoding" {
            r del ztmp
            r zadd ztmp 1 a
            r zadd ztmp 2 b
            r zadd ztmp 3 c
            r zadd ztmp 4 d

            assert_equal {d c b a} [r zrevrange ztmp 0 -1]
            assert_equal {d c b} [r zrevrange ztmp 0 -2]
            assert_equal {c b a} [r zrevrange ztmp 1 -1]
            assert_equal {c b} [r zrevrange ztmp 1 -2]
            assert_equal {b a} [r zrevrange ztmp -2 -1]
            assert_equal {b} [r zrevrange ztmp -2 -2]

            # out of range start index
            assert_equal {d c b} [r zrevrange ztmp -5 2]
            assert_equal {d c} [r zrevrange ztmp -5 1]
            assert_equal {} [r zrevrange ztmp 5 -1]
            assert_equal {} [r zrevrange ztmp 5 -2]

            # out of range end index
            assert_equal {d c b a} [r zrevrange ztmp 0 5]
            assert_equal {c b a} [r zrevrange ztmp 1 5]
            assert_equal {} [r zrevrange ztmp 0 -5]
            assert_equal {} [r zrevrange ztmp 1 -5]

            # withscores
            assert_equal {d 4 c 3 b 2 a 1} [r zrevrange ztmp 0 -1 withscores]
        }

        test "ZRANK/ZREVRANK basics - $encoding" {
            set nullres {$-1}
            if {$::force_resp3} {
                set nullres {_}
            }
            r del zranktmp
            r zadd zranktmp 10 x
            r zadd zranktmp 20 y
            r zadd zranktmp 30 z
            assert_equal 0 [r zrank zranktmp x]
            assert_equal 1 [r zrank zranktmp y]
            assert_equal 2 [r zrank zranktmp z]
            assert_equal 2 [r zrevrank zranktmp x]
            assert_equal 1 [r zrevrank zranktmp y]
            assert_equal 0 [r zrevrank zranktmp z]
            r readraw 1
            assert_equal $nullres [r zrank zranktmp foo]
            assert_equal $nullres [r zrevrank zranktmp foo]
            r readraw 0

            # withscore
            set nullres {*-1}
            if {$::force_resp3} {
                set nullres {_}
            }
            assert_equal {0 10} [r zrank zranktmp x withscore]
            assert_equal {1 20} [r zrank zranktmp y withscore]
            assert_equal {2 30} [r zrank zranktmp z withscore]
            assert_equal {2 10} [r zrevrank zranktmp x withscore]
            assert_equal {1 20} [r zrevrank zranktmp y withscore]
            assert_equal {0 30} [r zrevrank zranktmp z withscore]
            r readraw 1
            assert_equal $nullres [r zrank zranktmp foo withscore]
            assert_equal $nullres [r zrevrank zranktmp foo withscore]
            r readraw 0
        }

        test "ZRANK - after deletion - $encoding" {
            r zrem zranktmp y
            assert_equal 0 [r zrank zranktmp x]
            assert_equal 1 [r zrank zranktmp z]
            assert_equal {0 10} [r zrank zranktmp x withscore]
            assert_equal {1 30} [r zrank zranktmp z withscore]
        }

        test "ZINCRBY - can create a new sorted set - $encoding" {
            r del zset
            r zincrby zset 1 foo
            assert_equal {foo} [r zrange zset 0 -1]
            assert_equal 1 [r zscore zset foo]
        }

        test "ZINCRBY - increment and decrement - $encoding" {
            r zincrby zset 2 foo
            r zincrby zset 1 bar
            assert_equal {bar foo} [r zrange zset 0 -1]

            r zincrby zset 10 bar
            r zincrby zset -5 foo
            r zincrby zset -5 bar
            assert_equal {foo bar} [r zrange zset 0 -1]

            assert_equal -2 [r zscore zset foo]
            assert_equal  6 [r zscore zset bar]
        }

        test "ZINCRBY return value - $encoding" {
            r del ztmp
            set retval [r zincrby ztmp 1.0 x]
            assert {$retval == 1.0}
        }

        proc create_default_zset {} {
            create_zset zset {-inf a 1 b 2 c 3 d 4 e 5 f +inf g}
        }

        proc create_long_zset {key length} {
            r del $key
            for {set i 0} {$i < $length} {incr i 1} {
                r zadd $key $i i$i
            }
        }

        test "ZRANGEBYSCORE/ZREVRANGEBYSCORE/ZCOUNT basics - $encoding" {
            create_default_zset

            # inclusive range
            assert_equal {a b c} [r zrangebyscore zset -inf 2]
            assert_equal {b c d} [r zrangebyscore zset 0 3]
            assert_equal {d e f} [r zrangebyscore zset 3 6]
            assert_equal {e f g} [r zrangebyscore zset 4 +inf]
            assert_equal {c b a} [r zrevrangebyscore zset 2 -inf]
            assert_equal {d c b} [r zrevrangebyscore zset 3 0]
            assert_equal {f e d} [r zrevrangebyscore zset 6 3]
            assert_equal {g f e} [r zrevrangebyscore zset +inf 4]
            assert_equal 3 [r zcount zset 0 3]
            assert_equal 7 [r zcount zset -inf +inf]
            assert_equal 6 [r zcount zset (-inf +inf]
            assert_equal 6 [r zcount zset -inf (+inf]
            assert_equal 5 [r zcount zset (-inf (+inf]

            # exclusive range
            assert_equal {b}   [r zrangebyscore zset (-inf (2]
            assert_equal {b c} [r zrangebyscore zset (0 (3]
            assert_equal {e f} [r zrangebyscore zset (3 (6]
            assert_equal {f}   [r zrangebyscore zset (4 (+inf]
            assert_equal {b}   [r zrevrangebyscore zset (2 (-inf]
            assert_equal {c b} [r zrevrangebyscore zset (3 (0]
            assert_equal {f e} [r zrevrangebyscore zset (6 (3]
            assert_equal {f}   [r zrevrangebyscore zset (+inf (4]
            assert_equal 2 [r zcount zset (0 (3]

            # test empty ranges
            r zrem zset a
            r zrem zset g

            # inclusive
            assert_equal {} [r zrangebyscore zset 4 2]
            assert_equal {} [r zrangebyscore zset 6 +inf]
            assert_equal {} [r zrangebyscore zset -inf -6]
            assert_equal {} [r zrevrangebyscore zset +inf 6]
            assert_equal {} [r zrevrangebyscore zset -6 -inf]

            # exclusive
            assert_equal {} [r zrangebyscore zset (4 (2]
            assert_equal {} [r zrangebyscore zset 2 (2]
            assert_equal {} [r zrangebyscore zset (2 2]
            assert_equal {} [r zrangebyscore zset (6 (+inf]
            assert_equal {} [r zrangebyscore zset (-inf (-6]
            assert_equal {} [r zrevrangebyscore zset (+inf (6]
            assert_equal {} [r zrevrangebyscore zset (-6 (-inf]

            # empty inner range
            assert_equal {} [r zrangebyscore zset 2.4 2.6]
            assert_equal {} [r zrangebyscore zset (2.4 2.6]
            assert_equal {} [r zrangebyscore zset 2.4 (2.6]
            assert_equal {} [r zrangebyscore zset (2.4 (2.6]
        }

        test "ZRANGEBYSCORE with WITHSCORES - $encoding" {
            create_default_zset
            assert_equal {b 1 c 2 d 3} [r zrangebyscore zset 0 3 withscores]
            assert_equal {d 3 c 2 b 1} [r zrevrangebyscore zset 3 0 withscores]
        }

        test "ZRANGEBYSCORE with LIMIT - $encoding" {
            create_default_zset
            assert_equal {b c}   [r zrangebyscore zset 0 10 LIMIT 0 2]
            assert_equal {d e f} [r zrangebyscore zset 0 10 LIMIT 2 3]
            assert_equal {d e f} [r zrangebyscore zset 0 10 LIMIT 2 10]
            assert_equal {}      [r zrangebyscore zset 0 10 LIMIT 20 10]
            assert_equal {}      [r zrangebyscore zset 0 10 LIMIT -1 2]
            assert_equal {f e}   [r zrevrangebyscore zset 10 0 LIMIT 0 2]
            assert_equal {d c b} [r zrevrangebyscore zset 10 0 LIMIT 2 3]
            assert_equal {d c b} [r zrevrangebyscore zset 10 0 LIMIT 2 10]
            assert_equal {}      [r zrevrangebyscore zset 10 0 LIMIT 20 10]
            assert_equal {}      [r zrevrangebyscore zset 10 0 LIMIT -1 2]
            # zrangebyscore uses different logic when offset > ZSKIPLIST_MAX_SEARCH
            create_long_zset zset 30
            assert_equal {i12 i13 i14} [r zrangebyscore zset 0 20 LIMIT 12 3]
            assert_equal {i14 i15}     [r zrangebyscore zset 0 20 LIMIT 14 2]
            assert_equal {i19 i20 i21} [r zrangebyscore zset 0 30 LIMIT 19 3]
            assert_equal {i29}         [r zrangebyscore zset 10 30 LIMIT 19 2]
            assert_equal {}            [r zrangebyscore zset 0 20 LIMIT -1 3]
            assert_equal {i17 i16 i15} [r zrevrangebyscore zset 30 10 LIMIT 12 3]
            assert_equal {i6 i5}       [r zrevrangebyscore zset 20 0 LIMIT 14 2]
            assert_equal {i2 i1 i0}    [r zrevrangebyscore zset 20 0 LIMIT 18 5]
            assert_equal {i0}          [r zrevrangebyscore zset 20 0 LIMIT 20 5]
            assert_equal {}            [r zrevrangebyscore zset 30 10 LIMIT -1 3]
        }

        test "ZRANGEBYSCORE with LIMIT and WITHSCORES - $encoding" {
            create_default_zset
            assert_equal {e 4 f 5} [r zrangebyscore zset 2 5 LIMIT 2 3 WITHSCORES]
            assert_equal {d 3 c 2} [r zrevrangebyscore zset 5 2 LIMIT 2 3 WITHSCORES]
            assert_equal {} [r zrangebyscore zset 2 5 LIMIT 12 13 WITHSCORES]
        }

        test "ZRANGEBYSCORE with non-value min or max - $encoding" {
            assert_error "*not*float*" {r zrangebyscore fooz str 1}
            assert_error "*not*float*" {r zrangebyscore fooz 1 str}
            assert_error "*not*float*" {r zrangebyscore fooz 1 NaN}
        }

        proc create_default_lex_zset {} {
            create_zset zset {0 alpha 0 bar 0 cool 0 down
                              0 elephant 0 foo 0 great 0 hill
                              0 omega}
        }

        proc create_long_lex_zset {} {
            create_zset zset {0 alpha 0 bar 0 cool 0 down
                              0 elephant 0 foo 0 great 0 hill
                              0 island 0 jacket 0 key 0 lip 
                              0 max 0 null 0 omega 0 point
                              0 query 0 result 0 sea 0 tree}
        }

        test "ZRANGEBYLEX/ZREVRANGEBYLEX/ZLEXCOUNT basics - $encoding" {
            create_default_lex_zset

            # inclusive range
            assert_equal {alpha bar cool} [r zrangebylex zset - \[cool]
            assert_equal {bar cool down} [r zrangebylex zset \[bar \[down]
            assert_equal {great hill omega} [r zrangebylex zset \[g +]
            assert_equal {cool bar alpha} [r zrevrangebylex zset \[cool -]
            assert_equal {down cool bar} [r zrevrangebylex zset \[down \[bar]
            assert_equal {omega hill great foo elephant down} [r zrevrangebylex zset + \[d]
            assert_equal 3 [r zlexcount zset \[ele \[h]

            # exclusive range
            assert_equal {alpha bar} [r zrangebylex zset - (cool]
            assert_equal {cool} [r zrangebylex zset (bar (down]
            assert_equal {hill omega} [r zrangebylex zset (great +]
            assert_equal {bar alpha} [r zrevrangebylex zset (cool -]
            assert_equal {cool} [r zrevrangebylex zset (down (bar]
            assert_equal {omega hill} [r zrevrangebylex zset + (great]
            assert_equal 2 [r zlexcount zset (ele (great]

            # inclusive and exclusive
            assert_equal {} [r zrangebylex zset (az (b]
            assert_equal {} [r zrangebylex zset (z +]
            assert_equal {} [r zrangebylex zset - \[aaaa]
            assert_equal {} [r zrevrangebylex zset \[elez \[elex]
            assert_equal {} [r zrevrangebylex zset (hill (omega]
        }

        test "ZLEXCOUNT advanced - $encoding" {
            create_default_lex_zset

            assert_equal 9 [r zlexcount zset - +]
            assert_equal 0 [r zlexcount zset + -]
            assert_equal 0 [r zlexcount zset + \[c]
            assert_equal 0 [r zlexcount zset \[c -]
            assert_equal 8 [r zlexcount zset \[bar +]
            assert_equal 5 [r zlexcount zset \[bar \[foo]
            assert_equal 4 [r zlexcount zset \[bar (foo]
            assert_equal 4 [r zlexcount zset (bar \[foo]
            assert_equal 3 [r zlexcount zset (bar (foo]
            assert_equal 5 [r zlexcount zset - (foo]
            assert_equal 1 [r zlexcount zset (maxstring +]
        }

        test "ZRANGEBYLEX with LIMIT - $encoding" {
            create_default_lex_zset
            assert_equal {alpha bar} [r zrangebylex zset - \[cool LIMIT 0 2]
            assert_equal {bar cool} [r zrangebylex zset - \[cool LIMIT 1 2]
            assert_equal {} [r zrangebylex zset \[bar \[down LIMIT 0 0]
            assert_equal {} [r zrangebylex zset \[bar \[down LIMIT 2 0]
            assert_equal {bar} [r zrangebylex zset \[bar \[down LIMIT 0 1]
            assert_equal {cool} [r zrangebylex zset \[bar \[down LIMIT 1 1]
            assert_equal {bar cool down} [r zrangebylex zset \[bar \[down LIMIT 0 100]
            assert_equal {} [r zrangebylex zset - \[cool LIMIT -1 2]
            assert_equal {omega hill great foo elephant} [r zrevrangebylex zset + \[d LIMIT 0 5]
            assert_equal {omega hill great foo} [r zrevrangebylex zset + \[d LIMIT 0 4]
            assert_equal {great foo elephant} [r zrevrangebylex zset + \[d LIMIT 2 3]
            assert_equal {} [r zrevrangebylex zset + \[d LIMIT -1 5]
            # zrangebylex uses different logic when offset > ZSKIPLIST_MAX_SEARCH
            create_long_lex_zset
            assert_equal {max null} [r zrangebylex zset - \[tree LIMIT 12 2]
            assert_equal {point query} [r zrangebylex zset - \[tree LIMIT 15 2]
            assert_equal {} [r zrangebylex zset \[max \[tree LIMIT 10 0]
            assert_equal {} [r zrangebylex zset \[max \[tree LIMIT 12 0]
            assert_equal {max} [r zrangebylex zset \[max \[null LIMIT 0 1]
            assert_equal {null} [r zrangebylex zset \[max \[null LIMIT 1 1]
            assert_equal {max null omega point} [r zrangebylex zset \[max \[point LIMIT 0 100]
            assert_equal {} [r zrangebylex zset - \[tree LIMIT -1 2]
            assert_equal {tree sea result query point} [r zrevrangebylex zset + \[o LIMIT 0 5]
            assert_equal {tree sea result query} [r zrevrangebylex zset + \[o LIMIT 0 4]
            assert_equal {omega null max lip} [r zrevrangebylex zset + \[l LIMIT 5 4]
            assert_equal {elephant down} [r zrevrangebylex zset + \[a LIMIT 15 2]
            assert_equal {bar alpha} [r zrevrangebylex zset + - LIMIT 18 6]
            assert_equal {hill great foo} [r zrevrangebylex zset + \[c LIMIT 12 3]
            assert_equal {} [r zrevrangebylex zset + \[o LIMIT -1 5]
        }

        test "ZRANGEBYLEX/ZLEXCOUNT/ZREMRANGEBYLEX with integer members - $encoding" {
            # Members that look like integers are stored as integers in a
            # listpack, but lex ranges must still compare them as strings.
            create_zset zset {0 1 0 10 0 2 0 -5 0 007 0 1a
                              0 9223372036854775807 0 -9223372036854775808}
            assert_encoding $encoding zset
            assert_equal {-5 -9223372036854775808 007 1 10 1a 2 9223372036854775807} [r zrange zset 0 -1]

            assert_equal {1 10 1a 2} [r zrangebylex zset \[1 \[2]
            assert_equal {10 1a} [r zrangebylex zset (1 (2]
            assert_equal {2 1a 10 1} [r zrevrangebylex zset \[2 \[1]
            assert_equal {-5 -9223372036854775808 007} [r zrangebylex zset - (1]
            assert_equal {-5 -9223372036854775808} [r zrangebylex zset - (0]
            assert_equal {9223372036854775807} [r zrangebylex zset \[9 +]
            assert_equal {-9223372036854775808 007} [r zrangebylex zset \[-9223372036854775808 \[007]
            assert_equal 4 [r zlexcount zset \[1 \[2]
            assert_equal 6 [r zlexcount zset (-5 (9223372036854775807]

            assert_equal 3 [r zremrangebylex zset \[10 \[2]
            assert_equal {-5 -9223372036854775808 007 1 9223372036854775807} [r zrange zset 0 -1]
        }

        test "ZRANGEBYLEX with invalid lex range specifiers - $encoding" {
            assert_error "*not*string*" {r zrangebylex fooz foo bar}
            assert_error "*not*string*" {r zrangebylex fooz \[foo bar}
            assert_error "*not*string*" {r zrangebylex fooz foo \[bar}
            assert_error "*not*string*" {r zrangebylex fooz +x \[bar}
            assert_error "*not*string*" {r zrangebylex fooz -x \[bar}
        }

        test "ZREMRANGEBYSCORE basics - $encoding" {
            proc remrangebyscore {min max} {
                create_zset zset {1 a 2 b 3 c 4 d 5 e}
                assert_equal 1 [r exists zset]
                r zremrangebyscore zset $min $max
            }

            # inner range
            assert_equal 3 [remrangebyscore 2 4]
            assert_equal {a e} [r zrange zset 0 -1]

            # start underflow
            assert_equal 1 [remrangebyscore -10 1]
            assert_equal {b c d e} [r zrange zset 0 -1]

            # end overflow
            assert_equal 1 [remrangebyscore 5 10]
            assert_equal {a b c d} [r zrange zset 0 -1]

            # switch min and max
            assert_equal 0 [remrangebyscore 4 2]
            assert_equal {a b c d e} [r zrange zset 0 -1]

            # -inf to mid
            assert_equal 3 [remrangebyscore -inf 3]
            assert_equal {d e} [r zrange zset 0 -1]

            # mid to +inf
            assert_equal 3 [remrangebyscore 3 +inf]
            assert_equal {a b} [r zrange zset 0 -1]

            # -inf to +inf
            assert_equal 5 [remrangebyscore -inf +inf]
            assert_equal {} [r zrange zset 0 -1]

            # exclusive min
            assert_equal 4 [remrangebyscore (1 5]
            assert_equal {a} [r zrange zset 0 -1]
            assert_equal 3 [remrangebyscore (2 5]
            assert_equal {a b} [r zrange zset 0 -1]

            # exclusive max
            assert_equal 4 [remrangebyscore 1 (5]
            assert_equal {e} [r zrange zset 0 -1]
            assert_equal 3 [remrangebyscore 1 (4]
            assert_equal {d e} [r zrange zset 0 -1]

            # exclusive min and max
            assert_equal 3 [remrangebyscore (1 (5]
            assert_equal {a e} [r zrange zset 0 -1]

            # destroy when empty
            assert_equal 5 [remrangebyscore 1 5]
            assert_equal 0 [r exists zset]
        }

        test "ZREMRANGEBYSCORE with non-value min or max - $encoding" {
            assert_error "*not*float*" {r zremrangebyscore fooz str 1}
            assert_error "*not*float*" {r zremrangebyscore fooz 1 str}
            assert_error "*not*float*" {r zremrangebyscore fooz 1 NaN}
        }

        test "ZREMRANGEBYRANK basics - $encoding" {
            proc remrangebyrank {min max} {
                create_zset zset {1 a 2 b 3 c 4 d 5 e}
                assert_equal 1 [r exists zset]
                r zremrangebyrank zset $min $max
            }

            # inner range
            assert_equal 3 [remrangebyrank 1 3]
            assert_equal {a e} [r zrange zset 0 -1]

            # start underflow
            assert_equal 1 [remrangebyrank -10 0]
            assert_equal {b c d e} [r zrange zset 0 -1]

            # start overflow
            assert_equal 0 [remrangebyrank 10 -1]
            assert_equal {a b c d e} [r zrange zset 0 -1]

            # end underflow
            assert_equal 0 [remrangebyrank 0 -10]
            assert_equal {a b c d e} [r zrange zset 0 -1]

            # end overflow
            assert_equal 5 [remrangebyrank 0 10]
            assert_equal {} [r zrange zset 0 -1]

            # destroy when empty
            assert_equal 5 [remrangebyrank 0 4]
            assert_equal 0 [r exists zset]
        }

        test "ZREMRANGEBYLEX basics - $encoding" {
            proc remrangebylex {min max} {
                create_default_lex_zset
                assert_equal 1 [r exists zset]
                r zremrangebylex zset $min $max
            }

            # inclusive range
            assert_equal 3 [remrangebylex - \[cool]
            assert_equal {down elephant foo great hill omega} [r zrange zset 0 -1]
            assert_equal 3 [remrangebylex \[bar \[down]
            assert_equal {alpha elephant foo great hill omega} [r zrange zset 0 -1]
            assert_equal 3 [remrangebylex \[g +]
            assert_equal {alpha bar cool down elephant foo} [r zrange zset 0 -1]
            assert_equal 6 [r zcard zset]

            # exclusive range
            assert_equal 2 [remrangebylex - (cool]
            assert_equal {cool down elephant foo great hill omega} [r zrange zset 0 -1]
            assert_equal 1 [remrangebylex (bar (down]
            assert_equal {alpha bar down elephant foo great hill omega} [r zrange zset 0 -1]
            assert_equal 2 [remrangebylex (great +]
            assert_equal {alpha bar cool down elephant foo great} [r zrange zset 0 -1]
            assert_equal 7 [r zcard zset]

            # inclusive and exclusive
            assert_equal 0 [remrangebylex (az (b]
            assert_equal {alpha bar cool down elephant foo great hill omega} [r zrange zset 0 -1]
            assert_equal 0 [remrangebylex (z +]
            assert_equal {alpha bar cool down elephant foo great hill omega} [r zrange zset 0 -1]
            assert_equal 0 [remrangebylex - \[aaaa]
            assert_equal {alpha bar cool down elephant foo great hill omega} [r zrange zset 0 -1]
            assert_equal 9 [r zcard zset]

            # destroy when empty
            assert_equal 9 [remrangebylex - +]
            assert_equal 0 [r zcard zset]
            assert_equal 0 [r exists zset]
        }

        test "ZUNIONSTORE against non-existing key doesn't set destination - $encoding" {
            r del zseta{t}
            assert_equal 0 [r zunionstore dst_key{t} 1 zseta{t}]
            assert_equal 0 [r exists dst_key{t}]
        }

        test "ZUNION/ZINTER/ZINTERCARD/ZDIFF against non-existing key - $encoding" {
            r del zseta
            assert_equal {} [r zunion 1 zseta]
            assert_equal {} [r zinter 1 zseta]
            assert_equal 0 [r zintercard 1 zseta]
            assert_equal 0 [r zintercard 1 zseta limit 0]
            assert_equal {} [r zdiff 1 zseta]
        }

        test "ZUNIONSTORE with empty set - $encoding" {
            r del zseta{t} zsetb{t}
            r zadd zseta{t} 1 a
            r zadd zseta{t} 2 b
            r zunionstore zsetc{t} 2 zseta{t} zsetb{t}
            r zrange zsetc{t} 0 -1 withscores
        } {a 1 b 2}

        test "ZUNION/ZINTER/ZINTERCARD/ZDIFF with empty set - $encoding" {
            r del zseta{t} zsetb{t}
            r zadd zseta{t} 1 a
            r zadd zseta{t} 2 b
            assert_equal {a 1 b 2} [r zunion 2 zseta{t} zsetb{t} withscores]
            assert_equal {} [r zinter 2 zseta{t} zsetb{t} withscores]
            assert_equal 0 [r zintercard 2 zseta{t} zsetb{t}]
            assert_equal 0 [r zintercard 2 zseta{t} zsetb{t} limit 0]
            assert_equal {a 1 b 2} [r zdiff 2 zseta{t} zsetb{t} withscores]
        }

        test "ZUNIONSTORE basics - $encoding" {
            r del zseta{t} zsetb{t} zsetc{t}
            r zadd zseta{t} 1 a
            r zadd zseta{t} 2 b
            r zadd zseta{t} 3 c
            r zadd zsetb{t} 1 b
            r zadd zsetb{t} 2 c
            r zadd zsetb{t} 3 d

            assert_equal 4 [r zunionstore zsetc{t} 2 zseta{t} zsetb{t}]
            assert_equal {a 1 b 3 d 3 c 5} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZUNION/ZINTER/ZINTERCARD/ZDIFF with integer members - $encoding" {
            r del zsetd{t} zsetf{t}
            r zadd zsetd{t} 1 1
            r zadd zsetd{t} 2 2
            r zadd zsetd{t} 3 3
            r zadd zsetf{t} 1 1
            r zadd zsetf{t} 3 3
            r zadd zsetf{t} 4 4

            assert_equal {1 2 2 2 4 4 3 6} [r zunion 2 zsetd{t} zsetf{t} withscores]
            assert_equal {1 2 3 6} [r zinter 2 zsetd{t} zsetf{t} withscores]
            assert_equal 2 [r zintercard 2 zsetd{t} zsetf{t}]
            assert_equal 2 [r zintercard 2 zsetd{t} zsetf{t} limit 0]
            assert_equal {2 2} [r zdiff 2 zsetd{t} zsetf{t} withscores]
        }

        test "ZUNIONSTORE with weights - $encoding" {
            assert_equal 4 [r zunionstore zsetc{t} 2 zseta{t} zsetb{t} weights 2 3]
            assert_equal {a 2 b 7 d 9 c 12} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZUNION with weights - $encoding" {
            assert_equal {a 2 b 7 d 9 c 12} [r zunion 2 zseta{t} zsetb{t} weights 2 3 withscores]
            assert_equal {b 7 c 12} [r zinter 2 zseta{t} zsetb{t} weights 2 3 withscores]
        }

        test "ZUNIONSTORE with a regular set and weights - $encoding" {
            r del seta{t}
            r sadd seta{t} a
            r sadd seta{t} b
            r sadd seta{t} c

            assert_equal 4 [r zunionstore zsetc{t} 2 seta{t} zsetb{t} weights 2 3]
            assert_equal {a 2 b 5 c 8 d 9} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZUNIONSTORE with AGGREGATE MIN - $encoding" {
            assert_equal 4 [r zunionstore zsetc{t} 2 zseta{t} zsetb{t} aggregate min]
            assert_equal {a 1 b 1 c 2 d 3} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZUNION/ZINTER with AGGREGATE MIN - $encoding" {
            assert_equal {a 1 b 1 c 2 d 3} [r zunion 2 zseta{t} zsetb{t} aggregate min withscores]
            assert_equal {b 1 c 2} [r zinter 2 zseta{t} zsetb{t} aggregate min withscores]
        }

        test "ZUNIONSTORE with AGGREGATE MAX - $encoding" {
            assert_equal 4 [r zunionstore zsetc{t} 2 zseta{t} zsetb{t} aggregate max]
            assert_equal {a 1 b 2 c 3 d 3} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZUNION/ZINTER with AGGREGATE MAX - $encoding" {
            assert_equal {a 1 b 2 c 3 d 3} [r zunion 2 zseta{t} zsetb{t} aggregate max withscores]
            assert_equal {b 2 c 3} [r zinter 2 zseta{t} zsetb{t} aggregate max withscores]
        }

        test "ZUNIONSTORE with AGGREGATE COUNT - $encoding" {
            assert_equal 4 [r zunionstore zsetc{t} 2 zseta{t} zsetb{t} aggregate count]
            assert_equal {a 1 d 1 b 2 c 2} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZUNION/ZINTER with AGGREGATE COUNT - $encoding" {
            assert_equal {a 1 d 1 b 2 c 2} [r zunion 2 zseta{t} zsetb{t} aggregate count withscores]
            assert_equal {b 2 c 2} [r zinter 2 zseta{t} zsetb{t} aggregate count withscores]
        }

        test "ZUNIONSTORE with AGGREGATE COUNT and WEIGHTS - $encoding" {
            assert_equal 4 [r zunionstore zsetc{t} 2 zseta{t} zsetb{t} weights 2 3 aggregate count]
            assert_equal {a 2 d 3 b 5 c 5} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZUNION/ZINTER with AGGREGATE COUNT and WEIGHTS - $encoding" {
            assert_equal {a 2 d 3 b 5 c 5} [r zunion 2 zseta{t} zsetb{t} weights 2 3 aggregate count withscores]
            assert_equal {b 5 c 5} [r zinter 2 zseta{t} zsetb{t} weights 2 3 aggregate count withscores]
        }

        test "ZINTERSTORE basics - $encoding" {
            assert_equal 2 [r zinterstore zsetc{t} 2 zseta{t} zsetb{t}]
            assert_equal {b 3 c 5} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZINTER basics - $encoding" {
            assert_equal {b 3 c 5} [r zinter 2 zseta{t} zsetb{t} withscores]
        }

        test "ZINTER/ZINTERSTORE/ZINTERCARD in batches of members - $encoding" {
            # The inputs after the first are large enough to be B+ trees.
            # Use sizes around the lookup batch, misses in different inputs
            # and LIMIT values inside and across batches.
            foreach n {1 7 8 9 16 17 200} {
                r del za{t} zb{t} zc{t} zout{t}
                set expected {}
                for {set i 0} {$i < $n} {incr i} {
                    r zadd za{t} $i m$i
                    if {$i % 2 == 0} {r zadd zb{t} [expr {$i * 10}] m$i}
                    if {$i % 3 == 0} {r zadd zc{t} [expr {$i * 100}] m$i}
                    if {$i % 6 == 0} {lappend expected m$i [expr {$i * 111}]}
                }
                # Members only in the larger inputs must not be reported.
                set xs {}
                set ys {}
                for {set i 0} {$i < 300} {incr i} {
                    lappend xs $i x$i
                    lappend ys $i y$i
                }
                r zadd zb{t} {*}$xs
                r zadd zc{t} {*}$ys
                assert_encoding btree zb{t}
                assert_encoding btree zc{t}
                set card [expr {[llength $expected] / 2}]
                assert_equal $card [r zintercard 3 za{t} zb{t} zc{t}]
                assert_equal $card [r zintercard 3 za{t} zb{t} zc{t} limit 0]
                assert_equal [expr {($n + 1) / 2}] [r zintercard 2 za{t} zb{t}]
                foreach limit {1 2 7 8 9 16 17 33} {
                    assert_equal [expr {min($card, $limit)}] \
                        [r zintercard 3 za{t} zb{t} zc{t} limit $limit]
                    assert_equal [expr {min(($n + 1) / 2, $limit)}] \
                        [r zintercard 2 za{t} zb{t} limit $limit]
                }
                assert_equal $expected [r zinter 3 za{t} zb{t} zc{t} withscores]
                assert_equal $card [r zinterstore zout{t} 3 za{t} zb{t} zc{t}]
                assert_equal $expected [r zrange zout{t} 0 -1 withscores]

                # The same input more than once, and a destination that is
                # also an input.
                assert_equal [r zinter 2 za{t} zb{t} withscores] \
                    [r zinter 3 za{t} zb{t} zb{t} weights 1 1 0 withscores]
                assert_equal [expr {($n + 1) / 2}] [r zintercard 3 za{t} zb{t} za{t}]
                assert_equal $card [r zinterstore zc{t} 3 za{t} zb{t} zc{t}]
                assert_equal $expected [r zrange zc{t} 0 -1 withscores]
                assert_equal [expr {($n + 1) / 2}] \
                    [r zinterstore za{t} 2 za{t} zb{t}]
            }
        }

        test "ZINTER batches with a single member left - $encoding" {
            # Each batch of the smallest input has one member in the second
            # input, and the third input holds every other one of them.
            r del za{t} zb{t} zc{t} zd{t}
            set a {}; set b {}; set c {}; set d {}
            set expected {}
            for {set i 0} {$i < 400} {incr i} {
                lappend a $i m$i
                lappend d [expr {$i * 1000}] m$i
                if {$i % 8 != 3} continue
                lappend b [expr {$i * 10}] m$i
                if {($i / 8) % 2} continue
                lappend c [expr {$i * 100}] m$i
                lappend expected m$i [expr {$i * 1111}]
            }
            for {set i 0} {$i < 500} {incr i} {
                if {$i < 450} {lappend b $i x$i}
                lappend c $i y$i
                lappend d $i z$i
            }
            r zadd za{t} {*}$a
            r zadd zb{t} {*}$b
            r zadd zc{t} {*}$c
            r zadd zd{t} {*}$d
            foreach key {za{t} zb{t} zc{t} zd{t}} {assert_encoding btree $key}
            set card [expr {[llength $expected] / 2}]
            assert_equal $card [r zintercard 4 za{t} zb{t} zc{t} zd{t}]
            assert_equal 50 [r zintercard 3 za{t} zb{t} zd{t}]
            assert_equal 3 [r zintercard 4 za{t} zb{t} zc{t} zd{t} limit 3]
            assert_equal $expected [r zinter 4 za{t} zb{t} zc{t} zd{t} withscores]
        }

        test "ZINTER batches with weights, aggregates and removed members - $encoding" {
            r del za{t} zb{t} zc{t} sa{t}
            for {set i 0} {$i < 400} {incr i} {
                r zadd za{t} $i $i
                r zadd zb{t} [expr {-$i}] $i
                r zadd zc{t} 1 $i
            }
            # Removed members leave deleted entries in the member index.
            for {set i 0} {$i < 400} {incr i 3} {r zrem zb{t} $i}
            for {set i 0} {$i < 20} {incr i} {r sadd sa{t} [expr {$i * 2}]}
            r zadd za{t} inf 397
            r zadd zb{t} -inf 398

            set sum {}
            set min {}
            set max {}
            for {set i 0} {$i < 400} {incr i} {
                if {$i % 3 == 0} continue
                # za * 2 + zb * 1 + zc * 0.
                if {$i == 397} {
                    lappend sum [list $i inf]
                    lappend min [list $i -397]
                    lappend max [list $i inf]
                } elseif {$i == 398} {
                    lappend sum [list $i -inf]
                    lappend min [list $i -inf]
                    lappend max [list $i 796]
                } else {
                    lappend sum [list $i $i]
                    lappend min [list $i [expr {-$i}]]
                    lappend max [list $i [expr {$i * 2}]]
                }
            }
            foreach {aggregate expected} [list sum $sum min $min max $max] {
                set expected [lsort -command {apply {{x y} {
                    set sx [lindex $x 1]; set sy [lindex $y 1]
                    if {$sx != $sy} {return [expr {$sx < $sy ? -1 : 1}]}
                    return [string compare [lindex $x 0] [lindex $y 0]]
                }}} $expected]
                set got {}
                foreach {member score} [r zinter 3 za{t} zb{t} zc{t} \
                        weights 2 1 0 aggregate $aggregate withscores] {
                    lappend got [list $member $score]
                }
                assert_equal $expected $got
            }

            # A set as the first input, in front of B+ trees.
            set card 0
            for {set i 0} {$i < 20} {incr i} {
                if {($i * 2) % 3 != 0} {incr card}
            }
            assert_equal $card [r zintercard 3 sa{t} za{t} zb{t}]
            assert_equal $card [llength [r zinter 3 sa{t} za{t} zb{t}]]
            # A set after the first input uses the member-by-member loop.
            r sadd sa{t} {*}[r zrange zc{t} 0 -1]
            assert_equal [r zcard zb{t}] [r zintercard 3 zb{t} sa{t} za{t}]
        }

        test "ZINTERCARD with illegal arguments" {
            assert_error "ERR syntax error*" {r zintercard 1 zseta{t} zseta{t}}
            assert_error "ERR syntax error*" {r zintercard 1 zseta{t} bar_arg}
            assert_error "ERR syntax error*" {r zintercard 1 zseta{t} LIMIT}

            assert_error "ERR LIMIT*" {r zintercard 1 myset{t} LIMIT -1}
            assert_error "ERR LIMIT*" {r zintercard 1 myset{t} LIMIT a}
        }

        test "ZINTERCARD basics - $encoding" {
            assert_equal 2 [r zintercard 2 zseta{t} zsetb{t}]
            assert_equal 2 [r zintercard 2 zseta{t} zsetb{t} limit 0]
            assert_equal 1 [r zintercard 2 zseta{t} zsetb{t} limit 1]
            assert_equal 2 [r zintercard 2 zseta{t} zsetb{t} limit 10]
        }

        test "ZINTERCARD with a single distinct input - $encoding" {
            assert_equal 3 [r zcard zseta{t}]
            assert_equal 3 [r zintercard 1 zseta{t}]
            assert_equal 3 [r zintercard 1 zseta{t} limit 0]
            assert_equal 2 [r zintercard 1 zseta{t} limit 2]
            assert_equal 3 [r zintercard 1 zseta{t} limit 3]
            assert_equal 3 [r zintercard 1 zseta{t} limit 10]
            assert_equal 3 [r zintercard 3 zseta{t} zseta{t} zseta{t}]
            assert_equal 1 [r zintercard 2 zseta{t} zseta{t} limit 1]
            assert_equal 0 [r zintercard 1 zsetnokey{t}]
            assert_equal 0 [r zintercard 2 zsetnokey{t} zsetnokey{t} limit 1]

            r del zintercardset{t}
            r sadd zintercardset{t} a b c d
            assert_equal 4 [r zintercard 1 zintercardset{t}]
            assert_equal 3 [r zintercard 2 zintercardset{t} zintercardset{t} limit 3]
            r set zintercardstr{t} foo
            assert_error "WRONGTYPE*" {r zintercard 1 zintercardstr{t}}
            assert_error "ERR LIMIT*" {r zintercard 1 zseta{t} limit -1}
            r del zintercardset{t} zintercardstr{t}
        }

        test "ZINTER/ZINTERCARD probing a hashtable set - $encoding" {
            # Short and integer members, and members of 123 to 125 and 300
            # bytes around the set lookup's stack buffer.
            set short {a 12345 -3 abcdefgh}
            set long {}
            foreach len {123 124 125 300} {
                lappend long [string repeat x $len]
            }
            r del zprobes{t} zprobel{t} sprobe{t}
            set i 0
            foreach m $short {
                r zadd zprobes{t} [incr i] $m
                r zadd zprobes{t} [incr i] "$m-miss"
            }
            set i 0
            foreach m $long {
                r zadd zprobel{t} [incr i] $m
                r zadd zprobel{t} [incr i] "$m-miss"
            }
            assert_encoding btree zprobel{t}
            r sadd sprobe{t} {*}$short {*}$long
            for {set j 0} {$j < 200} {incr j} {r sadd sprobe{t} filler$j}
            assert_encoding hashtable sprobe{t}

            assert_equal 4 [r zintercard 2 zprobes{t} sprobe{t}]
            assert_equal 2 [r zintercard 2 zprobes{t} sprobe{t} limit 2]
            assert_equal 4 [r zintercard 2 zprobel{t} sprobe{t}]
            assert_equal 4 [r zintercard 3 zprobel{t} sprobe{t} zprobel{t}]
            assert_equal {a 2 12345 4 -3 6 abcdefgh 8} \
                [r zinter 2 zprobes{t} sprobe{t} withscores]
            assert_equal {a 1 12345 3 -3 5 abcdefgh 7} \
                [r zinter 2 zprobes{t} sprobe{t} weights 1 0 withscores]
            assert_equal [list [lindex $long 0] 3 [lindex $long 1] 5 \
                               [lindex $long 2] 7 [lindex $long 3] 9] \
                [r zinter 2 zprobel{t} sprobe{t} weights 1 2 withscores]
            assert_equal 4 [r zinterstore zprobed{t} 2 sprobe{t} zprobel{t}]
            assert_equal $long [r zrange zprobed{t} 0 -1]
            r del zprobes{t} zprobel{t} sprobe{t} zprobed{t}
        }

        test "ZINTER/ZINTERCARD iterating a large B+ tree input - $encoding" {
            # More than one leaf; the first half builds reversed leaves.
            r del zbig{t} zother{t}
            for {set i 1} {$i <= 400} {incr i} {
                set k [expr {$i <= 200 ? 201 - $i : $i}]
                r zadd zbig{t} $k m$k
            }
            set expected {}
            for {set k 1} {$k <= 400} {incr k} {
                if {$k % 3 == 0} {
                    r zadd zother{t} [expr {$k * 10}] m$k
                    lappend expected m$k [expr {$k * 11}]
                } else {
                    r zadd zother{t} $k other$k
                }
            }
            r zadd zother{t} 1000000 extra
            assert_encoding btree zbig{t}
            assert_encoding btree zother{t}
            set n [expr {[llength $expected] / 2}]
            assert_equal $n [r zintercard 2 zbig{t} zother{t}]
            foreach limit {1 2 15 16 17 18 32 95 96 97 132 133 134 1000} {
                assert_equal [expr {min($limit, $n)}] \
                    [r zintercard 2 zbig{t} zother{t} limit $limit]
                assert_equal [expr {min($limit, $n)}] \
                    [r zintercard 3 zbig{t} zother{t} zbig{t} limit $limit]
            }
            assert_equal $expected [r zinter 2 zbig{t} zother{t} withscores]
            assert_equal $n [r zinterstore zbigdst{t} 2 zother{t} zbig{t}]
            assert_equal $expected [r zrange zbigdst{t} 0 -1 withscores]
            r del zbig{t} zother{t} zbigdst{t}
        }

        test "ZINTER RESP3 - $encoding" {
            r hello 3
            assert_equal {{b 3.0} {c 5.0}} [r zinter 2 zseta{t} zsetb{t} withscores]
            r hello 2
        }

        test "ZINTERSTORE with weights - $encoding" {
            assert_equal 2 [r zinterstore zsetc{t} 2 zseta{t} zsetb{t} weights 2 3]
            assert_equal {b 7 c 12} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZINTER with weights - $encoding" {
            assert_equal {b 7 c 12} [r zinter 2 zseta{t} zsetb{t} weights 2 3 withscores]
        }

        test "ZINTERSTORE with a regular set and weights - $encoding" {
            r del seta{t}
            r sadd seta{t} a
            r sadd seta{t} b
            r sadd seta{t} c
            assert_equal 2 [r zinterstore zsetc{t} 2 seta{t} zsetb{t} weights 2 3]
            assert_equal {b 5 c 8} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZINTERSTORE with AGGREGATE MIN - $encoding" {
            assert_equal 2 [r zinterstore zsetc{t} 2 zseta{t} zsetb{t} aggregate min]
            assert_equal {b 1 c 2} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZINTERSTORE with AGGREGATE MAX - $encoding" {
            assert_equal 2 [r zinterstore zsetc{t} 2 zseta{t} zsetb{t} aggregate max]
            assert_equal {b 2 c 3} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZINTERSTORE with AGGREGATE COUNT - $encoding" {
            assert_equal 2 [r zinterstore zsetc{t} 2 zseta{t} zsetb{t} aggregate count]
            assert_equal {b 2 c 2} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZINTERSTORE with AGGREGATE COUNT and WEIGHTS - $encoding" {
            assert_equal 2 [r zinterstore zsetc{t} 2 zseta{t} zsetb{t} weights 2 3 aggregate count]
            assert_equal {b 5 c 5} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZUNIONSTORE/ZINTERSTORE with AGGREGATE COUNT - 3 sets - $encoding" {
            r del s1{t} s2{t} s3{t} t1{t}
            r zadd s1{t} 1 foo 1 bar
            r zadd s2{t} 2 foo 2 bar
            r zadd s3{t} 3 foo

            assert_equal 1 [r zinterstore t1{t} 3 s1{t} s2{t} s3{t} aggregate count]
            assert_equal {foo 3} [r zrange t1{t} 0 -1 withscores]

            assert_equal 2 [r zunionstore t1{t} 3 s1{t} s2{t} s3{t} aggregate count]
            assert_equal {bar 2 foo 3} [r zrange t1{t} 0 -1 withscores]
        }

        test "ZUNIONSTORE/ZINTERSTORE with AGGREGATE COUNT and WEIGHTS - 3 sets - $encoding" {
            assert_equal 1 [r zinterstore t1{t} 3 s1{t} s2{t} s3{t} weights 10 5 3 aggregate count]
            assert_equal {foo 18} [r zrange t1{t} 0 -1 withscores]

            assert_equal 2 [r zunionstore t1{t} 3 s1{t} s2{t} s3{t} weights 10 5 3 aggregate count]
            assert_equal {bar 15 foo 18} [r zrange t1{t} 0 -1 withscores]

            r del s1{t} s2{t} s3{t} t1{t}
        }

        foreach cmd {ZUNIONSTORE ZINTERSTORE} {
            test "$cmd with +inf/-inf scores - $encoding" {
                r del zsetinf1{t} zsetinf2{t}

                r zadd zsetinf1{t} +inf key
                r zadd zsetinf2{t} +inf key
                r $cmd zsetinf3{t} 2 zsetinf1{t} zsetinf2{t}
                assert_equal inf [r zscore zsetinf3{t} key]

                r zadd zsetinf1{t} -inf key
                r zadd zsetinf2{t} +inf key
                r $cmd zsetinf3{t} 2 zsetinf1{t} zsetinf2{t}
                assert_equal 0 [r zscore zsetinf3{t} key]

                r zadd zsetinf1{t} +inf key
                r zadd zsetinf2{t} -inf key
                r $cmd zsetinf3{t} 2 zsetinf1{t} zsetinf2{t}
                assert_equal 0 [r zscore zsetinf3{t} key]

                r zadd zsetinf1{t} -inf key
                r zadd zsetinf2{t} -inf key
                r $cmd zsetinf3{t} 2 zsetinf1{t} zsetinf2{t}
                assert_equal -inf [r zscore zsetinf3{t} key]
            }

            test "$cmd with NaN weights - $encoding" {
                r del zsetinf1{t} zsetinf2{t}

                r zadd zsetinf1{t} 1.0 key
                r zadd zsetinf2{t} 1.0 key
                assert_error "*weight*not*float*" {
                    r $cmd zsetinf3{t} 2 zsetinf1{t} zsetinf2{t} weights nan nan
                }
            }
        }

        test "ZDIFFSTORE basics - $encoding" {
            assert_equal 1 [r zdiffstore zsetc{t} 2 zseta{t} zsetb{t}]
            assert_equal {a 1} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZDIFF basics - $encoding" {
            assert_equal {a 1} [r zdiff 2 zseta{t} zsetb{t} withscores]
        }

        test "ZDIFFSTORE with a regular set - $encoding" {
            r del seta{t}
            r sadd seta{t} a
            r sadd seta{t} b
            r sadd seta{t} c
            assert_equal 1 [r zdiffstore zsetc{t} 2 seta{t} zsetb{t}]
            assert_equal {a 1} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZDIFF subtracting set from itself - $encoding" {
            assert_equal 0 [r zdiffstore zsetc{t} 2 zseta{t} zseta{t}]
            assert_equal {} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZDIFF algorithm 1 - $encoding" {
            r del zseta{t} zsetb{t} zsetc{t}
            r zadd zseta{t} 1 a
            r zadd zseta{t} 2 b
            r zadd zseta{t} 3 c
            r zadd zsetb{t} 1 b
            r zadd zsetb{t} 2 c
            r zadd zsetb{t} 3 d
            assert_equal 1 [r zdiffstore zsetc{t} 2 zseta{t} zsetb{t}]
            assert_equal {a 1} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZDIFF algorithm 2 - $encoding" {
            r del zseta{t} zsetb{t} zsetc{t} zsetd{t} zsete{t}
            r zadd zseta{t} 1 a
            r zadd zseta{t} 2 b
            r zadd zseta{t} 3 c
            r zadd zseta{t} 5 e
            r zadd zsetb{t} 1 b
            r zadd zsetc{t} 1 c
            r zadd zsetd{t} 1 d
            assert_equal 2 [r zdiffstore zsete{t} 4 zseta{t} zsetb{t} zsetc{t} zsetd{t}]
            assert_equal {a 1 e 5} [r zrange zsete{t} 0 -1 withscores]
        }

        test "ZDIFF algorithm 2 empty result early exit - $encoding" {
            # Force algorithm 2 by inflating setnum with non-existing keys.
            # algo_one_work = len(src[0]) * setnum / 2 = 2 * 10 / 2 = 10
            # algo_two_work = 2 + 2 + 0*8 = 4
            # algo_one (10) > algo_two (4) -> algorithm 2 is selected
            r del zseta{t} zsetb{t} zsetc{t}
            r zadd zseta{t} 1 a 2 b
            r zadd zsetb{t} 1 a 2 b
            assert_equal 0 [r zdiffstore zsetc{t} 10 zseta{t} zsetb{t} nx1{t} nx2{t} nx3{t} nx4{t} nx5{t} nx6{t} nx7{t} nx8{t}]
            assert_equal {} [r zrange zsetc{t} 0 -1 withscores]
        }

        test "ZDIFF fuzzing - $encoding" {
            for {set j 0} {$j < 100} {incr j} {
                unset -nocomplain s
                array set s {}
                set args {}
                set num_sets [expr {[randomInt 10]+1}]
                for {set i 0} {$i < $num_sets} {incr i} {
                    set num_elements [randomInt 100]
                    r del zset_$i{t}
                    lappend args zset_$i{t}
                    while {$num_elements} {
                        set ele [randomValue]
                        r zadd zset_$i{t} [randomInt 100] $ele
                        if {$i == 0} {
                            set s($ele) x
                        } else {
                            unset -nocomplain s($ele)
                        }
                        incr num_elements -1
                    }
                }
                set result [lsort [r zdiff [llength $args] {*}$args]]
                assert_equal $result [lsort [array names s]]
            }
        }

        foreach {pop} {ZPOPMIN ZPOPMAX} {
            test "$pop with the count 0 returns an empty array" {
                r del zset
                r zadd zset 1 a 2 b 3 c
                assert_equal {} [r $pop zset 0]

                # Make sure we can distinguish between an empty array and a null response
                r readraw 1
                assert_equal {*0} [r $pop zset 0]
                r readraw 0

                assert_equal 3 [r zcard zset]
            }

            test "$pop with negative count" {
                r set zset foo
                assert_error "ERR *must be positive" {r $pop zset -1}

                r del zset
                assert_error "ERR *must be positive" {r $pop zset -2}

                r zadd zset 1 a 2 b 3 c
                assert_error "ERR *must be positive" {r $pop zset -3}
            }
        }

    test {ZPOPMIN keeps mixed signed zero scores exact in a B+tree leaf} {
        set old_limit [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del signed-zero-pop
        r zadd signed-zero-pop 0 a 0 b 0 c -0 d
        assert_encoding btree signed-zero-pop
        assert_equal {a 0} [r zpopmin signed-zero-pop]
        assert_equal {b 0 c 0 d -0} [r zrange signed-zero-pop 0 -1 withscores]
        r del signed-zero-pop
        r config set zset-max-listpack-entries $old_limit
    }

    foreach {popmin popmax} {ZPOPMIN ZPOPMAX ZMPOP_MIN ZMPOP_MAX} {
        test "Basic $popmin/$popmax with a single key - $encoding" {
            r del zset
            verify_zpop_response r $popmin zset 0 {} {}

            create_zset zset {-1 a 1 b 2 c 3 d 4 e}
            verify_zpop_response r $popmin zset 0 {a -1} {zset {{a -1}}}
            verify_zpop_response r $popmin zset 0 {b 1} {zset {{b 1}}}
            verify_zpop_response r $popmax zset 0 {e 4} {zset {{e 4}}}
            verify_zpop_response r $popmax zset 0 {d 3} {zset {{d 3}}}
            verify_zpop_response r $popmin zset 0 {c 2} {zset {{c 2}}}
            assert_equal 0 [r exists zset]
        }

        test "$popmin/$popmax with count - $encoding" {
            r del z1
            verify_zpop_response r $popmin z1 2 {} {}

            create_zset z1 {0 a 1 b 2 c 3 d}
            verify_zpop_response r $popmin z1 2 {a 0 b 1} {z1 {{a 0} {b 1}}}
            verify_zpop_response r $popmax z1 2 {d 3 c 2} {z1 {{d 3} {c 2}}}
        }

        test "$popmin/$popmax with integer members and a count above the length - $encoding" {
            # Members that look like integers are stored as integers in a
            # listpack, and must be replied with their original spelling.
            create_zset z1 {0 -5 1 007 2 10 3 9223372036854775807 4 -9223372036854775808 5 a}
            assert_encoding $encoding z1
            verify_zpop_response r $popmin z1 2 {-5 0 007 1} {z1 {{-5 0} {007 1}}}
            verify_zpop_response r $popmax z1 2 {a 5 -9223372036854775808 4} {z1 {{a 5} {-9223372036854775808 4}}}
            assert_equal {10 2 9223372036854775807 3} [r zrange z1 0 -1 withscores]
            verify_zpop_response r $popmax z1 10 {9223372036854775807 3 10 2} {z1 {{9223372036854775807 3} {10 2}}}
            assert_equal 0 [r exists z1]

            create_zset z1 {0 1 1 2 2 3}
            verify_zpop_response r $popmin z1 10 {1 0 2 1 3 2} {z1 {{1 0} {2 1} {3 2}}}
            assert_equal 0 [r exists z1]
        }
    }

    foreach {popmin popmax} {BZPOPMIN BZPOPMAX BZMPOP_MIN BZMPOP_MAX} {
        test "$popmin/$popmax with a single existing sorted set - $encoding" {
            set rd [redis_deferring_client]
            create_zset zset {0 a 1 b 2 c 3 d}

            verify_bzpop_response $rd $popmin zset 5 0 {zset a 0} {zset {{a 0}}}
            verify_bzpop_response $rd $popmax zset 5 0 {zset d 3} {zset {{d 3}}}
            verify_bzpop_response $rd $popmin zset 5 0 {zset b 1} {zset {{b 1}}}
            verify_bzpop_response $rd $popmax zset 5 0 {zset c 2} {zset {{c 2}}}
            assert_equal 0 [r exists zset]
            $rd close
        }

        test "$popmin/$popmax with multiple existing sorted sets - $encoding" {
            set rd [redis_deferring_client]
            create_zset z1{t} {0 a 1 b 2 c}
            create_zset z2{t} {3 d 4 e 5 f}

            verify_bzpop_two_key_response $rd $popmin z1{t} z2{t} 5 0 {z1{t} a 0} {z1{t} {{a 0}}}
            verify_bzpop_two_key_response $rd $popmax z1{t} z2{t} 5 0 {z1{t} c 2} {z1{t} {{c 2}}}
            assert_equal 1 [r zcard z1{t}]
            assert_equal 3 [r zcard z2{t}]

            verify_bzpop_two_key_response $rd $popmax z2{t} z1{t} 5 0 {z2{t} f 5} {z2{t} {{f 5}}}
            verify_bzpop_two_key_response $rd $popmin z2{t} z1{t} 5 0 {z2{t} d 3} {z2{t} {{d 3}}}
            assert_equal 1 [r zcard z1{t}]
            assert_equal 1 [r zcard z2{t}]
            $rd close
        }

        test "$popmin/$popmax second sorted set has members - $encoding" {
            set rd [redis_deferring_client]
            r del z1{t}
            create_zset z2{t} {3 d 4 e 5 f}

            verify_bzpop_two_key_response $rd $popmax z1{t} z2{t} 5 0 {z2{t} f 5} {z2{t} {{f 5}}}
            verify_bzpop_two_key_response $rd $popmin z1{t} z2{t} 5 0 {z2{t} d 3} {z2{t} {{d 3}}}
            assert_equal 0 [r zcard z1{t}]
            assert_equal 1 [r zcard z2{t}]
            $rd close
        }
    }

    foreach {popmin popmax} {ZPOPMIN ZPOPMAX ZMPOP_MIN ZMPOP_MAX} {
        test "Basic $popmin/$popmax - $encoding RESP3" {
            r hello 3
            create_zset z1 {0 a 1 b 2 c 3 d}
            verify_zpop_response r $popmin z1 0 {a 0.0} {z1 {{a 0.0}}}
            verify_zpop_response r $popmax z1 0 {d 3.0} {z1 {{d 3.0}}}
            r hello 2
        }

        test "$popmin/$popmax with count - $encoding RESP3" {
            r hello 3
            create_zset z1 {0 a 1 b 2 c 3 d}
            verify_zpop_response r $popmin z1 2 {{a 0.0} {b 1.0}} {z1 {{a 0.0} {b 1.0}}}
            verify_zpop_response r $popmax z1 2 {{d 3.0} {c 2.0}} {z1 {{d 3.0} {c 2.0}}}
            r hello 2
        }
    }

    foreach {popmin popmax} {BZPOPMIN BZPOPMAX BZMPOP_MIN BZMPOP_MAX} {
        test "$popmin/$popmax - $encoding RESP3" {
            r hello 3
            set rd [redis_deferring_client]
            create_zset zset {0 a 1 b 2 c 3 d}

            verify_bzpop_response $rd $popmin zset 5 0 {zset a 0} {zset {{a 0}}}
            verify_bzpop_response $rd $popmax zset 5 0 {zset d 3} {zset {{d 3}}}
            verify_bzpop_response $rd $popmin zset 5 0 {zset b 1} {zset {{b 1}}}
            verify_bzpop_response $rd $popmax zset 5 0 {zset c 2} {zset {{c 2}}}

            assert_equal 0 [r exists zset]
            r hello 2
            $rd close
        }
    }

        r config set zset-max-ziplist-entries $original_max_entries
        r config set zset-max-ziplist-value $original_max_value
        r config set zset-hashpack-encoding $original_packed
    }

    basics hashpack
    basics listpack
    basics btree

    test {ZSET with a large member stays in the B+ tree encoding} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del large-member-zset{t}
        r zadd large-member-zset{t} 1 short
        assert_encoding btree large-member-zset{t}

        set large [string repeat x 4096]
        r zadd large-member-zset{t} 2 $large
        assert_encoding btree large-member-zset{t}
        assert_equal {short 1} [r zrange large-member-zset{t} 0 0 withscores]
        assert_equal 2 [r zscore large-member-zset{t} $large]

        # Exercise lookup, ordering, score changes, and scans while the long
        # member is stored outside its score leaf.
        r zadd large-member-zset{t} 1.5 middle 3 tail
        assert_equal 2 [r zrank large-member-zset{t} $large]
        assert_equal 1 [r zrevrank large-member-zset{t} $large]
        assert_equal {middle 1.5} \
            [r zrange large-member-zset{t} 1.5 1.5 byscore withscores]
        assert_equal 0 [r zadd large-member-zset{t} 0 $large]
        assert_equal $large [r zrange large-member-zset{t} 0 0]

        set scanned [lindex [r zscan large-member-zset{t} 0 count 100] 1]
        set scanned_members {}
        foreach {member score} $scanned {
            lappend scanned_members $member
        }
        assert_equal [lsort [list short middle tail $large]] \
                     [lsort $scanned_members]

        r del large-member-other{t}
        r zadd large-member-other{t} 5 $large 7 other
        assert_encoding btree large-member-other{t}
        assert_equal [list $large 5] \
            [r zinter 2 large-member-zset{t} large-member-other{t} withscores]

        r del large-member-copy{t}
        assert_equal 1 [r copy large-member-zset{t} large-member-copy{t}]
        assert_encoding btree large-member-copy{t}
        assert_equal [r zrange large-member-zset{t} 0 -1 withscores] \
                     [r zrange large-member-copy{t} 0 -1 withscores]
        assert_equal 1 [r zrem large-member-zset{t} middle]
        assert_equal 1 [r zremrangebyscore large-member-zset{t} 3 3]
        assert_equal [list $large 0] [r zpopmin large-member-zset{t}]
        assert_equal 0 [r zscore large-member-copy{t} $large]

        r config set zset-max-listpack-entries $original_max
    }

    test {ZSET B+ tree handles members at the external storage boundary} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del member-storage-boundary

        set members {}
        for {set j 0} {$j < 400} {incr j} {
            set len [lindex {319 320 321} [expr {$j % 3}]]
            set prefix [format "%04d:" $j]
            set member "$prefix[string repeat x [expr {$len-[string length $prefix]}]]"
            assert_equal $len [string length $member]
            lappend members $member
            r zadd member-storage-boundary $j $member
        }
        assert_encoding btree member-storage-boundary
        assert_equal 400 [r zcard member-storage-boundary]

        # Move inline and external members across many leaves, then remove
        # ranges which force leaves to be rebuilt and joined.
        for {set j 0} {$j < 400} {incr j 17} {
            assert_equal 0 [r zadd member-storage-boundary [expr {1000-$j}] \
                                [lindex $members $j]]
        }
        assert_equal 1000 [r zscore member-storage-boundary [lindex $members 0]]
        assert_equal 1 [r zrem member-storage-boundary [lindex $members 319]]
        assert_equal 100 [r zremrangebyrank member-storage-boundary 50 149]
        assert_equal 299 [r zcard member-storage-boundary]

        foreach j {1 2 202 398 399} {
            set member [lindex $members $j]
            if {$j != 319} {
                assert_equal $j [r zscore member-storage-boundary $member]
            }
        }

        r config set zset-max-listpack-entries $original_max
    }

    test {RDB preserves a B+ tree containing a large member} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del large-member-rdb{t}
        set large [string repeat x 4096]
        r zadd large-member-rdb{t} 1 short 2 $large
        assert_encoding btree large-member-rdb{t}

        r debug reload
        assert_encoding btree large-member-rdb{t}
        assert_equal [list short 1 $large 2] \
                     [r zrange large-member-rdb{t} 0 -1 withscores]
        r config set zset-max-listpack-entries $original_max
    } {OK} {needs:debug}

    test {ZSET btree byte-full edge pages preserve order} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del edge-right{t} edge-left{t}

        for {set j 0} {$j < 200} {incr j} {
            set member [format "%04d%s" $j [string repeat x 296]]
            r zadd edge-right{t} $j $member
            r zadd edge-left{t} [expr {-$j}] $member
        }

        set first [format "%04d%s" 0 [string repeat x 296]]
        set last [format "%04d%s" 199 [string repeat x 296]]
        assert_encoding btree edge-right{t}
        assert_encoding btree edge-left{t}
        assert_equal $first [r zrange edge-right{t} 0 0]
        assert_equal $last [r zrange edge-right{t} -1 -1]
        assert_equal $last [r zrange edge-left{t} 0 0]
        assert_equal $first [r zrange edge-left{t} -1 -1]

        assert_equal 150 [r zremrangebyrank edge-right{t} 25 174]
        assert_equal [r zrange edge-right{t} 0 -1] \
                     [lreverse [r zrevrange edge-right{t} 0 -1]]

        r config set zset-max-listpack-entries $original_max
    }

    test {ZSET btree large range deletion rebuilds a usable member index} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del delete-rank{t} delete-score{t}

        set args {}
        for {set j 0} {$j < 2048} {incr j} {
            set member [format "member:%04d:%s" $j [string repeat x 372]]
            lappend args $j $member
        }
        assert_equal 2048 [r zadd delete-rank{t} {*}$args]
        assert_equal 1 [r copy delete-rank{t} delete-score{t}]

        assert_equal 1025 [r zremrangebyrank delete-rank{t} 512 1536]
        assert_equal 1025 [r zremrangebyscore delete-score{t} 512 1536]
        assert_equal [r zrange delete-rank{t} 0 -1 withscores] \
                     [r zrange delete-score{t} 0 -1 withscores]
        assert_equal 1023 [r zcard delete-rank{t}]
        set member511 [format "member:%04d:%s" 511 [string repeat x 372]]
        set member512 [format "member:%04d:%s" 512 [string repeat x 372]]
        set member1537 [format "member:%04d:%s" 1537 [string repeat x 372]]
        assert_equal 511 [r zrank delete-rank{t} $member511]
        assert_equal 512 [r zrank delete-rank{t} $member1537]
        assert_equal {} [r zscore delete-rank{t} $member512]

        set member0 [format "member:%04d:%s" 0 [string repeat x 372]]
        set member2047 [format "member:%04d:%s" 2047 [string repeat x 372]]
        foreach key {delete-rank{t} delete-score{t}} {
            assert_equal 1 [r zadd $key 1000 new-member]
            assert_equal 0 [r zadd $key 3000 $member0]
            assert_equal 1 [r zrem $key $member2047]
        }
        assert_equal [r zrange delete-rank{t} 0 -1 withscores] \
                     [r zrange delete-score{t} 0 -1 withscores]

        r config set zset-max-listpack-entries $original_max
    }

    test {ZSET btree range deletion can empty a medium-sized index} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del delete-all

        set args {}
        for {set j 0} {$j < 500} {incr j} {
            lappend args $j member:$j
        }
        assert_equal 500 [r zadd delete-all {*}$args]
        assert_encoding btree delete-all
        assert_equal 500 [r zremrangebyrank delete-all 0 -1]
        assert_equal 0 [r exists delete-all]

        r config set zset-max-listpack-entries $original_max
    }

    test {ZINTER, ZINTERCARD and ZMSCORE on B+ tree sets match listpack} {
        set old_entries [lindex [r config get zset-max-listpack-entries] 1]
        set old_value [lindex [r config get zset-max-listpack-value] 1]
        # A fixed seed, so that a failure can be reproduced.
        expr {srand(15635)}

        # Lengths 0 to 4, 7 to 9, 15 to 17 and 36, mostly differing in the
        # last bytes, with many members sharing a leaf tag.
        proc zbt_member {len i} {
            if {$len == 0} {return ""}
            set id [format %x $i]
            if {[string length $id] >= $len} {
                return [string range $id end-[expr {$len - 1}] end]
            }
            return "[string repeat m [expr {$len - [string length $id]}]]$id"
        }
        set pool {}
        foreach len {0 1 2 3 4 7 8 9 15 16 17 36} {
            for {set i 0} {$i < 300} {incr i} {
                lappend pool [zbt_member $len $i]
            }
        }
        set pool [lsort -unique $pool]

        # The same sets, each in both encodings: A, B and C are large,
        # S is small and stays a listpack, U is a plain set.
        unset -nocomplain zbt_args
        foreach name {a b c s} pct {70 60 50 3} {
            set zbt_args($name) {}
            foreach m $pool {
                if {[expr {rand() * 100}] < $pct} {
                    lappend zbt_args($name) [expr {int(rand() * 1000)}] $m
                }
            }
        }
        set umembers {}
        set imembers {}
        foreach m $pool {
            if {rand() < 0.4} {lappend umembers $m}
            if {[regexp {^(0|[1-9][0-9]*)$} $m]} {lappend imembers $m}
        }
        r del zbtx-u{t} zbtx-i{t}
        r sadd zbtx-u{t} {*}$umembers
        r sadd zbtx-i{t} {*}$imembers
        assert_encoding intset zbtx-i{t}

        r config set zset-max-listpack-value 64
        foreach {enc entries} {lp 1000000 bt 0} {
            r config set zset-max-listpack-entries $entries
            foreach name {a b c} {
                r del zbtx-$name-$enc{t}
                r zadd zbtx-$name-$enc{t} {*}$zbt_args($name)
            }
        }
        # R prepends every member, building reversed leaves.
        set zbt_args(r) {}
        set score [llength $pool]
        r del zbtx-r-lp{t} zbtx-r-bt{t}
        foreach m $pool {
            incr score -1
            lappend zbt_args(r) $score $m
            r zadd zbtx-r-bt{t} $score $m
        }
        r config set zset-max-listpack-entries 1000000
        r zadd zbtx-r-lp{t} {*}$zbt_args(r)
        r config set zset-max-listpack-entries 128
        r del zbtx-s{t}
        r zadd zbtx-s{t} {*}$zbt_args(s)
        assert_encoding [small_zset_encoding] zbtx-s{t}
        foreach name {a b c r} {
            # Built past the hashpack entry limit, so a classic listpack.
            assert_encoding listpack zbtx-$name-lp{t}
            assert_encoding btree zbtx-$name-bt{t}
        }

        proc zbt_check {} {
            set cmds {
                {zintercard 2 A B} {zintercard 2 A B limit 1}
                {zintercard 2 A B limit 7} {zintercard 2 B A limit 0}
                {zintercard 3 A B C} {zintercard 2 A A} {zintercard 3 A B A}
                {zintercard 1 A} {zintercard 1 R limit 5} {zintercard 2 R R limit 0}
                {zintercard 1 zbtx-u{t}} {zinter 1 A withscores}
                {zintercard 2 zbtx-s{t} B} {zintercard 2 zbtx-u{t} A}
                {zintercard 3 zbtx-u{t} A B} {zintercard 2 zbtx-i{t} A}
                {zinter 2 A B withscores} {zinter 2 B A}
                {zinter 3 A B C weights 1 2 3 aggregate max withscores}
                {zinter 3 A B A aggregate min withscores}
                {zinter 2 zbtx-s{t} A withscores}
                {zinter 3 zbtx-u{t} A B withscores}
                {zinter 2 zbtx-i{t} B weights 2 1 withscores}
                {zintercard 2 A R} {zinter 2 A R withscores}
                {zinter 3 B R C aggregate max withscores}
            }
            foreach cmd $cmds {
                foreach enc {lp bt} {
                    set c [string map [list A zbtx-a-$enc{t} B zbtx-b-$enc{t} \
                                            C zbtx-c-$enc{t} R zbtx-r-$enc{t}] $cmd]
                    set reply($enc) [r {*}$c]
                }
                assert_equal $reply(lp) $reply(bt)
            }
            foreach name {a r} {
                for {set i 0} {$i < [llength $::zbt_probe]} {incr i 40} {
                    set members [lrange $::zbt_probe $i [expr {$i + 39}]]
                    assert_equal [r zmscore zbtx-$name-lp{t} {*}$members] \
                                 [r zmscore zbtx-$name-bt{t} {*}$members]
                }
            }
        }
        set ::zbt_probe {}
        foreach m $pool {
            if {rand() < 0.15} {lappend ::zbt_probe $m "${m}x"}
        }
        zbt_check

        # Again after a large ZREM, which may leave a member index resize in
        # progress.
        set removed {}
        foreach {score m} $zbt_args(a) {
            if {rand() < 0.8} {lappend removed $m}
        }
        r zrem zbtx-a-lp{t} {*}$removed
        r zrem zbtx-a-bt{t} {*}$removed
        assert_encoding btree zbtx-a-bt{t}
        zbt_check

        r del zbtx-a-lp{t} zbtx-b-lp{t} zbtx-c-lp{t} zbtx-r-lp{t} \
              zbtx-a-bt{t} zbtx-b-bt{t} zbtx-c-bt{t} zbtx-r-bt{t} \
              zbtx-s{t} zbtx-u{t} zbtx-i{t}
        r config set zset-max-listpack-entries $old_entries
        r config set zset-max-listpack-value $old_value
        unset zbt_args ::zbt_probe
        rename zbt_member {}
        rename zbt_check {}
    }

    test {ZSET btree converted by ZADD is not sized by repeated pairs} {
        # A B+ tree created directly holds one member in the smallest index.
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del ref{t} sparse{t}
        r zadd ref{t} 1 a
        assert_encoding btree ref{t}
        r config set zset-max-listpack-entries $original_max

        # Converting a listpack for a ZADD that repeats one pair must not
        # keep the index reserved for every pair the command carries.
        r zadd sparse{t} 1 a
        assert_encoding [small_zset_encoding] sparse{t}
        set args {}
        for {set j 0} {$j < 65536} {incr j} {
            lappend args 1 a
        }
        assert_equal 0 [r zadd sparse{t} nx {*}$args]
        assert_encoding btree sparse{t}
        assert_equal 1 [r zcard sparse{t}]
        assert_lessthan_equal [r memory usage sparse{t}] [expr {[r memory usage ref{t}] * 2}]
    }

    test "ZPOP/ZMPOP against wrong type" {
        r set foo{t} bar
        assert_error "*WRONGTYPE*" {r zpopmin foo{t}}
        assert_error "*WRONGTYPE*" {r zpopmin foo{t} 0}
        assert_error "*WRONGTYPE*" {r zpopmax foo{t}}
        assert_error "*WRONGTYPE*" {r zpopmax foo{t} 0}
        assert_error "*WRONGTYPE*" {r zpopmin foo{t} 2}

        assert_error "*WRONGTYPE*" {r zmpop 1 foo{t} min}
        assert_error "*WRONGTYPE*" {r zmpop 1 foo{t} max}
        assert_error "*WRONGTYPE*" {r zmpop 1 foo{t} max count 200}

        r del foo{t}
        r set foo2{t} bar
        assert_error "*WRONGTYPE*" {r zmpop 2 foo{t} foo2{t} min}
        assert_error "*WRONGTYPE*" {r zmpop 2 foo2{t} foo1{t} max count 1}
    }

    test "ZMPOP with illegal argument" {
        assert_error "ERR wrong number of arguments for 'zmpop' command" {r zmpop}
        assert_error "ERR wrong number of arguments for 'zmpop' command" {r zmpop 1}
        assert_error "ERR wrong number of arguments for 'zmpop' command" {r zmpop 1 myzset{t}}

        assert_error "ERR numkeys*" {r zmpop 0 myzset{t} MIN}
        assert_error "ERR numkeys*" {r zmpop a myzset{t} MIN}
        assert_error "ERR numkeys*" {r zmpop -1 myzset{t} MAX}

        assert_error "ERR syntax error*" {r zmpop 1 myzset{t} bad_where}
        assert_error "ERR syntax error*" {r zmpop 1 myzset{t} MIN bar_arg}
        assert_error "ERR syntax error*" {r zmpop 1 myzset{t} MAX MIN}
        assert_error "ERR syntax error*" {r zmpop 1 myzset{t} COUNT}
        assert_error "ERR syntax error*" {r zmpop 1 myzset{t} MAX COUNT 1 COUNT 2}
        assert_error "ERR syntax error*" {r zmpop 2 myzset{t} myzset2{t} bad_arg}

        assert_error "ERR count*" {r zmpop 1 myzset{t} MIN COUNT 0}
        assert_error "ERR count*" {r zmpop 1 myzset{t} MAX COUNT a}
        assert_error "ERR count*" {r zmpop 1 myzset{t} MIN COUNT -1}
        assert_error "ERR count*" {r zmpop 2 myzset{t} myzset2{t} MAX COUNT -1}
    }

    test "ZMPOP propagate as pop with count command to replica" {
        set repl [attach_to_replication_stream]

        # ZMPOP min/max propagate as ZPOPMIN/ZPOPMAX with count
        r zadd myzset{t} 1 one 2 two 3 three

        # Pop elements from one zset.
        r zmpop 1 myzset{t} min
        r zmpop 1 myzset{t} max count 1

        # Now the zset have only one element
        r zmpop 2 myzset{t} myzset2{t} min count 10

        # No elements so we don't propagate.
        r zmpop 2 myzset{t} myzset2{t} max count 10

        # Pop elements from the second zset.
        r zadd myzset2{t} 1 one 2 two 3 three
        r zmpop 2 myzset{t} myzset2{t} min count 2
        r zmpop 2 myzset{t} myzset2{t} max count 1

        # Pop all elements.
        r zadd myzset{t} 1 one 2 two 3 three
        r zadd myzset2{t} 4 four 5 five 6 six
        r zmpop 2 myzset{t} myzset2{t} min count 10
        r zmpop 2 myzset{t} myzset2{t} max count 10

        assert_replication_stream $repl {
            {select *}
            {zadd myzset{t} 1 one 2 two 3 three}
            {zpopmin myzset{t} 1}
            {zpopmax myzset{t} 1}
            {zpopmin myzset{t} 1}
            {zadd myzset2{t} 1 one 2 two 3 three}
            {zpopmin myzset2{t} 2}
            {zpopmax myzset2{t} 1}
            {zadd myzset{t} 1 one 2 two 3 three}
            {zadd myzset2{t} 4 four 5 five 6 six}
            {zpopmin myzset{t} 3}
            {zpopmax myzset2{t} 3}
        }
        close_replication_stream $repl
    } {} {needs:repl}

    foreach resp {3 2} {
        set rd [redis_deferring_client]

        if {[lsearch $::denytags "resp3"] >= 0} {
            if {$resp == 3} {continue}
        } elseif {$::force_resp3} {
            if {$resp == 2} {continue}
        }
        r hello $resp
        $rd hello $resp
        $rd read

        test "ZPOPMIN/ZPOPMAX readraw in RESP$resp" {
            r del zset{t}
            create_zset zset2{t} {1 a 2 b 3 c 4 d 5 e}

            r readraw 1

            # ZPOP against non existing key.
            assert_equal {*0} [r zpopmin zset{t}]
            assert_equal {*0} [r zpopmin zset{t} 1]

            # ZPOP without COUNT option.
            assert_equal {*2} [r zpopmin zset2{t}]
            assert_equal [r read] {$1}
            assert_equal [r read] {a}
            verify_score_response r $resp 1

            # ZPOP with COUNT option.
            if {$resp == 2} {
                assert_equal {*2} [r zpopmax zset2{t} 1]
                assert_equal [r read] {$1}
                assert_equal [r read] {e}
            } elseif {$resp == 3} {
                assert_equal {*1} [r zpopmax zset2{t} 1]
                assert_equal [r read] {*2}
                assert_equal [r read] {$1}
                assert_equal [r read] {e}
            }
            verify_score_response r $resp 5

            r readraw 0
        }

        test "BZPOPMIN/BZPOPMAX readraw in RESP$resp" {
            r del zset{t}
            create_zset zset2{t} {1 a 2 b 3 c 4 d 5 e}

            $rd readraw 1

            # BZPOP released on timeout.
            $rd bzpopmin zset{t} 0.01
            verify_nil_response $resp [$rd read]
            $rd bzpopmax zset{t} 0.01
            verify_nil_response $resp [$rd read]

            # BZPOP non-blocking path.
            $rd bzpopmin zset1{t} zset2{t} 0.1
            assert_equal [$rd read] {*3}
            assert_equal [$rd read] {$8}
            assert_equal [$rd read] {zset2{t}}
            assert_equal [$rd read] {$1}
            assert_equal [$rd read] {a}
            verify_score_response $rd $resp 1

            # BZPOP blocking path.
            $rd bzpopmin zset{t} 5
            wait_for_blocked_client
            r zadd zset{t} 1 a
            assert_equal [$rd read] {*3}
            assert_equal [$rd read] {$7}
            assert_equal [$rd read] {zset{t}}
            assert_equal [$rd read] {$1}
            assert_equal [$rd read] {a}
            verify_score_response $rd $resp 1

            $rd readraw 0
        }

        test "ZMPOP readraw in RESP$resp" {
            r del zset{t} zset2{t}
            create_zset zset3{t} {1 a}
            create_zset zset4{t} {1 a 2 b 3 c 4 d 5 e}

            r readraw 1

            # ZMPOP against non existing key.
            verify_nil_response $resp [r zmpop 1 zset{t} min]
            verify_nil_response $resp [r zmpop 1 zset{t} max count 1]
            verify_nil_response $resp [r zmpop 2 zset{t} zset2{t} min]
            verify_nil_response $resp [r zmpop 2 zset{t} zset2{t} max count 1]

            # ZMPOP with one input key.
            assert_equal {*2} [r zmpop 1 zset3{t} max]
            assert_equal [r read] {$8}
            assert_equal [r read] {zset3{t}}
            assert_equal [r read] {*1}
            assert_equal [r read] {*2}
            assert_equal [r read] {$1}
            assert_equal [r read] {a}
            verify_score_response r $resp 1

            # ZMPOP with COUNT option.
            assert_equal {*2} [r zmpop 2 zset3{t} zset4{t} min count 2]
            assert_equal [r read] {$8}
            assert_equal [r read] {zset4{t}}
            assert_equal [r read] {*2}
            assert_equal [r read] {*2}
            assert_equal [r read] {$1}
            assert_equal [r read] {a}
            verify_score_response r $resp 1
            assert_equal [r read] {*2}
            assert_equal [r read] {$1}
            assert_equal [r read] {b}
            verify_score_response r $resp 2

            r readraw 0
        }

        test "BZMPOP readraw in RESP$resp" {
            r del zset{t} zset2{t}
            create_zset zset3{t} {1 a 2 b 3 c 4 d 5 e}

            $rd readraw 1

            # BZMPOP released on timeout.
            $rd bzmpop 0.01 1 zset{t} min
            verify_nil_response $resp [$rd read]
            $rd bzmpop 0.01 2 zset{t} zset2{t} max
            verify_nil_response $resp [$rd read]

            # BZMPOP non-blocking path.
            $rd bzmpop 0.1 2 zset3{t} zset4{t} min

            assert_equal [$rd read] {*2}
            assert_equal [$rd read] {$8}
            assert_equal [$rd read] {zset3{t}}
            assert_equal [$rd read] {*1}
            assert_equal [$rd read] {*2}
            assert_equal [$rd read] {$1}
            assert_equal [$rd read] {a}
            verify_score_response $rd $resp 1

            # BZMPOP blocking path with COUNT option.
            $rd bzmpop 5 2 zset{t} zset2{t} max count 2
            wait_for_blocked_client
            r zadd zset2{t} 1 a 2 b 3 c

            assert_equal [$rd read] {*2}
            assert_equal [$rd read] {$8}
            assert_equal [$rd read] {zset2{t}}
            assert_equal [$rd read] {*2}
            assert_equal [$rd read] {*2}
            assert_equal [$rd read] {$1}
            assert_equal [$rd read] {c}
            verify_score_response $rd $resp 3
            assert_equal [$rd read] {*2}
            assert_equal [$rd read] {$1}
            assert_equal [$rd read] {b}
            verify_score_response $rd $resp 2

        }

        $rd close
        r hello 2
    }

    test {ZINTERSTORE regression with two sets, intset+hashtable} {
        r del seta{t} setb{t} setc{t}
        r sadd set1{t} a
        r sadd set2{t} 10
        r zinterstore set3{t} 2 set1{t} set2{t}
    } {0}

    test {ZUNIONSTORE regression, should not create NaN in scores} {
        r zadd z{t} -inf neginf
        r zunionstore out{t} 1 z{t} weights 0
        r zrange out{t} 0 -1 withscores
    } {neginf 0}

    test {ZINTERSTORE #516 regression, mixed sets and ziplist zsets} {
        r sadd one{t} 100 101 102 103
        r sadd two{t} 100 200 201 202
        r zadd three{t} 1 500 1 501 1 502 1 503 1 100
        r zinterstore to_here{t} 3 one{t} two{t} three{t} WEIGHTS 0 0 1
        r zrange to_here{t} 0 -1
    } {100}

    test {ZUNIONSTORE result is sorted} {
        # Create two sets with common and not common elements, perform
        # the UNION, check that elements are still sorted.
        r del one{t} two{t} dest{t}
        set cmd1 [list r zadd one{t}]
        set cmd2 [list r zadd two{t}]
        for {set j 0} {$j < 1000} {incr j} {
            lappend cmd1 [expr rand()] [randomInt 1000]
            lappend cmd2 [expr rand()] [randomInt 1000]
        }
        {*}$cmd1
        {*}$cmd2
        assert {[r zcard one{t}] > 100}
        assert {[r zcard two{t}] > 100}
        r zunionstore dest{t} 2 one{t} two{t}
        set oldscore 0
        foreach {ele score} [r zrange dest{t} 0 -1 withscores] {
            assert {$score >= $oldscore}
            set oldscore $score
        }
    }

    test {ZUNIONSTORE btree-encoded result matches aggregate-max with score collisions and weights} {
        # Result is forced past zset-max-listpack-entries so it lands on the
        # BTREE bulk-build fast path, with heavy score collisions (only 50
        # distinct scores across thousands of members) to exercise the
        # (score, member) tie-break in the same order the B+tree itself
        # expects.
        set orig_listpack_entries [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 8
        r del u1{t} u2{t} udest{t}
        array set expected {}
        set cmd1 [list r zadd u1{t}]
        for {set j 0} {$j < 300} {incr j} {
            set m [format "m%05d" $j]
            set sc [expr {$j % 20}]
            lappend cmd1 $sc $m
            set expected($m) $sc
        }
        {*}$cmd1
        set cmd2 [list r zadd u2{t}]
        for {set j 150} {$j < 450} {incr j} {
            set m [format "m%05d" $j]
            set sc [expr {($j % 20) * 2}]
            lappend cmd2 $sc $m
            if {[info exists expected($m)]} {
                if {$sc > $expected($m)} { set expected($m) $sc }
            } else {
                set expected($m) $sc
            }
        }
        {*}$cmd2
        r zunionstore udest{t} 2 u1{t} u2{t} aggregate max
        assert_encoding btree udest{t}
        assert_equal [array size expected] [r zcard udest{t}]
        set prevscore {}
        set prevele {}
        foreach {ele score} [r zrange udest{t} 0 -1 withscores] {
            assert_equal $expected($ele) $score
            if {$prevscore ne {}} {
                if {$score == $prevscore} {
                    assert {[string compare $ele $prevele] >= 0}
                } else {
                    assert {$score >= $prevscore}
                }
            }
            set prevscore $score
            set prevele $ele
        }
        r config set zset-max-listpack-entries $orig_listpack_entries
    }

    test "ZUNIONSTORE/ZINTERSTORE/ZDIFFSTORE error if using WITHSCORES " {
        assert_error "*ERR*syntax*" {r zunionstore foo{t} 2 zsetd{t} zsetf{t} withscores}
        assert_error "*ERR*syntax*" {r zinterstore foo{t} 2 zsetd{t} zsetf{t} withscores}
        assert_error "*ERR*syntax*" {r zdiffstore foo{t} 2 zsetd{t} zsetf{t} withscores}
    }

    test {ZMSCORE retrieve} {
        r del zmscoretest
        r zadd zmscoretest 10 x
        r zadd zmscoretest 20 y

        r zmscore zmscoretest x y
    } {10 20}

    test {ZMSCORE retrieve from empty set} {
        r del zmscoretest

        r zmscore zmscoretest x y
    } {{} {}}

    test {ZMSCORE retrieve with missing member} {
        r del zmscoretest
        r zadd zmscoretest 10 x

        r zmscore zmscoretest x y
    } {10 {}}

    test {ZMSCORE retrieve single member} {
        r del zmscoretest
        r zadd zmscoretest 10 x
        r zadd zmscoretest 20 y

        r zmscore zmscoretest x
    } {10}

    test {ZMSCORE retrieve requires one or more members} {
        r del zmscoretest
        r zadd zmscoretest 10 x
        r zadd zmscoretest 20 y

        catch {r zmscore zmscoretest} e
        assert_match {*ERR*wrong*number*arg*} $e
    }

    test {ZMSCORE B+tree batches with special and repeated members} {
        r del mscore-batches
        set batch_args {}
        for {set i 0} {$i < 300} {incr i} {
            lappend batch_args [expr {$i - 150}] member:$i
        }
        r zadd mscore-batches {*}$batch_args
        assert_encoding btree mscore-batches
        # Empty, binary, and long enough to be stored outside the leaf.
        set special_members [list "" "a\x00b" "a\x00c" [string repeat x 400] \
            [string repeat y 319] [string repeat y 320]]
        for {set i 0} {$i < [llength $special_members]} {incr i} {
            r zadd mscore-batches [expr {300 + $i}] [lindex $special_members $i]
        }
        set num_special [llength $special_members]
        foreach count {1 2 15 16 17 31 32 33 63 64 65 100} {
            set batch_members {}
            set batch_scores {}
            for {set i 0} {$i < $count} {incr i} {
                if {$i % 3 == 0} {
                    lappend batch_members missing:$i
                    lappend batch_scores {}
                } elseif {$i % 5 == 0} {
                    set special [expr {($i / 5 - 1) % $num_special}]
                    lappend batch_members [lindex $special_members $special]
                    lappend batch_scores [expr {300 + $special}]
                } else {
                    set member [expr {($i * 37) % 23}]
                    lappend batch_members member:$member
                    lappend batch_scores [expr {$member - 150}]
                }
            }
            assert_equal $batch_scores [r zmscore mscore-batches {*}$batch_members]
        }
        # A single member, and one alone after a full batch.
        assert_equal {{}} [r zmscore mscore-batches missing]
        for {set i 0} {$i < $num_special} {incr i} {
            set member [lindex $special_members $i]
            set score [expr {300 + $i}]
            assert_equal $score [r zmscore mscore-batches $member]
            set batch_members [lrepeat 16 missing]
            lappend batch_members $member
            assert_equal [list {*}[lrepeat 16 {}] $score] \
                [r zmscore mscore-batches {*}$batch_members]
        }
        # The same member several times in one batch and across batches.
        set batch_members {}
        set batch_scores {}
        for {set i 0} {$i < 6} {incr i} {
            lappend batch_members member:0 member:0 missing "" missing ""
            lappend batch_scores -150 -150 {} 300 {} 300
        }
        assert_equal $batch_scores [r zmscore mscore-batches {*}$batch_members]
        r del mscore-batches
    }

    test "ZSET commands don't accept the empty strings as valid score" {
        assert_error "*not*float*" {r zadd myzset "" abc}
    }

    test "zunionInterDiffGenericCommand at least 1 input key" {
        assert_error {*at least 1 input key * 'zunion' command} {r zunion 0 key{t}}
        assert_error {*at least 1 input key * 'zunionstore' command} {r zunionstore dst_key{t} 0 key{t}}
        assert_error {*at least 1 input key * 'zinter' command} {r zinter 0 key{t}}
        assert_error {*at least 1 input key * 'zinterstore' command} {r zinterstore dst_key{t} 0 key{t}}
        assert_error {*at least 1 input key * 'zdiff' command} {r zdiff 0 key{t}}
        assert_error {*at least 1 input key * 'zdiffstore' command} {r zdiffstore dst_key{t} 0 key{t}}
        assert_error {*at least 1 input key * 'zintercard' command} {r zintercard 0 key{t}}
    }

    proc stresses {encoding} {
        set original_max_entries [lindex [r config get zset-max-ziplist-entries] 1]
        set original_max_value [lindex [r config get zset-max-ziplist-value] 1]
        set original_packed [lindex [r config get zset-hashpack-encoding] 1]
        if {$encoding == "listpack" || $encoding == "hashpack"} {
            # Little extra to allow proper fuzzing in the sorting stresser
            r config set zset-max-ziplist-entries 256
            r config set zset-max-ziplist-value 64
            r config set zset-hashpack-encoding [expr {$encoding eq "hashpack" ? "yes" : "no"}]
            set elements 128
        } elseif {$encoding == "btree"} {
            r config set zset-max-ziplist-entries 0
            r config set zset-max-ziplist-value 0
            if {$::accurate} {set elements 1000} else {set elements 100}
        } else {
            puts "Unknown sorted set encoding"
            exit
        }

        test "ZSCORE - $encoding" {
            r del zscoretest
            set aux {}
            for {set i 0} {$i < $elements} {incr i} {
                set score [expr rand()]
                lappend aux $score
                r zadd zscoretest $score $i
            }

            assert_encoding $encoding zscoretest
            for {set i 0} {$i < $elements} {incr i} {
                # If an IEEE 754 double-precision number is converted to a decimal string with at
                # least 17 significant digits (reply of zscore), and then converted back to double-precision representation,
                # the final result replied via zscore command must match the original number present on the $aux list.
                # Given Tcl is mostly very relaxed about types (everything is a string) we need to use expr to convert a string to float.
                assert_equal [expr [lindex $aux $i]] [expr [r zscore zscoretest $i]]
            }
        }

        test "ZMSCORE - $encoding" {
            r del zscoretest
            set aux {}
            for {set i 0} {$i < $elements} {incr i} {
                set score [expr rand()]
                lappend aux $score
                r zadd zscoretest $score $i
            }

            assert_encoding $encoding zscoretest
            for {set i 0} {$i < $elements} {incr i} {
                # Check above notes on IEEE 754 double-precision comparison
                assert_equal [expr [lindex $aux $i]] [expr [r zscore zscoretest $i]]
            }
        }

        test "ZSCORE after a DEBUG RELOAD - $encoding" {
            r del zscoretest
            set aux {}
            for {set i 0} {$i < $elements} {incr i} {
                set score [expr rand()]
                lappend aux $score
                r zadd zscoretest $score $i
            }

            r debug reload
            assert_encoding $encoding zscoretest
            for {set i 0} {$i < $elements} {incr i} {
                # Check above notes on IEEE 754 double-precision comparison
                assert_equal [expr [lindex $aux $i]] [expr [r zscore zscoretest $i]]
            }
        } {} {needs:debug}

        test "ZSCORE 17-19 significant digit mantissas (widened fast path) - $encoding" {
            # Exercise the widened fast_float_strtod path that handles
            # mantissas > 2^53 (via __uint128_t arithmetic). ZADD/ZSCORE
            # must round-trip bit-exactly through both zset encodings
            # encoding (parse on ingest, parse again on retrieval). Each
            # input string below parses to a specific IEEE double whose
            # canonical string representation is itself, so `expr` in Tcl
            # re-evaluates to the same numeric value.
            r del zscorewide
            set widecases {
                0.49606648747577575
                0.8731899671198792
                0.34912978268081996
                0.0033318113277969186
                0.9955843393406656
                -0.8731899671198792
            }
            set i 0
            foreach s $widecases {
                r zadd zscorewide $s m$i
                assert_equal [expr $s] [expr [r zscore zscorewide m$i]]
                incr i
            }
            r debug reload
            assert_encoding $encoding zscorewide
            set i 0
            foreach s $widecases {
                assert_equal [expr $s] [expr [r zscore zscorewide m$i]]
                incr i
            }
        } {} {needs:debug}

        test "ZSET sorting stresser - $encoding" {
            set delta 0
            for {set test 0} {$test < 2} {incr test} {
                unset -nocomplain auxarray
                array set auxarray {}
                set auxlist {}
                r del myzset
                for {set i 0} {$i < $elements} {incr i} {
                    if {$test == 0} {
                        set score [expr rand()]
                    } else {
                        set score [expr int(rand()*10)]
                    }
                    set auxarray($i) $score
                    r zadd myzset $score $i
                    # Random update
                    if {[expr rand()] < .2} {
                        set j [expr int(rand()*1000)]
                        if {$test == 0} {
                            set score [expr rand()]
                        } else {
                            set score [expr int(rand()*10)]
                        }
                        set auxarray($j) $score
                        r zadd myzset $score $j
                    }
                }
                foreach {item score} [array get auxarray] {
                    lappend auxlist [list $score $item]
                }
                set sorted [lsort -command zlistAlikeSort $auxlist]
                set auxlist {}
                foreach x $sorted {
                    lappend auxlist [lindex $x 1]
                }

                assert_encoding $encoding myzset
                set fromredis [r zrange myzset 0 -1]
                set delta 0
                for {set i 0} {$i < [llength $fromredis]} {incr i} {
                    if {[lindex $fromredis $i] != [lindex $auxlist $i]} {
                        incr delta
                    }
                }
            }
            assert_equal 0 $delta
        }

        test "ZRANGEBYSCORE fuzzy test, 100 ranges in $elements element sorted set - $encoding" {
            set err {}
            r del zset
            for {set i 0} {$i < $elements} {incr i} {
                r zadd zset [expr rand()] $i
            }

            assert_encoding $encoding zset
            for {set i 0} {$i < 100} {incr i} {
                set min [expr rand()]
                set max [expr rand()]
                if {$min > $max} {
                    set aux $min
                    set min $max
                    set max $aux
                }
                set low [r zrangebyscore zset -inf $min]
                set ok [r zrangebyscore zset $min $max]
                set high [r zrangebyscore zset $max +inf]
                set lowx [r zrangebyscore zset -inf ($min]
                set okx [r zrangebyscore zset ($min ($max]
                set highx [r zrangebyscore zset ($max +inf]

                if {[r zcount zset -inf $min] != [llength $low]} {
                    append err "Error, len does not match zcount\n"
                }
                if {[r zcount zset $min $max] != [llength $ok]} {
                    append err "Error, len does not match zcount\n"
                }
                if {[r zcount zset $max +inf] != [llength $high]} {
                    append err "Error, len does not match zcount\n"
                }
                if {[r zcount zset -inf ($min] != [llength $lowx]} {
                    append err "Error, len does not match zcount\n"
                }
                if {[r zcount zset ($min ($max] != [llength $okx]} {
                    append err "Error, len does not match zcount\n"
                }
                if {[r zcount zset ($max +inf] != [llength $highx]} {
                    append err "Error, len does not match zcount\n"
                }

                foreach x $low {
                    set score [r zscore zset $x]
                    if {$score > $min} {
                        append err "Error, score for $x is $score > $min\n"
                    }
                }
                foreach x $lowx {
                    set score [r zscore zset $x]
                    if {$score >= $min} {
                        append err "Error, score for $x is $score >= $min\n"
                    }
                }
                foreach x $ok {
                    set score [r zscore zset $x]
                    if {$score < $min || $score > $max} {
                        append err "Error, score for $x is $score outside $min-$max range\n"
                    }
                }
                foreach x $okx {
                    set score [r zscore zset $x]
                    if {$score <= $min || $score >= $max} {
                        append err "Error, score for $x is $score outside $min-$max open range\n"
                    }
                }
                foreach x $high {
                    set score [r zscore zset $x]
                    if {$score < $max} {
                        append err "Error, score for $x is $score < $max\n"
                    }
                }
                foreach x $highx {
                    set score [r zscore zset $x]
                    if {$score <= $max} {
                        append err "Error, score for $x is $score <= $max\n"
                    }
                }
            }
            assert_equal {} $err
        }

        test "ZRANGEBYLEX fuzzy test, 100 ranges in $elements element sorted set - $encoding" {
            set lexset {}
            r del zset
            for {set j 0} {$j < $elements} {incr j} {
                set e [randstring 0 30 alpha]
                lappend lexset $e
                r zadd zset 0 $e
            }
            set lexset [lsort -unique $lexset]
            for {set j 0} {$j < 100} {incr j} {
                set min [randstring 0 30 alpha]
                set max [randstring 0 30 alpha]
                set mininc [randomInt 2]
                set maxinc [randomInt 2]
                if {$mininc} {set cmin "\[$min"} else {set cmin "($min"}
                if {$maxinc} {set cmax "\[$max"} else {set cmax "($max"}
                set rev [randomInt 2]
                if {$rev} {
                    set cmd zrevrangebylex
                } else {
                    set cmd zrangebylex
                }

                # Make sure data is the same in both sides
                assert {[r zrange zset 0 -1] eq $lexset}

                # Get the Redis output
                set output [r $cmd zset $cmin $cmax]
                if {$rev} {
                    set outlen [r zlexcount zset $cmax $cmin]
                } else {
                    set outlen [r zlexcount zset $cmin $cmax]
                }

                # Compute the same output via Tcl
                set o {}
                set copy $lexset
                if {(!$rev && [string compare $min $max] > 0) ||
                    ($rev && [string compare $max $min] > 0)} {
                    # Empty output when ranges are inverted.
                } else {
                    if {$rev} {
                        # Invert the Tcl array using Redis itself.
                        set copy [r zrevrange zset 0 -1]
                        # Invert min / max as well
                        lassign [list $min $max $mininc $maxinc] \
                            max min maxinc mininc
                    }
                    foreach e $copy {
                        set mincmp [string compare $e $min]
                        set maxcmp [string compare $e $max]
                        if {
                             ($mininc && $mincmp >= 0 || !$mininc && $mincmp > 0)
                             &&
                             ($maxinc && $maxcmp <= 0 || !$maxinc && $maxcmp < 0)
                        } {
                            lappend o $e
                        }
                    }
                }
                assert {$o eq $output}
                assert {$outlen eq [llength $output]}
            }
        }

        test "ZREMRANGEBYLEX fuzzy test, 100 ranges in $elements element sorted set - $encoding" {
            set lexset {}
            r del zset{t} zsetcopy{t}
            for {set j 0} {$j < $elements} {incr j} {
                set e [randstring 0 30 alpha]
                lappend lexset $e
                r zadd zset{t} 0 $e
            }
            set lexset [lsort -unique $lexset]
            for {set j 0} {$j < 100} {incr j} {
                # Copy...
                r zunionstore zsetcopy{t} 1 zset{t}
                set lexsetcopy $lexset

                set min [randstring 0 30 alpha]
                set max [randstring 0 30 alpha]
                set mininc [randomInt 2]
                set maxinc [randomInt 2]
                if {$mininc} {set cmin "\[$min"} else {set cmin "($min"}
                if {$maxinc} {set cmax "\[$max"} else {set cmax "($max"}

                # Make sure data is the same in both sides
                assert {[r zrange zset{t} 0 -1] eq $lexset}

                # Get the range we are going to remove
                set torem [r zrangebylex zset{t} $cmin $cmax]
                set toremlen [r zlexcount zset{t} $cmin $cmax]
                r zremrangebylex zsetcopy{t} $cmin $cmax
                set output [r zrange zsetcopy{t} 0 -1]

                # Remove the range with Tcl from the original list
                if {$toremlen} {
                    set first [lsearch -exact $lexsetcopy [lindex $torem 0]]
                    set last [expr {$first+$toremlen-1}]
                    set lexsetcopy [lreplace $lexsetcopy $first $last]
                }
                assert {$lexsetcopy eq $output}
            }
        }

        test "ZSET forward/reverse consistency test - $encoding" {
            set diff 0
            for {set j 0} {$j < $elements} {incr j} {
                r zadd myzset [expr rand()] "Element-$j"
                r zrem myzset "Element-[expr int(rand()*$elements)]"
            }

            assert_encoding $encoding myzset
            set l1 [r zrange myzset 0 -1]
            set l2 [r zrevrange myzset 0 -1]
            for {set j 0} {$j < [llength $l1]} {incr j} {
                if {[lindex $l1 $j] ne [lindex $l2 end-$j]} {
                    incr diff
                }
            }
            assert_equal 0 $diff
        }

        test "ZSET ZRANK stress testing - $encoding" {
            set err {}
            r del myzset
            for {set k 0} {$k < 2000} {incr k} {
                set i [expr {$k % $elements}]
                if {[expr rand()] < .2} {
                    r zrem myzset $i
                } else {
                    set score [expr rand()]
                    r zadd myzset $score $i
                    assert_encoding $encoding myzset
                }

                set card [r zcard myzset]
                if {$card > 0} {
                    set index [randomInt $card]
                    set ele [lindex [r zrange myzset $index $index] 0]
                    set rank [r zrank myzset $ele]
                    if {$rank != $index} {
                        set err "$ele RANK is wrong! ($rank != $index)"
                        break
                    }
                }
            }
            assert_equal {} $err
        }

    foreach {pop} {BZPOPMIN BZMPOP_MIN} {
        test "$pop, ZADD + DEL should not awake blocked client" {
            set rd [redis_deferring_client]
            r del zset

            bzpop_command $rd $pop zset 0
            wait_for_blocked_client

            r multi
            r zadd zset 0 foo
            r del zset
            r exec
            r del zset
            r zadd zset 1 bar

            verify_pop_response $pop [$rd read] {zset bar 1} {zset {{bar 1}}}
            $rd close
        }

        test "$pop, ZADD + DEL + SET should not awake blocked client" {
            set rd [redis_deferring_client]
            r del zset

            bzpop_command $rd $pop zset 0
            wait_for_blocked_client

            r multi
            r zadd zset 0 foo
            r del zset
            r set zset foo
            r exec
            r del zset
            r zadd zset 1 bar

            verify_pop_response $pop [$rd read] {zset bar 1} {zset {{bar 1}}}
            $rd close
        }
    }

        test {BZPOPMIN unblock but the key is expired and then block again - reprocessing command} {
            r flushall
            r debug set-active-expire 0
            set rd [redis_deferring_client]

            set start [clock milliseconds]
            $rd bzpopmin zset{t} 1
            wait_for_blocked_clients_count 1

            # The exec will try to awake the blocked client, but the key is expired,
            # so the client will be blocked again during the command reprocessing.
            r multi
            r zadd zset{t} 1 one
            r pexpire zset{t} 100
            r debug sleep 0.2
            r exec

            assert_equal {} [$rd read]
            set end [clock milliseconds]

            # Before the fix in #13004, this time would have been 1200+ (i.e. more than 1200ms),
            # now it should be 1000, but in order to avoid timing issues, we increase the range a bit.
            assert_range [expr $end-$start] 1000 1150

            r debug set-active-expire 1
            $rd close
        } {0} {needs:debug}

        test "BZPOPMIN with same key multiple times should work" {
            set rd [redis_deferring_client]
            r del z1{t} z2{t}

            # Data arriving after the BZPOPMIN.
            $rd bzpopmin z1{t} z2{t} z2{t} z1{t} 0
            wait_for_blocked_client
            r zadd z1{t} 0 a
            assert_equal [$rd read] {z1{t} a 0}
            $rd bzpopmin z1{t} z2{t} z2{t} z1{t} 0
            wait_for_blocked_client
            r zadd z2{t} 1 b
            assert_equal [$rd read] {z2{t} b 1}

            # Data already there.
            r zadd z1{t} 0 a
            r zadd z2{t} 1 b
            $rd bzpopmin z1{t} z2{t} z2{t} z1{t} 0
            assert_equal [$rd read] {z1{t} a 0}
            $rd bzpopmin z1{t} z2{t} z2{t} z1{t} 0
            assert_equal [$rd read] {z2{t} b 1}
            $rd close
        }

    foreach {pop} {BZPOPMIN BZMPOP_MIN} {
        test "MULTI/EXEC is isolated from the point of view of $pop" {
            set rd [redis_deferring_client]
            r del zset

            bzpop_command $rd $pop zset 0
            wait_for_blocked_client

            r multi
            r zadd zset 0 a
            r zadd zset 1 b
            r zadd zset 2 c
            r exec

            verify_pop_response $pop [$rd read] {zset a 0} {zset {{a 0}}}
            $rd close
        }

        test "$pop with variadic ZADD" {
            set rd [redis_deferring_client]
            r del zset
            if {$::valgrind} {after 100}
            bzpop_command $rd $pop zset 0
            wait_for_blocked_client
            if {$::valgrind} {after 100}
            assert_equal 2 [r zadd zset -1 foo 1 bar]
            if {$::valgrind} {after 100}
            verify_pop_response $pop [$rd read] {zset foo -1} {zset {{foo -1}}}
            assert_equal {bar} [r zrange zset 0 -1]
            $rd close
        }

        test "$pop with zero timeout should block indefinitely" {
            set rd [redis_deferring_client]
            r del zset
            bzpop_command $rd $pop zset 0
            wait_for_blocked_client
            after 1000
            r zadd zset 0 foo
            verify_pop_response $pop [$rd read] {zset foo 0} {zset {{foo 0}}}
            $rd close
        }
    }

        r config set zset-max-ziplist-entries $original_max_entries
        r config set zset-max-ziplist-value $original_max_value
        r config set zset-hashpack-encoding $original_packed
    }

    tags {"slow"} {
        stresses hashpack
        stresses listpack
        stresses btree
    }

    test "BZPOP/BZMPOP against wrong type" {
        r set foo{t} bar
        assert_error "*WRONGTYPE*" {r bzpopmin foo{t} 1}
        assert_error "*WRONGTYPE*" {r bzpopmax foo{t} 1}

        assert_error "*WRONGTYPE*" {r bzmpop 1 1 foo{t} min}
        assert_error "*WRONGTYPE*" {r bzmpop 1 1 foo{t} max}
        assert_error "*WRONGTYPE*" {r bzmpop 1 1 foo{t} min count 10}

        r del foo{t}
        r set foo2{t} bar
        assert_error "*WRONGTYPE*" {r bzmpop 1 2 foo{t} foo2{t} min}
        assert_error "*WRONGTYPE*" {r bzmpop 1 2 foo2{t} foo{t} max count 1}
    }

    test "BZMPOP with illegal argument" {
        assert_error "ERR wrong number of arguments for 'bzmpop' command" {r bzmpop}
        assert_error "ERR wrong number of arguments for 'bzmpop' command" {r bzmpop 0 1}
        assert_error "ERR wrong number of arguments for 'bzmpop' command" {r bzmpop 0 1 myzset{t}}

        assert_error "ERR numkeys*" {r bzmpop 1 0 myzset{t} MIN}
        assert_error "ERR numkeys*" {r bzmpop 1 a myzset{t} MIN}
        assert_error "ERR numkeys*" {r bzmpop 1 -1 myzset{t} MAX}

        assert_error "ERR syntax error*" {r bzmpop 1 1 myzset{t} bad_where}
        assert_error "ERR syntax error*" {r bzmpop 1 1 myzset{t} MIN bar_arg}
        assert_error "ERR syntax error*" {r bzmpop 1 1 myzset{t} MAX MIN}
        assert_error "ERR syntax error*" {r bzmpop 1 1 myzset{t} COUNT}
        assert_error "ERR syntax error*" {r bzmpop 1 1 myzset{t} MIN COUNT 1 COUNT 2}
        assert_error "ERR syntax error*" {r bzmpop 1 2 myzset{t} myzset2{t} bad_arg}

        assert_error "ERR count*" {r bzmpop 1 1 myzset{t} MIN COUNT 0}
        assert_error "ERR count*" {r bzmpop 1 1 myzset{t} MAX COUNT a}
        assert_error "ERR count*" {r bzmpop 1 1 myzset{t} MIN COUNT -1}
        assert_error "ERR count*" {r bzmpop 1 2 myzset{t} myzset2{t} MAX COUNT -1}
    }

    test "BZMPOP with multiple blocked clients" {
        set rd1 [redis_deferring_client]
        set rd2 [redis_deferring_client]
        set rd3 [redis_deferring_client]
        set rd4 [redis_deferring_client]
        r del myzset{t} myzset2{t}

        $rd1 bzmpop 0 2 myzset{t} myzset2{t} min count 1
        wait_for_blocked_clients_count 1
        $rd2 bzmpop 0 2 myzset{t} myzset2{t} max count 10
        wait_for_blocked_clients_count 2
        $rd3 bzmpop 0 2 myzset{t} myzset2{t} min count 10
        wait_for_blocked_clients_count 3
        $rd4 bzmpop 0 2 myzset{t} myzset2{t} max count 1
        wait_for_blocked_clients_count 4

        r multi
        r zadd myzset{t} 1 a 2 b 3 c 4 d 5 e
        r zadd myzset2{t} 1 a 2 b 3 c 4 d 5 e
        r exec

        assert_equal {myzset{t} {{a 1}}} [$rd1 read]
        assert_equal {myzset{t} {{e 5} {d 4} {c 3} {b 2}}} [$rd2 read]
        assert_equal {myzset2{t} {{a 1} {b 2} {c 3} {d 4} {e 5}}} [$rd3 read]

        r zadd myzset2{t} 1 a 2 b 3 c
        assert_equal {myzset2{t} {{c 3}}} [$rd4 read]

        r del myzset{t} myzset2{t}
        $rd1 close
        $rd2 close
        $rd3 close
        $rd4 close
    }

    test "BZMPOP propagate as pop with count command to replica" {
        set rd [redis_deferring_client]
        set repl [attach_to_replication_stream]

        # BZMPOP without being blocked.
        r zadd myzset{t} 1 one 2 two 3 three
        r zadd myzset2{t} 4 four 5 five 6 six
        r bzmpop 0 1 myzset{t} min
        r bzmpop 0 2 myzset{t} myzset2{t} max count 10
        r bzmpop 0 2 myzset{t} myzset2{t} max count 10

        # BZMPOP that gets blocked.
        $rd bzmpop 0 1 myzset{t} min count 1
        wait_for_blocked_client
        r zadd myzset{t} 1 one
        $rd bzmpop 0 2 myzset{t} myzset2{t} min count 5
        wait_for_blocked_client
        r zadd myzset{t} 1 one 2 two 3 three
        $rd bzmpop 0 2 myzset{t} myzset2{t} max count 10
        wait_for_blocked_client
        r zadd myzset2{t} 4 four 5 five 6 six

        # Released on timeout.
        assert_equal {} [r bzmpop 0.01 1 myzset{t} max count 10]
        r set foo{t} bar ;# something else to propagate after, so we can make sure the above pop didn't.

        $rd close

        assert_replication_stream $repl {
            {select *}
            {zadd myzset{t} 1 one 2 two 3 three}
            {zadd myzset2{t} 4 four 5 five 6 six}
            {zpopmin myzset{t} 1}
            {zpopmax myzset{t} 2}
            {zpopmax myzset2{t} 3}
            {zadd myzset{t} 1 one}
            {zpopmin myzset{t} 1}
            {zadd myzset{t} 1 one 2 two 3 three}
            {zpopmin myzset{t} 3}
            {zadd myzset2{t} 4 four 5 five 6 six}
            {zpopmax myzset2{t} 3}
            {set foo{t} bar}
        }
        close_replication_stream $repl
    } {} {needs:repl}

    test "BZMPOP should not blocks on non key arguments - #10762" {
        set rd1 [redis_deferring_client]
        set rd2 [redis_deferring_client]
        r del myzset myzset2 myzset3

        $rd1 bzmpop 0 1 myzset min count 10
        wait_for_blocked_clients_count 1
        $rd2 bzmpop 0 2 myzset2 myzset3 max count 10
        wait_for_blocked_clients_count 2

        # These non-key keys will not unblock the clients.
        r zadd 0 100 timeout_value
        r zadd 1 200 numkeys_value
        r zadd min 300 min_token
        r zadd max 400 max_token
        r zadd count 500 count_token
        r zadd 10 600 count_value

        r zadd myzset 1 zset
        r zadd myzset3 1 zset3
        assert_equal {myzset {{zset 1}}} [$rd1 read]
        assert_equal {myzset3 {{zset3 1}}} [$rd2 read]

        $rd1 close
        $rd2 close
    } {0} {cluster:skip}

    test {ZSET order consistency when elements are moved} {
        set original_max [lindex [r config get zset-max-ziplist-entries] 1]
        r config set zset-max-ziplist-entries 0
        for {set times 0} {$times < 10} {incr times} {
            r del zset
            for {set j 0} {$j < 1000} {incr j} {
                r zadd zset [randomInt 50] ele-[randomInt 10]
            }

            # Make sure that element ordering is correct
            set prev_element {}
            set prev_score -1
            foreach {element score} [r zrange zset 0 -1 WITHSCORES] {
                # Assert that elements are in increasing ordering
                assert {
                    $prev_score < $score ||
                    ($prev_score == $score &&
                     [string compare $prev_element $element] == -1)
                }
                set prev_element $element
                set prev_score $score
            }
        }
        r config set zset-max-ziplist-entries $original_max
    }

    test {ZRANGESTORE basic} {
        r flushall
        r zadd z1{t} 1 a 2 b 3 c 4 d
        set res [r zrangestore z2{t} z1{t} 0 -1]
        assert_equal $res 4
        r zrange z2{t} 0 -1 withscores
    } {a 1 b 2 c 3 d 4}

    test {ZRANGESTORE RESP3} {
        r hello 3
        assert_equal [r zrange z2{t} 0 -1 withscores] {{a 1.0} {b 2.0} {c 3.0} {d 4.0}}
        r hello 2
    } 

    test {ZRANGESTORE range} {
        set res [r zrangestore z2{t} z1{t} 1 2]
        assert_equal $res 2
        r zrange z2{t} 0 -1 withscores
    } {b 2 c 3}

    test {ZRANGESTORE BYLEX} {
        set res [r zrangestore z3{t} z1{t} \[b \[c BYLEX]
        assert_equal $res 2
        assert_encoding [small_zset_encoding] z3{t}
        set res [r zrangestore z2{t} z1{t} \[b \[c BYLEX]
        assert_equal $res 2
        r zrange z2{t} 0 -1 withscores
    } {b 2 c 3}

    test {ZRANGESTORE BYSCORE} {
        set res [r zrangestore z4{t} z1{t} 1 2 BYSCORE]
        assert_equal $res 2
        assert_encoding [small_zset_encoding] z4{t}
        set res [r zrangestore z2{t} z1{t} 1 2 BYSCORE]
        assert_equal $res 2
        r zrange z2{t} 0 -1 withscores
    } {a 1 b 2}

    test {ZRANGESTORE BYSCORE LIMIT} {
        set res [r zrangestore z2{t} z1{t} 0 5 BYSCORE LIMIT 0 2]
        assert_equal $res 2
        r zrange z2{t} 0 -1 withscores
    } {a 1 b 2}

    test {ZRANGESTORE BYSCORE REV LIMIT} {
        set res [r zrangestore z2{t} z1{t} 5 0 BYSCORE REV LIMIT 0 2]
        assert_equal $res 2
        r zrange z2{t} 0 -1 withscores
    } {c 3 d 4}

    test {ZRANGE BYSCORE REV LIMIT} {
        r zrange z1{t} 5 0 BYSCORE REV LIMIT 0 2 WITHSCORES
    } {d 4 c 3}

    test {ZRANGESTORE - src key missing} {
        set res [r zrangestore z2{t} missing{t} 0 -1]
        assert_equal $res 0
        r exists z2{t}
    } {0}

    test {ZRANGESTORE - src key wrong type} {
        r zadd z2{t} 1 a
        r set foo{t} bar
        assert_error "*WRONGTYPE*" {r zrangestore z2{t} foo{t} 0 -1}
        r zrange z2{t} 0 -1
    } {a}

    test {ZRANGESTORE - empty range} {
        set res [r zrangestore z2{t} z1{t} 5 6]
        assert_equal $res 0
        r exists z2{t}
    } {0}

    test {ZRANGESTORE BYLEX - empty range} {
        set res [r zrangestore z2{t} z1{t} \[f \[g BYLEX]
        assert_equal $res 0
        r exists z2{t}
    } {0}

    test {ZRANGESTORE BYSCORE - empty range} {
        set res [r zrangestore z2{t} z1{t} 5 6 BYSCORE]
        assert_equal $res 0
        r exists z2{t}
    } {0}

    test {ZRANGE BYLEX} {
        r zrange z1{t} \[b \[c BYLEX
    } {b c}

    test {ZRANGESTORE invalid syntax} {
        catch {r zrangestore z2{t} z1{t} 0 -1 limit 1 2} err
        assert_match "*syntax*" $err
        catch {r zrangestore z2{t} z1{t} 0 -1 WITHSCORES} err
        assert_match "*syntax*" $err
    }

    test {ZRANGESTORE with zset-max-listpack-entries 0 #10767 case} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        r del z1{t} z2{t}
        r zadd z1{t} 1 a
        assert_encoding btree z1{t}
        assert_equal 1 [r zrangestore z2{t} z1{t} 0 -1]
        assert_encoding btree z2{t}
        r config set zset-max-listpack-entries $original_max
    }

    test {ZRANGESTORE with zset-max-listpack-entries 1 dst key should use btree encoding} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 1
        r del z1{t} z2{t} z3{t}
        r zadd z1{t} 1 a 2 b
        assert_equal 1 [r zrangestore z2{t} z1{t} 0 0]
        assert_encoding [small_zset_encoding] z2{t}
        assert_equal 2 [r zrangestore z3{t} z1{t} 0 1]
        assert_encoding btree z3{t}
        r config set zset-max-listpack-entries $original_max
    }

    test {ZADD converts an existing listpack after lowering its limit} {
        set conversion_limit [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 128
        r del conversion{t}
        set conversion_args {}
        for {set i 0} {$i < 40} {incr i} {
            lappend conversion_args $i m$i
        }
        r zadd conversion{t} {*}$conversion_args
        assert_encoding [small_zset_encoding] conversion{t}
        r config set zset-max-listpack-entries 1
        assert_equal 2 [r zadd conversion{t} 1 x 2 y]
        assert_encoding btree conversion{t}
        assert_equal 42 [r zcard conversion{t}]
        foreach {score member} $conversion_args {
            assert_equal $score [r zscore conversion{t} $member]
        }
        r del conversion{t}
        r config set zset-max-listpack-entries $conversion_limit
    }

    test {ZRANGESTORE bulk append during member-index rehash} {
        set old_entries [lindex [r config get zset-max-listpack-entries] 1]
        set old_value [lindex [r config get zset-max-listpack-value] 1]
        r config set zset-max-listpack-entries 128
        r config set zset-max-listpack-value 64
        foreach size {65 127 319 320 4096} {
            foreach count {40 60 100 1000} {
                r del rehash-src{t} rehash-dst{t}
                set elements {}
                for {set j 0} {$j < $count} {incr j} {
                    set member [format %08d $j][string repeat x [expr {$size - 8}]]
                    lappend elements $j $member
                }
                r zadd rehash-src{t} {*}$elements
                set rehash_expected [r zrange rehash-src{t} 0 -1 withscores]
                foreach bounds {{0 -1} {-inf +inf BYSCORE}} {
                    assert_equal $count [r zrangestore rehash-dst{t} rehash-src{t} {*}$bounds]
                    assert_encoding btree rehash-dst{t}
                    assert_equal $rehash_expected [r zrange rehash-dst{t} 0 -1 withscores]
                    # Point reads advance and finish any remaining rehash.
                    foreach {member score} $rehash_expected {
                        assert_equal $score [r zscore rehash-dst{t} $member]
                    }
                }
            }
        }
        r del rehash-src{t} rehash-dst{t}
        r config set zset-max-listpack-entries $old_entries
        r config set zset-max-listpack-value $old_value
    }

    test {ZRANGESTORE btree-encoded result matches expected slice, forward and REV, with score collisions} {
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 8
        r del zsrc{t} zdst_fwd{t} zdst_rev{t} zdst_byscore{t} zdst_byscore_rev{t} zdst_lim{t}
        set cmd [list r zadd zsrc{t}]
        array set expected {}
        for {set j 0} {$j < 500} {incr j} {
            set m [format "member:%04d" $j]
            set sc [expr {$j % 20}]
            lappend cmd $sc $m
            set expected($m) $sc
        }
        {*}$cmd
        assert_encoding btree zsrc{t}

        # Ground truth: the full (score, member) ascending order, matching
        # both zrangestore's own selection order and the B+tree's own order.
        set full_sorted {}
        foreach {ele score} [r zrange zsrc{t} 0 -1 withscores] {
            lappend full_sorted [list $score $ele]
        }
        assert_equal 500 [llength $full_sorted]

        # Forward rank slice -- exercises the new descent-free append fast
        # path directly (ascending direction, BTREE destination).
        r zrangestore zdst_fwd{t} zsrc{t} 100 399
        assert_encoding btree zdst_fwd{t}
        set got_fwd {}
        foreach {ele score} [r zrange zdst_fwd{t} 0 -1 withscores] {
            lappend got_fwd [list $score $ele]
        }
        assert_equal [lrange $full_sorted 100 399] $got_fwd

        # REV rank slice -- too large for a listpack, so ZRANGESTORE walks the
        # mirrored forward range. REV ranks count from the highest score down.
        r zrangestore zdst_rev{t} zsrc{t} 100 399 REV
        assert_encoding btree zdst_rev{t}
        set full_desc [lreverse $full_sorted]
        set expected_rev [lsort -command {apply {{a b} {
            set sa [lindex $a 0]; set sb [lindex $b 0]
            if {$sa != $sb} { return [expr {$sa < $sb ? -1 : 1}] }
            return [string compare [lindex $a 1] [lindex $b 1]]
        }}} [lrange $full_desc 100 399]]
        set got_rev {}
        foreach {ele score} [r zrange zdst_rev{t} 0 -1 withscores] {
            lappend got_rev [list $score $ele]
        }
        assert_equal $expected_rev $got_rev

        # BYSCORE forward -- same fast path, different selection method
        # feeding the same STORE result handler.
        r zrangestore zdst_byscore{t} zsrc{t} 3 7 BYSCORE
        assert_encoding btree zdst_byscore{t}
        set expected_byscore {}
        foreach pair $full_sorted {
            set sc [lindex $pair 0]
            if {$sc >= 3 && $sc <= 7} { lappend expected_byscore $pair }
        }
        set got_byscore {}
        foreach {ele score} [r zrange zdst_byscore{t} 0 -1 withscores] {
            lappend got_byscore [list $score $ele]
        }
        assert_equal $expected_byscore $got_byscore

        # BYSCORE REV -- fast path must NOT engage here either.
        r zrangestore zdst_byscore_rev{t} zsrc{t} 7 3 BYSCORE REV
        assert_encoding btree zdst_byscore_rev{t}
        set got_byscore_rev {}
        foreach {ele score} [r zrange zdst_byscore_rev{t} 0 -1 withscores] {
            lappend got_byscore_rev [list $score $ele]
        }
        assert_equal $expected_byscore $got_byscore_rev

        # BYSCORE with LIMIT offset/count -- forward, still fast-path eligible.
        r zrangestore zdst_lim{t} zsrc{t} 0 19 BYSCORE LIMIT 10 50
        assert_encoding btree zdst_lim{t}
        set expected_lim {}
        foreach pair $full_sorted {
            set sc [lindex $pair 0]
            if {$sc >= 0 && $sc <= 19} { lappend expected_lim $pair }
        }
        set expected_lim [lrange $expected_lim 10 59]
        set got_lim {}
        foreach {ele score} [r zrange zdst_lim{t} 0 -1 withscores] {
            lappend got_lim [list $score $ele]
        }
        assert_equal $expected_lim $got_lim

        r config set zset-max-listpack-entries $original_max
    }

    test {ZRANGESTORE REV rank ranges store the same set as ZRANGE REV} {
        set lim 128
        set lmax [expr {[s arch_bits] == 32 ? 2147483647 : 9223372036854775807}]
        r config set zset-max-listpack-entries $lim
        r config set zset-max-listpack-value 64
        r del zsrc{t} zdst{t}
        # 1000 members over 200 scores, so rank bounds cut through
        # equal-score runs, where the order is by member. One member is
        # longer than zset-max-listpack-value.
        set cmd [list r zadd zsrc{t}]
        for {set j 0} {$j < 1000} {incr j} {
            lappend cmd [expr {($j * 7919) % 200}] [format "m:%04d" $j]
        }
        {*}$cmd
        set long [string repeat x 100]
        r zadd zsrc{t} 150 $long
        assert_encoding btree zsrc{t}
        set lr [r zrevrank zsrc{t} $long]
        # 128 results fit in a listpack and keep the REV walk, 129 do not
        # and are walked forward. A small range holding the long member
        # converts its destination during the store.
        foreach range [list {0 127} {0 128} {12 900} {-300 -1} {-1000000 500} \
                           {0 1000000} {5 3} {5000 6000} \
                           [list [expr {$lr-10}] [expr {$lr+10}]] \
                           [list [expr {-$lmax-1}] $lmax]] {
            set want [lsort -command zlistAlikeSort [lmap {e s} \
                [r zrange zsrc{t} {*}$range REV withscores] {list $s $e}]]
            set n [llength $want]
            assert_equal $n [r zrangestore zdst{t} zsrc{t} {*}$range REV]
            assert_equal $want [lmap {e s} [r zrange zdst{t} 0 -1 withscores] {list $s $e}]
            if {$n == 0} {
                assert_equal 0 [r exists zdst{t}]
            } elseif {$n > $lim || [lsearch -exact -index 1 $want $long] >= 0} {
                assert_encoding btree zdst{t}
            } else {
                assert_encoding [small_zset_encoding] zdst{t}
            }
        }

        # Destination is the source.
        set want [lsort -command zlistAlikeSort [lmap {e s} \
            [r zrange zsrc{t} 2 201 REV withscores] {list $s $e}]]
        assert_equal 200 [r zrangestore zsrc{t} zsrc{t} 2 201 REV]
        assert_equal $want [lmap {e s} [r zrange zsrc{t} 0 -1 withscores] {list $s $e}]

        # A listpack source with integer members, into another key and
        # into itself.
        r del zsrc{t}
        r zadd zsrc{t} 1 1 2 2 3 3 4 4 5 5
        r config set zset-max-listpack-entries 2
        assert_encoding [small_zset_encoding] zsrc{t}
        assert_equal 4 [r zrangestore zdst{t} zsrc{t} 0 3 REV]
        assert_equal {2 2 3 3 4 4 5 5} [r zrange zdst{t} 0 -1 withscores]
        assert_encoding btree zdst{t}
        assert_equal 3 [r zrangestore zsrc{t} zsrc{t} 1 3 REV]
        assert_equal {2 2 3 3 4 4} [r zrange zsrc{t} 0 -1 withscores]
        assert_encoding btree zsrc{t}

        r del zsrc{t} zdst{t}
        set _ {}
    } {} {config:restore}

    test {ZRANGE invalid syntax} {
        catch {r zrange z1{t} 0 -1 limit 1 2} err
        assert_match "*syntax*" $err
        catch {r zrange z1{t} 0 -1 BYLEX WITHSCORES} err
        assert_match "*syntax*" $err
        catch {r zrevrange z1{t} 0 -1 BYSCORE} err
        assert_match "*syntax*" $err
        catch {r zrangebyscore z1{t} 0 -1 REV} err
        assert_match "*syntax*" $err
    }

    proc get_keys {l} {
        set res {}
        foreach {score key} $l {
            lappend res $key
        }
        return $res
    }

    # Check whether the zset members belong to the zset
    proc check_member {mydict res} {
        foreach ele $res {
            assert {[dict exists $mydict $ele]}
        }
    }

    # Check whether the zset members and score belong to the zset
    proc check_member_and_score {mydict res} {
       foreach {key val} $res {
            assert_equal $val [dict get $mydict $key]
        }
    }

    foreach {type contents} "hashpack {1 a 2 b 3 c} listpack {1 a 2 b 3 c} btree {1 a 2 b 3 [randstring 70 90 alpha]}" {
        set original_max_value [lindex [r config get zset-max-ziplist-value] 1]
        set original_packed [lindex [r config get zset-hashpack-encoding] 1]
        r config set zset-hashpack-encoding [expr {$type eq "listpack" ? "no" : "yes"}]
        r config set zset-max-ziplist-value 10
        create_zset myzset $contents
        assert_encoding $type myzset

        test "ZRANDMEMBER - $type" {
            unset -nocomplain myzset
            array set myzset {}
            for {set i 0} {$i < 100} {incr i} {
                set key [r zrandmember myzset]
                set myzset($key) 1
            }
            assert_equal [lsort [get_keys $contents]] [lsort [array names myzset]]
        }
        r config set zset-max-ziplist-value $original_max_value
        r config set zset-hashpack-encoding $original_packed
    }

    test "ZRANDMEMBER with RESP3" {
        r hello 3
        set res [r zrandmember myzset 3 withscores]
        assert_equal [llength $res] 3
        assert_equal [llength [lindex $res 1]] 2

        set res [r zrandmember myzset 3]
        assert_equal [llength $res] 3
        assert_equal [llength [lindex $res 1]] 1
        r hello 2
    }

    test "ZRANDMEMBER count of 0 is handled correctly" {
        r zrandmember myzset 0
    } {}

    test "ZRANDMEMBER with <count> against non existing key" {
        r zrandmember nonexisting_key 100
    } {}

    test "ZRANDMEMBER count overflow" {
        r zadd myzset 0 a
        assert_error {*value is out of range*} {r zrandmember myzset -9223372036854770000 withscores}
        assert_error {*value is out of range*} {r zrandmember myzset -9223372036854775808 withscores}
        assert_error {*value is out of range*} {r zrandmember myzset -9223372036854775808}
    } {}

    # Make sure we can distinguish between an empty array and a null response
    r readraw 1

    test "ZRANDMEMBER count of 0 is handled correctly - emptyarray" {
        r zrandmember myzset 0
    } {*0}

    test "ZRANDMEMBER with <count> against non existing key - emptyarray" {
        r zrandmember nonexisting_key 100
    } {*0}

    r readraw 0

    foreach {type contents} "
        btree {1 a 2 b 3 c 4 d 5 e 6 f 7 g 7 h 9 i 10 [randstring 70 90 alpha]}
        listpack {1 a 2 b 3 c 4 d 5 e 6 f 7 g 7 h 9 i 10 j}
        hashpack {1 a 2 b 3 c 4 d 5 e 6 f 7 g 7 h 9 i 10 j} " {
        test "ZRANDMEMBER with <count> - $type" {
            set original_max_value [lindex [r config get zset-max-ziplist-value] 1]
            set original_packed [lindex [r config get zset-hashpack-encoding] 1]
            r config set zset-hashpack-encoding [expr {$type eq "listpack" ? "no" : "yes"}]
            r config set zset-max-ziplist-value 10
            create_zset myzset $contents
            assert_encoding $type myzset

            # create a dict for easy lookup
            set mydict [dict create {*}[r zrange myzset 0 -1 withscores]]

            # We'll stress different parts of the code, see the implementation
            # of ZRANDMEMBER for more information, but basically there are
            # four different code paths.

            # PATH 1: Use negative count.

            # 1) Check that it returns repeated elements with and without values.
            # 2) Check that all the elements actually belong to the original zset.
            set res [r zrandmember myzset -20]
            assert_equal [llength $res] 20
            check_member $mydict $res

            set res [r zrandmember myzset -1001]
            assert_equal [llength $res] 1001
            check_member $mydict $res

            # again with WITHSCORES
            set res [r zrandmember myzset -20 withscores]
            assert_equal [llength $res] 40
            check_member_and_score $mydict $res

            set res [r zrandmember myzset -1001 withscores]
            assert_equal [llength $res] 2002
            check_member_and_score $mydict $res

            # Test random uniform distribution
            # df = 9, 40 means 0.00001 probability
            set res [r zrandmember myzset -1000]
            assert_lessthan [chi_square_value $res] 40
            check_member $mydict $res

            # 3) Check that eventually all the elements are returned.
            #    Use both WITHSCORES and without
            unset -nocomplain auxset
            set iterations 1000
            while {$iterations != 0} {
                incr iterations -1
                if {[expr {$iterations % 2}] == 0} {
                    set res [r zrandmember myzset -3 withscores]
                    foreach {key val} $res {
                        dict append auxset $key $val
                    }
                } else {
                    set res [r zrandmember myzset -3]
                    foreach key $res {
                        dict append auxset $key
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
                set res [r zrandmember myzset $size]
                assert_equal [llength $res] 10
                assert_equal [lsort $res] [lsort [dict keys $mydict]]
                check_member $mydict $res

                # again with WITHSCORES
                set res [r zrandmember myzset $size withscores]
                assert_equal [llength $res] 20
                assert_equal [lsort $res] [lsort $mydict]
                check_member_and_score $mydict $res
            }

            # PATH 3: Ask almost as elements as there are in the set.
            # For btree the implementation walks the set once and selects
            # each element with probability needed/remaining.
            #
            # PATH 4: Ask a number of elements definitely smaller than
            # the set size.
            #
            # We can test both the code paths just changing the size but
            # using the same code.
            foreach size {1 2 8} {
                # 1) Check that all the elements actually belong to the
                # original set.
                set res [r zrandmember myzset $size]
                assert_equal [llength $res] $size
                check_member $mydict $res

                # again with WITHSCORES
                set res [r zrandmember myzset $size withscores]
                assert_equal [llength $res] [expr {$size * 2}]
                check_member_and_score $mydict $res

                # 2) Check that eventually all the elements are returned.
                #    Use both WITHSCORES and without
                unset -nocomplain auxset
                unset -nocomplain allkey
                set iterations [expr {1000 / $size}]
                set all_ele_return false
                while {$iterations != 0} {
                    incr iterations -1
                    if {[expr {$iterations % 2}] == 0} {
                        set res [r zrandmember myzset $size withscores]
                        foreach {key value} $res {
                            dict append auxset $key $value
                            lappend allkey $key
                        }
                    } else {
                        set res [r zrandmember myzset $size]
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
        r config set zset-max-ziplist-value $original_max_value
        r config set zset-hashpack-encoding $original_packed
    }

    foreach type {hashpack listpack btree} {
        test "ZRANDMEMBER with a count of at least the size and integer members - $type" {
            # Members that look like integers are stored as integers in a
            # hashpack or a listpack, and must be replied with their original
            # spelling.
            set original_packed [lindex [r config get zset-hashpack-encoding] 1]
            r config set zset-hashpack-encoding [expr {$type eq "listpack" ? "no" : "yes"}]
            set contents {0 -5 1 007 2 10 3 9223372036854775807 4 -9223372036854775808 5 a}
            if {$type eq "btree"} {lappend contents 6 [string repeat x 100]}
            create_zset myzset $contents
            r config set zset-hashpack-encoding $original_packed
            assert_encoding $type myzset
            set size [r zcard myzset]

            set members [lsort [r zrange myzset 0 -1]]
            set pairs {}
            foreach {m s} [r zrange myzset 0 -1 withscores] {lappend pairs [list $m $s]}
            foreach count [list $size 100] {
                assert_equal $members [lsort [r zrandmember myzset $count]]
                set got {}
                foreach {m s} [r zrandmember myzset $count withscores] {lappend got [list $m $s]}
                assert_equal [lsort $pairs] [lsort $got]
            }

            # Use a separate client, so a failed assertion cannot leave the
            # shared client in RESP3.
            set rr [redis_client]
            $rr hello 3
            set pairs [lsort [$rr zrange myzset 0 -1 withscores]]
            foreach count [list $size 100] {
                assert_equal $members [lsort [$rr zrandmember myzset $count]]
                assert_equal $pairs [lsort [$rr zrandmember myzset $count withscores]]
            }
            $rr close
        }
    }

    test "ZRANDMEMBER count > size/3 - btree" {
        # PATH 2 and PATH 3 on a btree large enough for PATH 3 to sample
        # (67 is the smallest PATH 3 count for 200 members), in both
        # protocols. Every fourth member is long enough to be stored outside
        # the tree node, and scores repeat.
        set original_max [lindex [r config get zset-max-listpack-entries] 1]
        r config set zset-max-listpack-entries 0
        set code [catch {
            r del myzset
            for {set i 0} {$i < 200} {incr i} {
                set m "member:$i"
                if {$i % 4 == 0} {append m [string repeat x 330]}
                r zadd myzset [expr {$i % 7}] $m
            }
            assert_encoding btree myzset

            foreach proto {2 3} {
                r hello $proto
                set mydict [dict create {*}[concat {*}[r zrange myzset 0 -1 withscores]]]
                foreach count {67 120 200 300} {
                    set want [expr {min($count, 200)}]
                    set res [r zrandmember myzset $count withscores]
                    if {$proto == 3} {
                        assert_equal 2 [llength [lindex $res 0]]
                        set res [concat {*}$res]
                    }
                    assert_equal [expr {$want * 2}] [llength $res]
                    assert_equal $want [dict size [dict create {*}$res]]
                    check_member_and_score $mydict $res
                    if {$count < 200} {
                        # Only the PATH 3 walk returns a sample in descending
                        # score order; PATH 4 returns it in random order.
                        set prev [lindex $res 1]
                        foreach {m score} $res {
                            assert {$score <= $prev}
                            set prev $score
                        }
                    }
                }
            }
            r hello 2

            # Each of 200 members is in a reply with probability 120/200, so
            # after 1000 calls the chi-square value of a uniform sampler is
            # about 80 (sd about 8).
            set allkey {}
            for {set i 0} {$i < 1000} {incr i} {
                set res [r zrandmember myzset 120]
                assert_equal 120 [llength [lsort -unique $res]]
                lappend allkey {*}$res
            }
            assert_lessthan [chi_square_value $allkey] 200
        } err opts]
        # Restore the config even when an assertion fails (catch rather than
        # try/finally, since the suite still supports Tcl 8.5).
        r config set zset-max-listpack-entries $original_max
        if {$code} {error $err [dict get $opts -errorinfo]}
    }

    test {zset score double range} {
        set dblmax 179769313486231570814527423731704356798070567525844996598917476803157260780028538760589558632766878171540458953514382464234321326889464182768467546703537516986049910576551282076245490090389328944075868508455133942304583236903222948165808559332123348274797826204144723168738177180919299881250404026184124858368.00000000000000000
        r del zz
        r zadd zz $dblmax dblmax
        assert_encoding [small_zset_encoding] zz
        r zscore zz dblmax
    } {1.7976931348623157e+308}

    test {zunionInterDiffGenericCommand acts on SET and ZSET} {
        r del set_small{t} set_big{t} zset_small{t} zset_big{t} zset_dest{t}

        foreach set_type {intset listpack hashtable} {
            # Restore all default configurations before each round of testing.
            r config set set-max-intset-entries 512
            r config set set-max-listpack-entries 128
            r config set zset-max-listpack-entries 128

            r del set_small{t} set_big{t}

            if {$set_type == "intset"} {
                r sadd set_small{t} 1 2 3
                r sadd set_big{t} 1 2 3 4 5
                assert_encoding intset set_small{t}
                assert_encoding intset set_big{t}
            } elseif {$set_type == "listpack"} {
                # Add an "a" and then remove it, make sure the set is listpack encoding.
                r sadd set_small{t} a 1 2 3
                r sadd set_big{t} a 1 2 3 4 5
                r srem set_small{t} a
                r srem set_big{t} a
                assert_encoding listpack set_small{t}
                assert_encoding listpack set_big{t}
            } elseif {$set_type == "hashtable"} {
                r config set set-max-intset-entries 0
                r config set set-max-listpack-entries 0
                r sadd set_small{t} 1 2 3
                r sadd set_big{t} 1 2 3 4 5
                assert_encoding hashtable set_small{t}
                assert_encoding hashtable set_big{t}
            }

            foreach zset_type {hashpack listpack btree} {
                r del zset_small{t} zset_big{t}

                if {$zset_type == "hashpack" || $zset_type == "listpack"} {
                    r config set zset-hashpack-encoding [expr {$zset_type eq "hashpack" ? "yes" : "no"}]
                    r zadd zset_small{t} 1 1 2 2 3 3
                    r zadd zset_big{t} 1 1 2 2 3 3 4 4 5 5
                    r config set zset-hashpack-encoding yes
                    assert_encoding $zset_type zset_small{t}
                    assert_encoding $zset_type zset_big{t}
                } elseif {$zset_type == "btree"} {
                    r config set zset-max-listpack-entries 0
                    r zadd zset_small{t} 1 1 2 2 3 3
                    r zadd zset_big{t} 1 1 2 2 3 3 4 4 5 5
                    assert_encoding btree zset_small{t}
                    assert_encoding btree zset_big{t}
                }

                # Test one key is big and one key is small separately.
                # The reason for this is because we will sort the sets from smallest to largest.
                # So set one big key and one small key, then the test can cover more code paths.
                foreach {small_or_big set_key zset_key} {
                    small set_small{t} zset_big{t}
                    big set_big{t} zset_small{t}
                } {
                    # The result of these commands are not related to the order of the keys.
                    assert_equal {1 2 3 4 5} [lsort [r zunion 2 $set_key $zset_key]]
                    assert_equal {5} [r zunionstore zset_dest{t} 2 $set_key $zset_key]
                    assert_equal {1 2 3} [lsort [r zinter 2 $set_key $zset_key]]
                    assert_equal {3} [r zinterstore zset_dest{t} 2 $set_key $zset_key]
                    assert_equal {3} [r zintercard 2 $set_key $zset_key]

                    # The result of sdiff is related to the order of the keys.
                    if {$small_or_big == "small"} {
                        assert_equal {} [r zdiff 2 $set_key $zset_key]
                        assert_equal {0} [r zdiffstore zset_dest{t} 2 $set_key $zset_key]
                    } else {
                        assert_equal {4 5} [lsort [r zdiff 2 $set_key $zset_key]]
                        assert_equal {2} [r zdiffstore zset_dest{t} 2 $set_key $zset_key]
                    }
                }
            }
        }

        r config set set-max-intset-entries 512
        r config set set-max-listpack-entries 128
        r config set zset-max-listpack-entries 128
    }

    foreach type {single multiple single_multiple} {
        test "ZADD overflows the maximum allowed elements in a listpack - $type" {
            r del myzset

            set max_entries 64
            set original_max [lindex [r config get zset-max-listpack-entries] 1]
            r config set zset-max-listpack-entries $max_entries

            if {$type == "single"} {
                # All are single zadd commands.
                for {set i 0} {$i < $max_entries} {incr i} { r zadd myzset $i $i }
            } elseif {$type == "multiple"} {
                # One zadd command to add all elements.
                set args {}
                for {set i 0} {$i < $max_entries * 2} {incr i} { lappend args $i }
                r zadd myzset {*}$args
            } elseif {$type == "single_multiple"} {
                # First one zadd adds an element (creates a key) and then one zadd adds all elements.
                r zadd myzset 1 1
                set args {}
                for {set i 0} {$i < $max_entries * 2} {incr i} { lappend args $i }
                r zadd myzset {*}$args
            }

            assert_encoding [small_zset_encoding] myzset
            assert_equal $max_entries [r zcard myzset]
            assert_equal 1 [r zadd myzset 1 b]
            assert_encoding btree myzset
            assert_equal [expr {$max_entries + 1}] [r zcard myzset]
            assert {[r zscore myzset 1] ne {}}

            r config set zset-max-listpack-entries $original_max
        }
    }

    if {$::debug_defrag} {
        test "Active defrag relocates all B+ tree zset pages" {
            r config set activedefrag no
            r config set hz 100
            r config set active-defrag-threshold-lower 0
            r config set active-defrag-threshold-upper 1
            r config set active-defrag-ignore-bytes 1
            r config set active-defrag-cycle-min 75
            r config set active-defrag-cycle-max 75
            r config set active-defrag-max-scan-fields 10
            r config set zset-max-listpack-entries 0
            r del defrag-zset

            # The last insertion starts an index resize and leaves both hash
            # table allocations alive for the forced defrag pass.
            set elements 7937
            set args {}
            for {set i 0} {$i < $elements} {incr i} {
                set member [format "member:%05d" $i]
                if {$i >= 5000 && $i % 100 == 0} {
                    append member [string repeat x 512]
                }
                lappend args $i $member
            }
            assert_equal $elements [r zadd defrag-zset {*}$args]
            assert_encoding btree defrag-zset
            set digest [debug_digest]

            r config resetstat
            r config set activedefrag yes
            wait_for_condition 1000 10 {
                [s active_defrag_hits] > 1000
            } else {
                fail "Active defrag did not relocate the B+ tree pages"
            }
            r config set activedefrag no
            wait_for_condition 1000 10 {
                [s active_defrag_running] == 0
            } else {
                fail "Active defrag did not stop"
            }

            assert_equal $elements [r zcard defrag-zset]
            assert_equal 1234 [r zscore defrag-zset member:01234]
            assert_equal 1234 [r zrank defrag-zset member:01234]
            assert_equal {member:00000 member:00001 member:00002} \
                [r zrange defrag-zset 0 2]

            # Exercise the tree and member index after their allocations move.
            assert_equal 0 [r zadd defrag-zset 99999 member:01234]
            assert_equal [expr {$elements - 1}] \
                         [r zrank defrag-zset member:01234]
            assert_equal 0 [r zadd defrag-zset 1234 member:01234]
            assert_equal 1 [r zrem defrag-zset member:04321]
            assert_equal 1 [r zadd defrag-zset 4321 member:04321]
            assert_equal $digest [debug_digest]
            assert_equal OK [r save]

            # Small trees are moved immediately instead of being queued.
            r del defrag-zset
            r config set active-defrag-max-scan-fields 100
            assert_equal 5 [r zadd defrag-zset 1 one 2 two 3 three 4 four 5 five]
            assert_encoding btree defrag-zset
            set digest [debug_digest]

            r config resetstat
            r config set activedefrag yes
            wait_for_condition 1000 10 {
                [s active_defrag_hits] > 4
            } else {
                fail "Active defrag did not relocate the small B+ tree"
            }
            r config set activedefrag no
            wait_for_condition 1000 10 {
                [s active_defrag_running] == 0
            } else {
                fail "Active defrag did not stop"
            }

            assert_equal {one two three four five} \
                [r zrange defrag-zset 0 -1]
            assert_equal 3 [r zscore defrag-zset three]
            assert_equal $digest [debug_digest]
            assert_equal OK [r save]
        }
    }
}

start_server {tags {"zset needs:debug"}} {
    # The hashpack encoding against the two other ones. Every command runs on a
    # hashpack, a listpack and a B+ tree set holding the same members, and the
    # replies must match.
    set zpk_keys {zpk:zp{t} zpk:lp{t} zpk:bt{t}}

    proc zpk_create {key encoding} {
        r del $key
        r config set zset-hashpack-encoding [expr {$encoding eq "listpack" ? "no" : "yes"}]
        r config set zset-max-listpack-entries [expr {$encoding eq "btree" ? 0 : 128}]
        r zadd $key 0 zpk:seed
        r zrem $key zpk:seed
        r zadd $key 0 zpk:seed
        r config set zset-max-listpack-entries 128
        r config set zset-hashpack-encoding yes
        assert_encoding $encoding $key
    }

    proc zpk_reset {} {
        foreach key {zpk:zp{t} zpk:lp{t} zpk:bt{t}} enc {hashpack listpack btree} {
            zpk_create $key $enc
        }
    }

    # Recreate the sets with their encodings once a command emptied them.
    proc zpk_ensure {} {
        if {![r exists zpk:zp{t}]} {
            assert_equal 0 [r exists zpk:lp{t}]
            assert_equal 0 [r exists zpk:bt{t}]
            zpk_reset
        }
    }

    # Run a command on every set, check the replies are the same, return one.
    proc zpk_cmd {keys args} {
        set replies {}
        foreach key $keys {
            set cmd [string map [list KEY $key] $args]
            if {[catch {r {*}$cmd} reply]} {set reply "ERR:$reply"}
            lappend replies $reply
        }
        foreach reply [lrange $replies 1 end] {
            if {$reply ne [lindex $replies 0]} {
                fail "'$args' differs: $replies"
            }
        }
        return [lindex $replies 0]
    }

    set ::zpk_members {a b c aa ab bb zz 0 1 -1 7 42 127 128 -128 -129 32767 32768
        9223372036854775807 -9223372036854775808 007 +1 -0 00 { 1} {} "x\x00y"
        member:000001 member:000002 member:000003 1.5 {long member name with spaces}}
    # No -0: the B+ tree keeps its sign while listpacks and hashpacks store 0
    # (see the -0.0 test below), so the three replies would differ.
    set ::zpk_scores {0 1 -1 2 3 10 100 1000 1e6 2147483648 140737488355328
        9007199254740993 1.5 -2.25 0.1 3.14159 inf -inf 1e300 -1e-300 42}

    proc zpk_member {} {
        set m $::zpk_members
        lindex $m [expr {int(rand() * [llength $m])}]
    }
    proc zpk_score {lex} {
        set s $::zpk_scores
        if {$lex} {return 0}
        if {rand() < 0.3} {return [expr {int(rand() * 20) - 10}]}
        lindex $s [expr {int(rand() * [llength $s])}]
    }
    proc zpk_bound {} {
        set r [expr {rand()}]
        if {$r < 0.1} {return -inf}
        if {$r < 0.2} {return +inf}
        set s [zpk_score 0]
        if {$s eq "inf" || $s eq "-inf"} {return $s}
        if {rand() < 0.3} {return "($s"}
        return $s
    }
    proc zpk_lexbound {} {
        set r [expr {rand()}]
        if {$r < 0.1} {return -}
        if {$r < 0.2} {return +}
        return [expr {rand() < 0.5 ? "\[" : "("}][zpk_member]
    }

    foreach {lex resp iters} {0 2 1500 1 2 1500 0 3 500} {
        test "hashpack, listpack and btree give the same replies - [expr {$lex ? {equal scores} : {mixed scores}}][expr {$resp == 3 ? { RESP3} : {}}]" {
            r hello $resp
            zpk_reset
            set all $zpk_keys
            # Lex ranges are only defined when all scores are equal, and the
            # B+ tree answers them its own way otherwise.
            set lexkeys [expr {$lex ? $zpk_keys : [lrange $zpk_keys 0 1]}]
            for {set i 0} {$i < $iters} {incr i} {
                zpk_ensure
                set op [expr {int(rand() * 20)}]
                switch $op {
                    0 - 1 - 2 - 3 {
                        set pairs {}
                        for {set j 0} {$j < 1 + int(rand() * 3)} {incr j} {
                            lappend pairs [zpk_score $lex] [zpk_member]
                        }
                        set flags {}
                        foreach f {NX XX GT LT CH} {if {rand() < 0.15} {lappend flags $f}}
                        zpk_cmd $all zadd KEY {*}$flags {*}$pairs
                    }
                    4 {
                        zpk_cmd $all zadd KEY INCR [zpk_score $lex] [zpk_member]
                    }
                    5 {
                        if {!$lex} {zpk_cmd $all zincrby KEY [zpk_score 0] [zpk_member]}
                    }
                    6 - 7 {zpk_cmd $all zrem KEY [zpk_member] [zpk_member]}
                    8 {if {rand() < 0.3} {zpk_cmd $all zremrangebyscore KEY [zpk_bound] [zpk_bound]}}
                    9 {
                        if {rand() < 0.3} {
                            zpk_cmd $all zremrangebyrank KEY [expr {int(rand() * 10)}] [expr {int(rand() * 20) - 5}]
                        }
                    }
                    10 {if {$lex && rand() < 0.3} {zpk_cmd $all zremrangebylex KEY [zpk_lexbound] [zpk_lexbound]}}
                    11 {
                        set m [zpk_member]
                        zpk_cmd $all zscore KEY $m
                        zpk_cmd $all zmscore KEY $m [zpk_member] [zpk_member]
                        zpk_cmd $all zrank KEY $m withscore
                        zpk_cmd $all zrevrank KEY $m
                    }
                    12 {
                        zpk_cmd $all zcount KEY [zpk_bound] [zpk_bound]
                        zpk_cmd $lexkeys zlexcount KEY [zpk_lexbound] [zpk_lexbound]
                    }
                    13 {
                        set start [expr {int(rand() * 20) - 10}]
                        set stop [expr {int(rand() * 20) - 5}]
                        zpk_cmd $all zrange KEY $start $stop withscores
                        zpk_cmd $all zrange KEY $start $stop rev
                    }
                    14 {
                        set limit [list limit [expr {int(rand() * 5)}] [expr {int(rand() * 6) - 1}]]
                        zpk_cmd $all zrange KEY [zpk_bound] [zpk_bound] byscore withscores {*}$limit
                        zpk_cmd $all zrange KEY [zpk_bound] [zpk_bound] byscore rev {*}$limit
                        zpk_cmd $all zrangebyscore KEY [zpk_bound] [zpk_bound]
                    }
                    15 {
                        set limit [list limit [expr {int(rand() * 5)}] [expr {int(rand() * 6) - 1}]]
                        zpk_cmd $lexkeys zrange KEY [zpk_lexbound] [zpk_lexbound] bylex {*}$limit
                        zpk_cmd $lexkeys zrevrangebylex KEY [zpk_lexbound] [zpk_lexbound]
                    }
                    16 {
                        set count [expr {int(rand() * 4) + 1}]
                        # Popped members are random only in the blocking
                        # forms' timing, so compare the plain ones.
                        zpk_cmd $all [lindex {zpopmin zpopmax} [expr {int(rand() * 2)}]] KEY $count
                    }
                    17 {
                        # Random replies can't match, but their size can.
                        set n [zpk_cmd $all zcard KEY]
                        foreach key $all {
                            set got [r zrandmember $key 5]
                            assert_equal [expr {min(5, $n)}] [llength $got]
                            assert_equal [expr {$n ? 7 : 0}] [llength [r zrandmember $key -7]]
                        }
                    }
                    18 {
                        # ZSCAN sends a whole small set in one reply.
                        set got [lindex [r zscan zpk:zp{t} 0 count 1000] 1]
                        assert_equal [lindex [r zscan zpk:lp{t} 0] 1] $got
                        assert_equal [expr {2 * [r zcard zpk:lp{t}]}] [llength $got]
                    }
                    19 {
                        zpk_cmd $all zrange KEY 0 -1 withscores
                    }
                }
                if {[r exists zpk:zp{t}]} {
                    zpk_cmd $all zrange KEY 0 -1 withscores
                    zpk_cmd $all debug digest-value KEY
                    assert_encoding hashpack zpk:zp{t}
                    assert_encoding listpack zpk:lp{t}
                    assert_encoding btree zpk:bt{t}
                }
            }
            r hello 2
        }
    }

    test {hashpack widens its score tier and narrows it again} {
        r del zw
        r zadd zw 1 a -5 b
        assert_match {*hashpack_tier:int8*} [r debug object zw]
        # The integer tiers end at +-2^62, where d2string() stops printing
        # exact integers; the next double up is text, even though it prints
        # as digits too.
        foreach {score member tier} {
            1000 c int16
            -8000000 d int24
            2000000000 e int32
            140737488355327 f int48
            -140737488355328 g int48
            140737488355328 h int64
            4611686018427387904 j int64
            -4611686018427387904 k int64
            4611686018427388928 l text21
            0.5 i text21
        } {
            r zadd zw $score $member
            assert_encoding hashpack zw
            assert_match "*hashpack_tier:$tier" [r debug object zw]
        }
        assert_equal {k -4611686018427387904 g -140737488355328 d -8000000 b -5 i 0.5 a 1 c 1000 e 2000000000 f 140737488355327 h 140737488355328 j 4611686018427387904 l 4611686018427389000} \
            [r zrange zw 0 -1 withscores]
        # Each change that takes away the score the tier is as wide for
        # narrows it: deletes, updates, range deletes and pops.
        foreach {cmd tier} {
            {zrem zw k} text20
            {zrem zw l} text20
            {zrem zw i} int64
            {zrem zw j h} int48
            {zrem zw f g} int32
            {zadd zw xx 1000 e} int24
            {zremrangebyscore zw -8000000 -8000000} int16
            {zpopmax zw 2} int8
        } {
            r {*}$cmd
            assert_match "*hashpack_tier:$tier" [r debug object zw]
        }
        assert_equal {b -5 a 1} [r zrange zw 0 -1 withscores]
        r debug reload
        assert_match {*hashpack_tier:int8} [r debug object zw]
        assert_equal {b -5 a 1} [r zrange zw 0 -1 withscores]
        # A text tier narrows to a narrower text tier, and an update that
        # widens it still narrows for the score it replaced.
        r del zt
        r zadd zt 0.5 a 1.2345678 b
        assert_match {*hashpack_tier:text10} [r debug object zt]
        r zadd zt xx 1.5 b
        assert_match {*hashpack_tier:text4} [r debug object zt]
        r del zt
        r zadd zt 100000 a 7 b
        r zadd zt xx 0.5 a
        assert_match {*hashpack_tier:text4} [r debug object zt]
        assert_equal {a 0.5 b 7} [r zrange zt 0 -1 withscores]
        # Digits alone don't make an integer an integer tier holds: past
        # 2^62 a score is text even when it prints as 19 digits or more.
        foreach big {4611686018427389000 -1.2345678901234567e23} {
            r del zt
            r zadd zt $big a 5 b
            assert_match {*hashpack_tier:text*} [r debug object zt]
            r zrem zt a
            assert_match {*hashpack_tier:int8} [r debug object zt]
        }
    }

    test {hashpack takes back its memory once a wide score is gone} {
        r del zn
        for {set i 0} {$i < 100} {incr i} {r zadd zn $i member:$i}
        set before [r memory usage zn]
        r zadd zn -1.2345678901234567e23 wide
        assert_match {*hashpack_tier:text*} [r debug object zn]
        r zrem zn wide
        assert_match {*hashpack_tier:int8} [r debug object zn]
        assert_equal $before [r memory usage zn]
        # A GEO set's scores are 52-bit integers: an integer tier.
        r del zgeo
        r geoadd zgeo 13.361389 38.115556 Palermo 15.087269 37.502669 Catania
        assert_match {*hashpack_tier:int64} [r debug object zgeo]
    }

    test {hashpack loads in the narrowest tier, whatever the payload says} {
        # One member "a" whose score slot is 'slot' in tier 'tier'.
        proc zpk_payload {tier slot} {
            set bytes [expr {8 + [string length $slot] + 3}]
            set blob [binary format iscca*cca1 $bytes 1 $tier 0 $slot 0 1 a]
            binary format cca*sw 37 $bytes $blob 17 0
        }
        r debug set-skip-checksum-validation 1
        foreach {tier slot score want} [list \
            8 [binary format w 1] 1 int8 \
            0x4a "\0015[string repeat \x00 8]" 5 int8 \
            0x4a "\0031.5[string repeat \x00 6]" 1.5 text4 \
        ] {
            r restore zload 0 [zpk_payload $tier $slot] replace
            assert_encoding hashpack zload
            assert_match "*hashpack_tier:$want" [r debug object zload]
            assert_equal $score [r zscore zload a]
        }
        # A hashpack with no members is an empty key, which RESTORE refuses.
        set empty [binary format cca*sw 37 8 [binary format iscc 8 0 1 0] 17 0]
        assert_error {*Bad data format*} {r restore zempty 0 $empty}
        assert_equal 0 [r exists zempty]
        r debug set-skip-checksum-validation 0
    }

    test {hashpack results built in one pass match listpack ones} {
        set scores {0 1 -1 1.5 -2.25 inf -inf 1e300 140737488355328
            4611686018427387904 4611686018427388928 3471579339700058}
        r del zsrc{t} zsrc2{t} zsrc3{t} zd1{t} zd2{t} zd3{t} zbt{t}
        set i 0
        foreach s $scores {
            r zadd zsrc{t} $s m$i
            r zadd zsrc2{t} $s [expr {$i * 7}]
            incr i
        }
        # A skiplist result converted to the small encoding.
        foreach packed {yes no} dst {zd1{t} zd2{t}} {
            r config set zset-hashpack-encoding $packed
            r zunionstore $dst 2 zsrc{t} zsrc2{t} WEIGHTS 1 2
        }
        r config set zset-hashpack-encoding yes
        assert_encoding hashpack zd1{t}
        assert_encoding listpack zd2{t}
        assert_equal [r zrange zd2{t} 0 -1 withscores] [r zrange zd1{t} 0 -1 withscores]
        assert_equal [r debug digest-value zd2{t}] [r debug digest-value zd1{t}]
        # A small B+ tree set loaded from an RDB file.
        r config set zset-max-listpack-entries 0
        foreach {m s} [r zrange zd2{t} 0 -1 withscores] {r zadd zbt{t} $s $m}
        assert_encoding btree zbt{t}
        r config set zset-max-listpack-entries 128
        r debug reload
        assert_encoding hashpack zbt{t}
        assert_equal [r zrange zd2{t} 0 -1 withscores] [r zrange zbt{t} 0 -1 withscores]
        assert_equal [r debug digest-value zd2{t}] [r debug digest-value zbt{t}]
        # Short text scores and a longer integer one: in a text tier the
        # integer is text too, so it sizes the slots.
        r zadd zsrc3{t} 0.5 a 123456 b
        r zunionstore zd3{t} 1 zsrc3{t}
        assert_match {*hashpack_tier:text7*} [r debug object zsrc3{t}]
        assert_match {*hashpack_tier:text7*} [r debug object zd3{t}]
        assert_equal {a 0.5 b 123456} [r zrange zd3{t} 0 -1 withscores]
    }

    test {hashpack loads a listpack past 256 members and past 65535 entries} {
        set old_limit [lindex [r config get zset-max-listpack-entries] 1]
        r del zlarge{t}
        # Built as a B+ tree, saved and loaded as a listpack, then as a hashpack.
        r config set zset-max-listpack-entries 0
        set args {}
        for {set i 0} {$i < 33000} {incr i} {lappend args [expr {$i % 1000}] m$i}
        r zadd zlarge{t} {*}$args
        set digest [r debug digest-value zlarge{t}]
        r config set zset-max-listpack-entries 40000
        r config set zset-hashpack-encoding no
        r debug reload
        assert_encoding listpack zlarge{t}
        r config set zset-hashpack-encoding yes
        r debug reload
        assert_encoding hashpack zlarge{t}
        assert_equal 33000 [r zcard zlarge{t}]
        assert_equal $digest [r debug digest-value zlarge{t}]
        r del zlarge{t}
        r config set zset-max-listpack-entries $old_limit
    }

    test {hashpack stores -0.0 as 0, like the listpack} {
        r del zneg{t} zneglp{t}
        r zadd zneg{t} -0 a -0.0 b 1 c
        r config set zset-hashpack-encoding no
        r zadd zneglp{t} -0 a -0.0 b 1 c
        r config set zset-hashpack-encoding yes
        assert_encoding hashpack zneg{t}
        assert_encoding listpack zneglp{t}
        assert_equal 0 [r zscore zneg{t} a]
        assert_equal [r zrange zneglp{t} 0 -1 withscores] [r zrange zneg{t} 0 -1 withscores]
        assert_equal [r debug digest-value zneglp{t}] [r debug digest-value zneg{t}]
        # Also when the set holds doubles.
        r zadd zneg{t} 0.5 d -0 e
        r zadd zneglp{t} 0.5 d -0 e
        assert_equal [r zrange zneglp{t} 0 -1 withscores] [r zrange zneg{t} 0 -1 withscores]
        assert_equal [r debug digest-value zneglp{t}] [r debug digest-value zneg{t}]
    }

    test {hashpack integer members and non-canonical integer strings} {
        set members {-9223372036854775808 9223372036854775807 0 -1 127 128 -128 -129
            32767 32768 2147483648 007 +1 -0 00 { 1} {1 } 9223372036854775808}
        r del zint{t} zintlp{t}
        r config set zset-hashpack-encoding no
        foreach m $members {r zadd zintlp{t} 1 $m}
        r config set zset-hashpack-encoding yes
        foreach m $members {r zadd zint{t} 1 $m}
        assert_encoding hashpack zint{t}
        assert_encoding listpack zintlp{t}
        assert_equal [r zrange zintlp{t} 0 -1] [r zrange zint{t} 0 -1]
        foreach m $members {
            assert_equal 1 [r zscore zint{t} $m]
            assert_equal [r zrank zintlp{t} $m] [r zrank zint{t} $m]
        }
        assert_equal {} [r zscore zint{t} 01]
        assert_equal [r debug digest-value zintlp{t}] [r debug digest-value zint{t}]
        assert_equal [r zrange zintlp{t} - + bylex] [r zrange zint{t} - + bylex]
    }

    test {hashpack survives DEBUG RELOAD, DUMP/RESTORE and COPY} {
        r del zcopy{t} zcopy2{t} zrest{t}
        r zadd zcopy{t} 1 a 2.5 b -3 7 inf c -inf d 0 e
        set digest [r debug digest-value zcopy{t}]
        set contents [r zrange zcopy{t} 0 -1 withscores]
        r debug reload
        assert_encoding hashpack zcopy{t}
        assert_equal $digest [r debug digest-value zcopy{t}]
        r restore zrest{t} 0 [r dump zcopy{t}]
        assert_encoding hashpack zrest{t}
        assert_equal $contents [r zrange zrest{t} 0 -1 withscores]
        r copy zcopy{t} zcopy2{t}
        assert_encoding hashpack zcopy2{t}
        assert_equal $digest [r debug digest-value zcopy2{t}]
        # A hashpack payload loads as a listpack when the hashpack encoding is off.
        r config set zset-hashpack-encoding no
        r restore zrest{t} 0 [r dump zcopy{t}] replace
        assert_encoding listpack zrest{t}
        assert_equal $digest [r debug digest-value zrest{t}]
        r config set zset-hashpack-encoding yes
    }

    test {hashpack has its own RDB type, listpacks from older versions load as hashpacks} {
        set old_limit [lindex [r config get zset-max-listpack-entries] 1]
        r del zfmt{t} zold{t} zrest{t}
        r zadd zfmt{t} 1 a 2.5 b -3 7
        # The first byte of a DUMP payload is the RDB type.
        binary scan [r dump zfmt{t}] c type
        assert_equal 37 $type
        # A listpack payload, as versions before the hashpack encoding wrote.
        r config set zset-hashpack-encoding no
        r zadd zold{t} 1 a 2.5 b -3 7
        assert_encoding listpack zold{t}
        set payload [r dump zold{t}]
        binary scan $payload c type
        assert_equal 17 $type
        r config set zset-hashpack-encoding yes
        r restore zrest{t} 0 $payload
        assert_encoding hashpack zrest{t}
        assert_equal [r zrange zold{t} 0 -1 withscores] [r zrange zrest{t} 0 -1 withscores]
        assert_equal [r debug digest-value zold{t}] [r debug digest-value zrest{t}]
        assert_equal [r dump zfmt{t}] [r dump zrest{t}]
        # Over the entry limit a hashpack payload loads as a B+ tree.
        r config set zset-max-listpack-entries 2
        r restore zrest{t} 0 [r dump zfmt{t}] replace
        assert_encoding btree zrest{t}
        assert_equal [r debug digest-value zfmt{t}] [r debug digest-value zrest{t}]
        r config set zset-max-listpack-entries $old_limit
        r del zfmt{t} zold{t} zrest{t}
    }

    test {hashpack tags are computed again on load, under another hash seed} {
        r del ztags
        for {set i 0} {$i < 50} {incr i} {r zadd ztags $i m$i $i.5 $i}
        set payload [r dump ztags]
        # Another server has another hash seed, so the saved tags are wrong.
        start_server {tags {"external:skip"}} {
            r restore ztags 0 $payload
            assert_encoding hashpack ztags
            for {set i 0} {$i < 50} {incr i} {
                assert_equal $i [r zscore ztags m$i]
                assert_equal $i.5 [r zscore ztags $i]
            }
            # A member that is there must not be added again.
            assert_equal 0 [r zadd ztags 7 m3]
            assert_equal 100 [r zcard ztags]
        }
        r del ztags
    }

    test {hashpack config switch: new sets follow it, existing ones keep working} {
        r del zon{t} zoff{t}
        r zadd zon{t} 1 a 2 b
        r config set zset-hashpack-encoding no
        r zadd zoff{t} 1 a 2 b
        assert_encoding hashpack zon{t}
        assert_encoding listpack zoff{t}
        r zadd zon{t} 3 c
        r zrem zon{t} a
        r zincrby zon{t} 10 b
        assert_equal {c 3 b 12} [r zrange zon{t} 0 -1 withscores]
        assert_encoding hashpack zon{t}
        # Loaded with the switch off, small sets are listpacks.
        r debug reload
        assert_encoding listpack zon{t}
        r config set zset-hashpack-encoding yes
        r debug reload
        assert_encoding hashpack zon{t}
        assert_encoding hashpack zoff{t}
        assert_equal {c 3 b 12} [r zrange zon{t} 0 -1 withscores]
    }

    test {hashpack converts to btree on both limits, and back like a listpack} {
        r del zconv{t} zdst{t}
        for {set i 0} {$i < 128} {incr i} {r zadd zconv{t} $i m$i}
        assert_encoding hashpack zconv{t}
        r zadd zconv{t} 128 m128
        assert_encoding btree zconv{t}
        r del zconv{t}
        r zadd zconv{t} 1 a
        r zadd zconv{t} 2 [string repeat x 65]
        assert_encoding btree zconv{t}
        # Small results of set operations and stores take the small encoding
        # again: hashpacks, or listpacks with the hashpack encoding off.
        r zrem zconv{t} [string repeat x 65]
        foreach {packed small} {yes hashpack no listpack} {
            r config set zset-hashpack-encoding $packed
            r zunionstore zdst{t} 1 zconv{t}
            assert_encoding $small zdst{t}
            r zrangestore zdst{t} zconv{t} 0 -1
            assert_encoding $small zdst{t}
        }
        r config set zset-hashpack-encoding yes
        # So are small B+ tree sets loaded from an RDB.
        r debug reload
        assert_encoding hashpack zconv{t}
        assert_equal {a 1} [r zrange zconv{t} 0 -1 withscores]
    }

    test {hashpack hands over to a listpack when the limits outgrow it} {
        set old_value [lindex [r config get zset-max-listpack-value] 1]
        r del zbig
        r zadd zbig 1 a
        assert_encoding hashpack zbig
        r config set zset-max-listpack-value 200
        assert_equal listpack [small_zset_encoding]
        # 150 bytes fit a listpack but not a hashpack.
        r zadd zbig 2 [string repeat y 150]
        assert_encoding listpack zbig
        assert_equal 2 [r zcard zbig]
        r config set zset-max-listpack-value $old_value
    }
}
