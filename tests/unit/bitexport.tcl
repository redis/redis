start_server {tags {"bitmap"}} {
    test {BITEXPORT returns both portable formats without changing the source} {
        set raw [binary format H* 80010000]
        set expected32 3a30000001000000000001001000000000000f00
        set expected64 010000000000000000000000$expected32

        r config set bitmap-default-roaring no
        r set export:string $raw PX 60000
        r config set bitmap-default-roaring yes
        r setbit export:native 0 1
        r setbit export:native 15 1
        r setbit export:native 31 0
        r pexpire export:native 60000

        foreach key {export:string export:native} type {string bitmap} {
            set expiration [r pexpiretime $key]
            assert_equal $expected64 [binary encode hex [r bitexport $key]]
            assert_equal $expected64 [binary encode hex [r bitexport $key FORMAT ROARING64]]
            assert_equal $expected32 [binary encode hex [r bitexport $key format roaring32]]
            assert_equal $type [r type $key]
            assert_equal $expiration [r pexpiretime $key]
        }
        assert_equal $raw [r get export:string]
        r config set bitmap-default-roaring no
    }

    test {BITEXPORT RANGE clips boundary containers and preserves absolute offsets} {
        set offsets {65534 65535 65536 65537 70000}
        foreach offset $offsets {
            r setbit export:string:range $offset 1
        }
        r config set bitmap-default-roaring yes
        foreach offset $offsets {
            r setbit export:native:range $offset 1
        }

        # Two array containers contain the last bit of chunk 0 and the first
        # bit of chunk 1, each at its original offset.
        set expected32 3a300000020000000000000001000000180000001a000000ffff0000
        set expected64 010000000000000000000000$expected32
        foreach key {export:string:range export:native:range} {
            assert_equal $expected32 [binary encode hex [r bitexport $key RANGE 65535 65536 FORMAT ROARING32]]
            assert_equal $expected64 [binary encode hex [r bitexport $key FORMAT ROARING64 RANGE 65535 65536]]
            assert_equal 3a300000010000000000000010000000ffff \
                [binary encode hex [r bitexport $key RANGE 65535 65535 FORMAT ROARING32]]
            assert_equal 0000000000000000 [binary encode hex [r bitexport $key RANGE 65536 65535]]
            assert_equal 0000000000000000 [binary encode hex [r bitexport $key RANGE 90000 100000]]
            set tail 0100000000000000000000003a3000000100000001000000100000007011
            assert_equal $tail [binary encode hex [r bitexport $key RANGE -8 -1]]
        }
        r config set bitmap-default-roaring no
    }

    test {BITEXPORT RANGE clips run and bitset containers} {
        r set export:run [string repeat [binary format H* ff] 8192]
        r set export:bitset [string repeat [binary format H* aa] 8192]
        r config set bitmap-default-roaring yes
        r setbit export:run 0 1
        r setbit export:bitset 0 1

        assert_equal 3b300000010000c30001000500c300 \
            [binary encode hex [r bitexport export:run RANGE 5 200 FORMAT ROARING32]]
        assert_equal 3a30000001000000000001001000000000000200 \
            [binary encode hex [r bitexport export:bitset RANGE 0 3 FORMAT ROARING32]]
        r config set bitmap-default-roaring no
    }

    test {BITEXPORT ROARING32 checks only the selected bits at the 32-bit boundary} {
        set limit [config_get_set proto-max-bulk-len 536870913]
        r config set bitmap-default-roaring yes
        r setbit export:wide 4294967295 1
        r setbit export:wide 4294967296 1

        assert_error {ERR *ROARING32 range} {r bitexport export:wide FORMAT ROARING32}
        assert_equal 3a30000001000000ffff000010000000ffff \
            [binary encode hex [r bitexport export:wide RANGE 0 4294967295 FORMAT ROARING32]]
        assert_equal 0100000000000000010000003a3000000100000000000000100000000000 \
            [binary encode hex [r bitexport export:wide RANGE 4294967296 4294967296]]
        assert_equal 3a30000000000000 \
            [binary encode hex [r bitexport export:wide RANGE 4294967297 4294967303 FORMAT ROARING32]]
        r config set bitmap-default-roaring no
        r config set proto-max-bulk-len $limit
    } {OK} {needs:debug}

    test {BITEXPORT handles empty and missing values and validates arguments} {
        r set export:empty ""
        r lpush export:list item
        assert_equal {} [r bitexport export:missing]
        assert_equal 0000000000000000 [binary encode hex [r bitexport export:empty]]
        assert_equal 3a30000000000000 [binary encode hex [r bitexport export:empty FORMAT ROARING32]]
        assert_error {WRONGTYPE*} {r bitexport export:list}
        assert_error {ERR syntax error} {r bitexport export:missing RANGE 0}
        assert_error {ERR syntax error} {r bitexport export:missing FORMAT}
        assert_error {ERR syntax error} {r bitexport export:missing FORMAT unknown}
        assert_error {ERR syntax error} {r bitexport export:missing FORMAT ROARING32 FORMAT ROARING64}
        assert_error {ERR syntax error} {r bitexport export:missing RANGE 0 1 RANGE 0 1}
        assert_error {ERR value is not an integer or out of range} {r bitexport export:missing RANGE abc -1}
        assert_equal {{export:key {RO access}}} [r command getkeysandflags bitexport export:key FORMAT ROARING32]
    }
}
