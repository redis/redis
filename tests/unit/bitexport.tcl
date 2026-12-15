source tests/support/roaring.tcl

start_server {tags {"bitmap"}} {
    test {BITEXPORT returns both portable formats without changing the source} {
        # Bits 0 and 15 (bytes 0x80 0x01) in a 4-byte value.
        set raw [binary format H* 80010000]
        set expected32 [roaring32_array_payload {0 15}]
        set expected64 [roaring64_wrap $expected32]

        foreach key {export:string export:native} {r del $key}
        r set export:string $raw PX 60000
        r config set bitmap-default-roaring yes
        r setbit export:native 0 1
        r setbit export:native 15 1
        # Extend the bitmap to the same 4-byte length as the string.
        r setbit export:native 31 0
        r pexpire export:native 60000

        # The export must not convert the key or touch its TTL.
        foreach key {export:string export:native} type {string bitmap} {
            set expiration [r pexpiretime $key]
            assert_equal $expected64 [r bitexport $key]
            assert_equal $expected64 [r bitexport $key FORMAT ROARING64]
            assert_equal $expected32 [r bitexport $key format roaring32]
            assert_equal $type [r type $key]
            assert_equal $expiration [r pexpiretime $key]
        }
        assert_equal $raw [r get export:string]
        foreach key {export:string export:native} {r del $key}
    } {undefined} {config:restore}

    test {BITEXPORT RANGE clips boundary containers and preserves absolute offsets} {
        foreach key {export:string:range export:native:range} {r del $key}
        # Container 0 holds bits 0-65535 and container 1 starts at 65536, so
        # these offsets straddle the first container boundary.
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
        set expected32 [roaring32_array_payload {65535 65536}]
        set expected64 [roaring64_wrap $expected32]
        foreach key {export:string:range export:native:range} {
            assert_equal $expected32 [r bitexport $key RANGE 65535 65536 FORMAT ROARING32]
            assert_equal $expected64 [r bitexport $key FORMAT ROARING64 RANGE 65535 65536]
            assert_equal $expected64 [r bitexport $key RANGE 65535 65536 BIT]
            # Bytes 8191-8192 are bits 65528-65543.
            assert_equal [roaring32_array_payload {65534 65535 65536 65537}] \
                [r bitexport $key RANGE 8191 8192 BYTE FORMAT ROARING32]
            # The last byte (8750) holds bit 70000; the last bit (70007) is clear.
            assert_equal [roaring64_array_payload {70000}] \
                [r bitexport $key FORMAT ROARING64 RANGE -1 -1 byte]
            assert_equal [roaring64_array_payload {}] [r bitexport $key RANGE -1 -1 bit]
            assert_equal [roaring32_array_payload {65535}] \
                [r bitexport $key RANGE 65535 65535 FORMAT ROARING32]
            # A reversed range, and a range past the end, are empty.
            assert_equal [roaring64_array_payload {}] [r bitexport $key RANGE 65536 65535]
            assert_equal [roaring64_array_payload {}] [r bitexport $key RANGE 90000 100000]
            assert_equal [roaring64_array_payload {70000}] [r bitexport $key RANGE -8 -1]
        }
        foreach key {export:string:range export:native:range} {r del $key}
    } {undefined} {config:restore}

    test {BITEXPORT RANGE clips run and bitset containers} {
        foreach key {export:run export:bitset} {r del $key}
        # 8192 bytes fill one container: all ones becomes a run container,
        # alternating bits (0xaa) a bitset container.
        r set export:run [string repeat [binary format H* ff] 8192]
        r set export:bitset [string repeat [binary format H* aa] 8192]
        r config set bitmap-default-roaring yes
        # These writes keep the bits and convert the strings to native bitmaps.
        r setbit export:run 0 1
        r setbit export:bitset 0 1

        assert_equal [roaring32_run_payload {{5 200}}] \
            [r bitexport export:run RANGE 5 200 FORMAT ROARING32]
        assert_equal [roaring32_array_payload {0 2}] \
            [r bitexport export:bitset RANGE 0 3 FORMAT ROARING32]
        foreach key {export:run export:bitset} {r del $key}
    } {undefined} {config:restore}

    test {BITEXPORT ROARING32 checks only the selected bits at the 32-bit boundary} {
        r del export:wide
        # SETBIT rejects offsets past proto-max-bulk-len bytes, and offset 2^32
        # needs a length of 2^29 + 1 bytes.
        r config set proto-max-bulk-len 536870913
        r config set bitmap-default-roaring yes
        # UINT32_MAX is the last offset ROARING32 can hold.
        r setbit export:wide 4294967295 1
        r setbit export:wide 4294967296 1

        assert_equal [roaring64_array_payload {4294967295 4294967296}] \
            [r bitexport export:wide FORMAT ROARING64]
        assert_error {ERR *ROARING32 range} {r bitexport export:wide FORMAT ROARING32}
        assert_error {ERR *ROARING32 range} {
            r bitexport export:wide RANGE 4294967296 4294967296 FORMAT ROARING32
        }
        assert_equal [roaring32_array_payload {4294967295}] \
            [r bitexport export:wide RANGE 0 4294967295 FORMAT ROARING32]
        # Byte 536870911 holds bits 4294967288-4294967295.
        assert_equal [roaring32_array_payload {4294967295}] \
            [r bitexport export:wide RANGE 536870911 536870911 BYTE FORMAT ROARING32]
        assert_error {ERR *ROARING32 range} {
            r bitexport export:wide RANGE -1 -1 BYTE FORMAT ROARING32
        }
        assert_equal [roaring64_array_payload {4294967296}] \
            [r bitexport export:wide RANGE 4294967296 4294967296]
        # A range above UINT32_MAX with no set bits still fits ROARING32.
        assert_equal [roaring32_array_payload {}] \
            [r bitexport export:wide RANGE 4294967297 4294967303 FORMAT ROARING32]
        r del export:wide
    } {undefined} {config:restore}

    test {BITEXPORT exports int-encoded strings without changing encoding} {
        r del export:int
        r set export:int 12345
        assert_equal int [r object encoding export:int]

        # The bits of the ASCII digits "12345", bytes 0x31 to 0x35.
        set expected32 [roaring32_array_payload {2 3 7 10 11 14 18 19 22 23 26 27 29 34 35 37 39}]
        set expected64 [roaring64_wrap $expected32]
        assert_equal $expected64 [r bitexport export:int]
        assert_equal $expected32 [r bitexport export:int FORMAT ROARING32]
        assert_equal [roaring32_array_payload {2 3 7}] \
            [r bitexport export:int range 0 7 format roaring32]
        assert_equal int [r object encoding export:int]
        assert_equal 12345 [r get export:int]
        r del export:int
    } {undefined}

    test {BITEXPORT handles OBJ_BITMAP with trailing zero bytes in ROARING32} {
        foreach key {export:zero:small export:zero:wide} {r del $key}
        r config set bitmap-default-roaring yes
        # Clearing bit 31 creates a 4-byte native bitmap with no set bits.
        r setbit export:zero:small 31 0
        assert_equal bitmap [r type export:zero:small]
        assert_equal [roaring64_array_payload {}] [r bitexport export:zero:small]
        assert_equal [roaring32_array_payload {}] [r bitexport export:zero:small FORMAT ROARING32]
        assert_equal [roaring32_array_payload {}] [r bitexport export:zero:small RANGE 0 31 FORMAT ROARING32]
        assert_equal [roaring64_array_payload {}] [r bitexport export:zero:small RANGE -8 -1]

        # The logical length reaches past UINT32_MAX, but the only set bit is
        # bit 0, so ROARING32 still accepts a full export.
        r config set proto-max-bulk-len 536870913
        r setbit export:zero:wide 0 1
        r setbit export:zero:wide 4294967296 0
        set expected32_bit0 [roaring32_array_payload {0}]
        set expected64_bit0 [roaring64_array_payload {0}]
        assert_equal $expected32_bit0 [r bitexport export:zero:wide FORMAT ROARING32]
        assert_equal $expected64_bit0 [r bitexport export:zero:wide]
        assert_equal [roaring32_array_payload {}] \
            [r bitexport export:zero:wide RANGE 4294967296 4294967296 FORMAT ROARING32]
        assert_equal [roaring64_array_payload {}] [r bitexport export:zero:wide RANGE -8 -1]

        foreach key {export:zero:small export:zero:wide} {r del $key}
    } {undefined} {config:restore}

    test {BITEXPORT clamps and normalizes edge RANGE bounds on string and bitmap} {
        foreach key {export:edge:str1 export:edge:str0 export:edge:bmp1 export:edge:bmp0} {r del $key}
        # One-byte values: bit 0 set (str1, bmp1) and all clear (str0, bmp0).
        r set export:edge:str1 [binary format H* 80]
        r set export:edge:str0 [binary format H* 00]
        r config set bitmap-default-roaring yes
        r setbit export:edge:bmp1 0 1
        r setbit export:edge:bmp0 7 0

        set expected32_bit0 [roaring32_array_payload {0}]
        set expected64_bit0 [roaring64_array_payload {0}]
        foreach key {export:edge:str1 export:edge:bmp1} {
            # Both ends of -100 -50 clamp to bit 0. The range is not reversed,
            # so it selects bit 0, as in BITCOUNT.
            assert_equal $expected64_bit0 [r bitexport $key RANGE -100 -50]
            assert_equal $expected32_bit0 [r bitexport $key range -100 -50 format roaring32]
            assert_equal $expected64_bit0 [r bitexport $key RANGE 0 0]
            assert_equal $expected32_bit0 [r bitexport $key RANGE 0 0 FORMAT ROARING32]
            # Reversed ranges, after resolving negative ends, and ranges past
            # the end are empty.
            assert_equal [roaring64_array_payload {}] [r bitexport $key RANGE -1 -2]
            assert_equal [roaring64_array_payload {}] [r bitexport $key RANGE -1 2]
            assert_equal [roaring64_array_payload {}] [r bitexport $key RANGE 100 200]
        }

        foreach key {export:edge:str0 export:edge:bmp0} {
            assert_equal [roaring64_array_payload {}] [r bitexport $key RANGE -100 -50]
            assert_equal [roaring32_array_payload {}] [r bitexport $key RANGE -100 -50 FORMAT ROARING32]
            assert_equal [roaring64_array_payload {}] [r bitexport $key RANGE 0 0]
            assert_equal [roaring32_array_payload {}] [r bitexport $key RANGE 0 0 FORMAT ROARING32]
        }
        foreach key {export:edge:str1 export:edge:str0 export:edge:bmp1 export:edge:bmp0} {r del $key}
    } {undefined} {config:restore}

    test {BITEXPORT matches complete keywords up to the first NUL} {
        r set export:nul [binary format H* 8001]
        set first [roaring64_array_payload {0}]
        set both [roaring64_array_payload {0 15}]
        assert_equal $first [r bitexport export:nul "RANGE\x00" 0 1]
        assert_equal $both [r bitexport export:nul RANGE 0 1 "BYTE\x00"]
        assert_equal $first [r bitexport export:nul RANGE 0 1 "BIT\x00suffix"]
        assert_equal $both [r bitexport export:nul "FORMAT\x00" ROARING64]
        assert_equal [roaring32_array_payload {0 15}] \
            [r bitexport export:nul FORMAT "ROARING32\x00"]
        assert_equal $both [r bitexport export:nul FORMAT "ROARING64\x00suffix"]
        r del export:nul
    } {undefined}

    test {BITEXPORT handles empty and missing values and validates arguments} {
        foreach key {export:empty export:list} {r del $key}
        r set export:empty ""
        r lpush export:list item
        # A missing key replies nil; an empty value replies an empty bitmap.
        assert_equal {} [r bitexport export:missing]
        assert_equal [roaring64_array_payload {}] [r bitexport export:empty]
        assert_equal [roaring32_array_payload {}] [r bitexport export:empty FORMAT ROARING32]
        assert_equal [roaring64_array_payload {}] [r bitexport export:empty range 0 0]
        assert_error {WRONGTYPE*} {r bitexport export:list}
        # Options are parsed before the key is looked up, so a missing key
        # still reports a syntax error.
        assert_error {ERR syntax error} {r bitexport export:missing RANGE 0}
        assert_error {ERR syntax error} {r bitexport export:missing FORMAT}
        assert_error {ERR syntax error} {r bitexport export:missing FORMAT unknown}
        assert_error {ERR syntax error} {r bitexport export:missing FORMAT ROARING16}
        assert_error {ERR syntax error} {r bitexport export:missing FORMAT ROARING32 FORMAT ROARING64}
        assert_error {ERR syntax error} {r bitexport export:missing RANGE 0 1 RANGE 0 1}
        # A unit is accepted only directly after RANGE start end.
        assert_error {ERR syntax error} {r bitexport export:missing BYTE}
        assert_error {ERR syntax error} {r bitexport export:missing RANGE 0 1 BYTE BIT}
        assert_error {ERR syntax error} {r bitexport export:missing RANGE 0 1 FORMAT ROARING32 BIT}
        assert_error {ERR syntax error} {r bitexport export:missing RANGE 0 1 extra}
        assert_error {ERR syntax error} {r bitexport export:missing FORMAT ROARING32 extra}
        assert_error {ERR value is not an integer or out of range} {r bitexport export:missing RANGE abc -1}
        assert_error {ERR value is not an integer or out of range} {r bitexport export:missing RANGE 9223372036854775808 -1}
        assert_error {ERR value is not an integer or out of range} {r bitexport export:missing RANGE 0 9223372036854775808}
        assert_equal {{export:key {RO access}}} [r command getkeysandflags bitexport export:key FORMAT ROARING32]
        foreach key {export:empty export:list} {r del $key}
    } {undefined}
}
