# ============================================================================
# Key Metadata (keymeta) Test Suite
# ============================================================================
#
# Tests the Redis module key metadata framework: up to 7 independent metadata
# classes (IDs 1-7) can be attached to keys. Class ID 0 is reserved for key
# expiration.
#
# The following features are sensitive to Key Metadata and are tested here:
#
# - KEY EXPIRATION (class ID 0)
#   - Stored at ((uint64_t *)kv) - 1 (first metadata slot)
#   - Managed via db->expires dictionary
#   - Must be preserved/updated when kvobj is reallocated
# - HASH FIELD EXPIRATION (HFE)
#   - NOT in kvobj metadata slots (Maybe in the future...)
#   - Managed via db->hexpires ebuckets (holds direct kvobj pointer)
#   - Must be removed before kvobj reallocation (hashTypeRemoveFromExpires)
#      and restored after (hashTypeAddToExpires)
# - MODULE METADATA (class IDs 1-7)
#   - Defines metadata lifecycle via callbacks
# - EMBEDDED STRINGS vs. REGULAR OBJECTS
#   - Short strings and numbers are embedded into kvobj
#   - The rest are kept as distinct objects
# - LAZYFREE
# ============================================================================

set testmodule [file normalize tests/modules/test_keymeta.so]

# Helper procedure to convert class ID to 4-char-id name
proc cname {cid} {
    return "KMT$cid"
}

# Helper procedure to check if a class should keep metadata for a given operation
proc shouldKeep {cid operation classesSpec} {
    upvar $classesSpec specs
    set spec $specs($cid)
    switch $operation {
        "copy"   { return [string match "*KEEPONCOPY*" $spec] }
        "rename" { return [string match "*KEEPONRENAME*" $spec] }
        "move"   { return [string match "*KEEPONMOVE*" $spec] }
        default  { return 0 }
    }
}

# Helper procedure to setup a key with metadata
proc setupKeyMeta {keyname numClasses expiryBefore expiryAfter} {
    # Set expiry if requested
    if {$expiryBefore} {
        r expire $keyname 10000
        assert_range [r ttl $keyname] 9990 10000
    }

    # Set metadata for all classes
    for {set i 1} {$i <= $numClasses} {incr i} {
        # Set twice to verify overwrite behavior
        r keymeta.set [cname $i] $keyname "blabla$i"
        assert_equal [r keymeta.get [cname $i] $keyname] "blabla$i"
        r keymeta.set [cname $i] $keyname "meta$i"
    }

    # Verify metadata was set correctly
    for {set i 1} {$i <= $numClasses} {incr i} {
        assert_equal [r keymeta.get [cname $i] $keyname] "meta$i"
    }

    if {$expiryAfter} {
        r expire $keyname 10000
        assert_range [r ttl $keyname] 9990 10000
    }

    if {$expiryBefore} {
        assert_range [r ttl $keyname] 9990 10000
    }
}

# Helper procedure to verify metadata after an operation
proc verifyKeyMeta {keyname operation numClasses hasExpiry classesSpec} {
    upvar $classesSpec specs

    # Verify expiry
    if {$hasExpiry} {
        assert_range [r ttl $keyname] 9990 10000
    }

    # Verify metadata based on class spec
    for {set i 1} {$i <= $numClasses} {incr i} {
        set expected [expr {[shouldKeep $i $operation specs] ? "meta$i" : ""}]
        assert_equal [r keymeta.get [cname $i] $keyname] $expected
    }
}

proc flushallAndVerifyCleanup {} {
    r flushall
    # Verify all metadata is cleaned up properly
    assert_equal [r keymeta.active] 0
}

start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command yes}} {
    r module load $testmodule
    r debug enable-keymeta-runtime-registration 1

    array set classesSpec {}
    set classesSpec(1) "KEEPONCOPY:KEEPONRENAME:KEEPONMOVE:ALLOWIGNORE:RDBLOAD:RDBSAVE"
    set classesSpec(2) "KEEPONCOPY:KEEPONRENAME:UNLINKFREE:ALLOWIGNORE:RDBLOAD:RDBSAVE"
    set classesSpec(3) "KEEPONCOPY:ALLOWIGNORE:RDBLOAD:RDBSAVE"
    set classesSpec(4) "ALLOWIGNORE:RDBLOAD:RDBSAVE"
    set classesSpec(5) "KEEPONRENAME:KEEPONMOVE:ALLOWIGNORE:RDBLOAD:RDBSAVE"
    set classesSpec(6) "KEEPONMOVE:UNLINKFREE:ALLOWIGNORE:RDBLOAD:RDBSAVE"
    set classesSpec(7) "KEEPONRENAME:ALLOWIGNORE:RDBLOAD:RDBSAVE"

    array set classes {}
    set maxClasses 0
    for {set cid 1} {$cid <= 7} {incr cid} {
        set spec $classesSpec($cid)
        if {[catch {r keymeta.register [cname $cid] 1 $spec} classId]} {
            assert_match "*failed to create metadata class*" $classId
            break
        }
        set classes($cid) $classId
        set maxClasses $cid
        puts "Registered class $cid with spec $spec"
        assert_range $classes($cid) 1 7
    }

    test {KEYMETA - bitmap auto-conversion preserves metadata, expiration, and NO-EVICT} {
        assert_equal 7 $maxClasses
        r config set bitmap-default-roaring no
        r set bitmap:meta:setbit [binary format H* 80]
        r bless set bitmap:meta:setbit no-evict
        setupKeyMeta bitmap:meta:setbit $maxClasses 1 0
        set setbit_expire [r pexpiretime bitmap:meta:setbit]

        r set bitmap:meta:bitfield [binary format H* 80]
        r bless set bitmap:meta:bitfield no-evict
        setupKeyMeta bitmap:meta:bitfield $maxClasses 1 0
        set bitfield_expire [r pexpiretime bitmap:meta:bitfield]

        r config set bitmap-default-roaring yes
        assert_equal 1 [r setbit bitmap:meta:setbit 0 0]
        assert_equal {1} [r bitfield bitmap:meta:bitfield SET u1 0 0]
        r config set bitmap-default-roaring no

        foreach {key expire_at} [list \
            bitmap:meta:setbit $setbit_expire \
            bitmap:meta:bitfield $bitfield_expire] {
            assert_equal bitmap [r type $key]
            assert_equal bitmap-roaring [r object encoding $key]
            assert_equal $expire_at [r pexpiretime $key]
            assert_equal {NO-EVICT} [r bless get $key]
            for {set cid 1} {$cid <= $maxClasses} {incr cid} {
                assert_equal "meta$cid" [r keymeta.get [cname $cid] $key]
            }
        }

        flushallAndVerifyCleanup
    }

    # A module-type value is saved and loaded after the same opcodes as a
    # string, and an LRU/LFU policy adds an IDLE/FREQ opcode before NO-EVICT.
    r module load [file normalize tests/modules/datatype.so]
    foreach policy {noeviction allkeys-lfu} {
        foreach type {string module} {
            test "NO-EVICT coexists with all seven module metadata classes ($type key, $policy)" {
                assert_equal 7 $maxClasses
                r config set maxmemory-policy $policy
                if {$type eq "string"} {
                    r set blessed value
                } else {
                    r datatype.set blessed 1 a
                }
                r bless set blessed no-evict
                setupKeyMeta blessed $maxClasses 0 1
                assert_equal {NO-EVICT} [r bless get blessed]
                r debug reload
                if {$type eq "string"} {
                    assert_equal value [r get blessed]
                } else {
                    assert_equal {1 a} [r datatype.get blessed]
                }
                assert_range [r ttl blessed] 9990 10000
                assert_equal {NO-EVICT} [r bless get blessed]
                for {set i 1} {$i <= $maxClasses} {incr i} {
                    assert_equal "meta$i" [r keymeta.get [cname $i] blessed]
                }
                r set destination old
                r bless set destination no-evict
                r restore destination 0 [r dump blessed] replace
                assert_equal {NO-EVICT} [r bless get destination]
                for {set i 1} {$i <= $maxClasses} {incr i} {
                    assert_equal "meta$i" [r keymeta.get [cname $i] destination]
                }
                r flushdb
                r config set maxmemory-policy noeviction
            }
        }
    }

    assert_equal 7 $maxClasses

    # Validates metadata behavior across COPY/RENAME/MOVE operations
    # with varying numbers of metadata classes (1-7), key expiration states,
    # key types (string/hash), hash field expiration, and metadata class flags
    # (KEEPONCOPY, KEEPONRENAME, KEEPONMOVE).
    for {set numClasses 1} {$numClasses <= $maxClasses} {incr numClasses} {
        foreach expiryBefore {0 1} {
            foreach expiryAfter {0 1} {
                set hasExpiry [expr {$expiryBefore || $expiryAfter}]
                set expiryStr "expiryBefore=$expiryBefore, expiryAfter=$expiryAfter)"
                # Test COPY operation
                test "KEYMETA - copy key-string with $numClasses classes, $expiryStr" {
                    foreach value { 3 "value1" [string repeat "ABCD" 1000]} {
                        r select 0
                        r del k1 k2
                        r set k1 $value
                        setupKeyMeta k1 $numClasses $expiryBefore $expiryAfter
                        # Copy:
                        r copy k1 k2
                        # Verify:
                        assert_equal [r get k1] $value
                        assert_equal [r get k2] $value
                        # Verify expiry and metadata
                        verifyKeyMeta k2 "copy" $numClasses $hasExpiry classesSpec
                        flushallAndVerifyCleanup
                    }
                }

                test "KEYMETA - copy key-hash with $numClasses classes, $expiryStr" {
                    r select 0
                    r del h1 h2
                    r HSET h1 field1 "value1" field2 "value2"
                    r hexpire h1 10000 FIELDS 1 field1
                    setupKeyMeta h1 $numClasses $expiryBefore $expiryAfter
                    # Copy:
                    r copy h1 h2
                    # Verify:
                    verifyKeyMeta h2 "copy" $numClasses $hasExpiry classesSpec
                    assert_range [r httl h1 FIELDS 1 field1] 9999 10000
                    assert_range [r httl h2 FIELDS 1 field1] 9999 10000
                    flushallAndVerifyCleanup
                }

                # Test RENAME operation
                test "KEYMETA - rename key-string with $numClasses classes, $expiryStr" {
                    foreach value { 3 "value1" [string repeat "ABCD" 1000]} {
                        r select 0
                        r del k1 k2
                        r set k1 $value
                        setupKeyMeta k1 $numClasses $expiryBefore $expiryAfter
                        # Rename:
                        r rename k1 k2
                        # Verify:
                        assert_equal [r exists k1] 0
                        assert_equal [r get k2] $value
                        # Verify expiry and metadata
                        verifyKeyMeta k2 "rename" $numClasses $hasExpiry classesSpec
                        flushallAndVerifyCleanup
                    }
                }

                test "KEYMETA - rename key-hash with $numClasses classes, $expiryStr" {
                    r select 0
                    r del h1 h2
                    r HSET h1 field1 "value1" field2 "value2"
                    r hexpire h1 10000 FIELDS 1 field1
                    setupKeyMeta h1 $numClasses $expiryBefore $expiryAfter
                    # Rename:
                    r rename h1 h2
                    # Verify:
                    assert_equal [r exists h1] 0
                    assert_range [r httl h2 FIELDS 1 field1] 9999 10000
                    verifyKeyMeta h2 "rename" $numClasses $hasExpiry classesSpec
                    flushallAndVerifyCleanup
                }



                # Test MOVE operation
                test "KEYMETA - move key-string with $numClasses classes, $expiryStr" {
                    foreach value { 3 "value1" [string repeat "ABCD" 1000]} {
                        r select 9
                        r del k1
                        r select 0
                        r del k1
                        r set k1 $value
                        setupKeyMeta k1 $numClasses $expiryBefore $expiryAfter
                        # Perform move
                        assert_equal [r move k1 9] 1
                        # Verify key moved
                        assert_equal [r exists k1] 0
                        r select 9
                        assert_equal [r get k1] $value
                        # Verify expiry and metadata
                        verifyKeyMeta k1 "move" $numClasses $hasExpiry classesSpec
                        r select 0
                        flushallAndVerifyCleanup
                    }
                }

                test "KEYMETA - move key-hash with $numClasses classes, $expiryStr" {
                    r select 9
                    r del h1
                    r select 0
                    r del h1
                    r HSET h1 field1 "value1" field2 "value2"
                    r hexpire h1 10000 FIELDS 1 field1
                    setupKeyMeta h1 $numClasses $expiryBefore $expiryAfter
                    assert_range [r httl h1 FIELDS 1 field1] 9999 10000
                    assert_equal [r move h1 9] 1
                    assert_equal [r exists h1] 0
                    r select 9
                    assert_range [r httl h1 FIELDS 1 field1] 9999 10000
                    verifyKeyMeta h1 "move" $numClasses $hasExpiry classesSpec
                    r select 0
                    flushallAndVerifyCleanup
                }
            }
        }
    }

    test "KEYMETA - Verify active metadata count on copy" {
        for {set cid 1} {$cid <= $maxClasses} {incr cid} {
            set numAlloc 0
            flushallAndVerifyCleanup
            set dupOnCopy [shouldKeep $cid "copy" classesSpec]
            r set k1 "v1"
            r keymeta.set [cname $cid] k1 "meta1"
            assert_equal [r keymeta.active] [incr numAlloc]
            r keymeta.set [cname $cid] k1 "meta1b"
            assert_equal [r keymeta.active] $numAlloc
            r copy k1 k1copy
            assert_equal [r keymeta.active] [incr numAlloc $dupOnCopy]
            r del k1
            assert_equal [r keymeta.active] [incr numAlloc -1]
            r del k1copy
            assert_equal [r keymeta.active] 0
        }
    }

    test "KEYMETA - Verify active metadata count on rename" {
        for {set cid 1} {$cid <= $maxClasses} {incr cid} {
            set numAlloc 0
            flushallAndVerifyCleanup
            set keepOnRename [shouldKeep $cid "rename" classesSpec]
            set discOnRename [expr {!$keepOnRename}]
            r set k1 "v1"
            r keymeta.set [cname $cid] k1 "meta1"
            assert_equal [r keymeta.active] [incr numAlloc]
            r rename k1 k1_renamed
            assert_equal [r keymeta.active] [incr numAlloc -$discOnRename]
            r del k1_renamed
            assert_equal [r keymeta.active] 0
        }
    }

    test "KEYMETA - Verify active metadata count on move" {
        for {set cid 1} {$cid <= $maxClasses} {incr cid} {
            set numAlloc 0
            r select 0
            flushallAndVerifyCleanup

            set keepOnMove [shouldKeep $cid "move" classesSpec]
            set discOnMove [expr {!$keepOnMove}]

            # Create keys with metadata in DB 0
            r set k1 "v1"
            r keymeta.set [cname $cid] k1 "meta1"
            assert_equal [r keymeta.active] [incr numAlloc]
            # Move: metadata discarded if !keepOnMove
            r move k1 9
            set active [r keymeta.active]
            assert_equal [r keymeta.active] [incr numAlloc -$discOnMove]
            # Cleanup
            r select 9
            r del k1
            r select 0
            assert_equal [r keymeta.active] 0
        }
    }

    test "KEYMETA - Verify metadata cleanup on lazyfree" {
        r config set lazyfree-lazy-user-del yes
        # Class 2 has UNLINKFREE flag, so it should call unlink callback when lazyfree is enabled
        # Class 1 does not have UNLINKFREE flag, so it should only call free callback
        foreach {cid} { 1 2 } {
            r config resetstat
            # Create a large unsorted set collection to ensure it exceeds LAZYFREE_THRESHOLD
            for {set i 0} {$i < 1024} {incr i} { r sadd myset $i }
            r keymeta.set [cname $cid] myset "meta"
            assert_equal [r keymeta.active] 1
            r del myset

            # Wait for lazyfree to complete and verify lazyfreed_objects incremented
            wait_for_condition 50 100 {
                [s lazyfree_pending_objects] == 0
            } else {
                fail "lazyfree isn't done"
            }
            assert_equal [r keymeta.active] 0
            assert_equal [s lazyfreed_objects] 1
        }
        r config set lazyfree-lazy-user-del no
    } {OK} {needs:config-resetstat}

    test "KEYMETA - Verify metadata cleanup on expire" {
        # Class 2 has UNLINKFREE flag, so it should call unlink callback when lazyfree is enabled
        # Class 1 does not have UNLINKFREE flag, so it should only call free callback
        foreach {cid} { 1 2 } {
            r set mykey "mykey$cid"
            r keymeta.set [cname $cid] mykey "meta"
            assert_equal [r keymeta.active] 1
            r pexpire mykey 1
            wait_for_condition 50 100 {
                [r exists mykey] == 0
            } else {
                fail "key not expired"
            }
            assert_equal [r keymeta.active] 0
        }
    }

    # ============================================================================
    # AOF Rewrite Tests
    # ============================================================================
    # Note: Full AOF round-trip tests (write → restart → load) are not included
    # because the test module registers classes dynamically via commands, which
    # creates a chicken-and-egg problem:
    # - Classes must be registered BEFORE AOF loading (in RedisModule_OnLoad)
    # - But the KEYMETA.REGISTER commands are in the AOF itself
    # - When server restarts and loads AOF, classes aren't registered yet
    # - KEYMETA.SET commands fail with "metadata class not found"
    #
    # For production modules, classes MUST be registered in RedisModule_OnLoad()
    # to ensure they're available when AOF/RDB files are loaded on server startup.
    # See src/module.c documentation for RM_CreateKeyMetaClass() for details.
    #
    # The test below verifies that AOF callbacks correctly emit KEYMETA.SET commands
    # to the AOF file during rewrite, which is the module's responsibility.
    test "KEYMETA - AOF rewrite emits correct KEYMETA.SET commands to file" {
        # This test verifies that the AOF callback implementation correctly writes
        # KEYMETA.SET commands to the AOF file during rewrite. We don't test the
        # full round-trip (restart + load) due to the dynamic registration limitation
        # explained above.

        r config set appendonly yes
        r config set auto-aof-rewrite-percentage 0
        r config set aof-use-rdb-preamble no
        # Wait for the initial AOF rewrite that Redis triggers when enabling AOF
        waitForBgrewriteaof r

        # Create keys with metadata from multiple classes
        r set key1 "value1"
        r keymeta.set [cname 1] key1 "metadata_c1"

        r set key2 "value2"
        r keymeta.set [cname 2] key2 "metadata_c2"
        r keymeta.set [cname 3] key2 "metadata_c3"

        r hset hashkey field1 val1
        r keymeta.set [cname 4] hashkey "hash_meta"

        r set bitmapkey [binary format H* 80400100080000]
        convert_string_bitmap_to_roaring r bitmapkey
        r keymeta.set [cname 1] bitmapkey "bitmap_meta"

        # Trigger AOF rewrite
        r bgrewriteaof
        waitForBgrewriteaof r

        # Get the AOF directory and read the AOF file
        set aof_dir [lindex [r config get dir] 1]
        set aof_base_filename [lindex [r config get appendfilename] 1]

        # Find the base AOF file (after rewrite)
        set aof_files [glob -nocomplain -directory $aof_dir appendonlydir/${aof_base_filename}.*.base.aof]
        assert {[llength $aof_files] > 0}

        # Read the most recent base AOF file
        set aof_file [lindex [lsort $aof_files] end]
        set fp [open $aof_file r]
        set aof_content [read $fp]
        close $fp

        # Verify the AOF contains KEYMETA.SET commands with correct format
        assert_match "*KEYMETA.SET*[cname 1]*key1*metadata_c1*" $aof_content
        assert_match "*KEYMETA.SET*[cname 2]*key2*metadata_c2*" $aof_content
        assert_match "*KEYMETA.SET*[cname 3]*key2*metadata_c3*" $aof_content
        assert_match "*KEYMETA.SET*[cname 4]*hashkey*hash_meta*" $aof_content
        assert_match "*KEYMETA.SET*[cname 1]*bitmapkey*bitmap_meta*" $aof_content
        assert_match "*RESTORE*bitmapkey*" $aof_content

        # Verify the RESP format is correct by checking for the command structure
        # The AOF should contain: *4 (array of 4 elements)
        assert_match "*\$11*KEYMETA.SET*" $aof_content
        # Bitmap RESTORE omits metadata so every class uses its AOF callback.
        set keymeta_count [regexp -all {KEYMETA\.SET} $aof_content]
        assert_equal $keymeta_count 5

        # Load the rewritten AOF back. The module stays loaded, so class
        # registration survives and KEYMETA.SET can restore the metadata.
        r debug loadaof
        assert_equal bitmap [r type bitmapkey]
        assert_equal "bitmap_meta" [r keymeta.get [cname 1] bitmapkey]
        assert_equal "metadata_c1" [r keymeta.get [cname 1] key1]
    } {} {external:skip}

    # ========================================================================
    # RDB Save/Load Tests
    # ========================================================================

    test {RDB: SAVE and reload preserves metadata} {
        # Create key with metadata
        r set key1 "value1"
        r keymeta.set [cname 1] key1 "key1_meta1"
        assert_equal [r keymeta.get [cname 1] key1] "key1_meta1"

        r save
        r debug reload

        # Verify metadata persisted after reload
        assert_equal [r keymeta.get [cname 1] key1] "key1_meta1"

        flushallAndVerifyCleanup
    } {} {external:skip needs:save}

    test {RDB: BGSAVE writes metadata to RDB file} {
        # Create keys with different metadata combinations
        r set key1 "value1"
        r keymeta.set [cname 1] key1 "key1_meta1"

        r set key2 "value2"
        r keymeta.set [cname 1] key2 "key2_meta1"
        r keymeta.set [cname 2] key2 "key2_meta2"

        # Trigger BGSAVE and reload (debug reload preserves modules)
        r bgsave
        waitForBgsave r
        r debug reload

        # Verify metadata persisted after reload
        assert_equal [r keymeta.get [cname 1] key1] "key1_meta1"
        assert_equal [r keymeta.get [cname 1] key2] "key2_meta1"
        assert_equal [r keymeta.get [cname 2] key2] "key2_meta2"

        flushallAndVerifyCleanup
    } {} {external:skip needs:save}

    test {RDB: Metadata persists with expiretime} {
        # Create key with both expiry and metadata
        r set key1 "value1"
        set expire_time [expr {[clock seconds] + 10000}]
        r expireat key1 $expire_time
        r keymeta.set [cname 1] key1 "meta_with_expire"

        assert_equal [r expiretime key1] $expire_time
        assert_equal [r keymeta.get [cname 1] key1] "meta_with_expire"

        # Reload from RDB
        r debug reload

        # Verify metadata and expiry persist after reload
        assert_equal [r expiretime key1] $expire_time
        assert_equal [r keymeta.get [cname 1] key1] "meta_with_expire"

        flushallAndVerifyCleanup
    } {} {external:skip needs:debug}

    test {RDB: Create keys with all available meta classes, with or without expiry} {
        # Test all combinations of available metadata classes, with or without expiry.
        for {set n 1} {$n <= $maxClasses} {incr n} {
            foreach hasExpiry {0 1} {
                set keyname "key_${n}_exp${hasExpiry}"
                r set $keyname "value$n"

                # Set expiry if hasExpiry is 1
                if {$hasExpiry} {
                    set ttl [expr {3600 + $n}]
                    r expire $keyname $ttl
                    # Get the actual expiretime set by Redis to use as expected value
                    set expExpiry [r expiretime $keyname]
                }

                # Create list of class IDs to attach (1 through n)
                set class_ids {}
                for {set i 1} {$i <= $n} {incr i} {
                    lappend class_ids $i
                }

                # Randomize the order of metadata attachment
                set class_ids [lshuffle $class_ids]

                # Attach metadata in randomized order
                foreach cid $class_ids {
                    r keymeta.set [cname $cid] $keyname "meta$cid"
                }

                # Verify metadata before RDB save
                # Verify exactly n metadata classes are attached
                for {set i 1} {$i <= $maxClasses} {incr i} {
                    if {$i <= $n} {
                        assert_equal [r keymeta.get [cname $i] $keyname] "meta$i"
                    } else {
                        assert_equal [r keymeta.get [cname $i] $keyname] ""
                    }
                }

                # Verify expiry before RDB save
                if {$hasExpiry} {
                    set actual_expiretime [r expiretime $keyname]
                    assert_equal $actual_expiretime $expExpiry
                }

                # Save and reload from RDB (debug reload preserves modules)
                r save
                r debug reload

                # Verify metadata after RDB reload
                # Verify exactly n metadata classes are still attached
                for {set i 1} {$i <= $maxClasses} {incr i} {
                    if {$i <= $n} {
                        assert_equal [r keymeta.get [cname $i] $keyname] "meta$i"
                    } else {
                        assert_equal [r keymeta.get [cname $i] $keyname] ""
                    }
                }

                # Verify expiry after RDB reload
                if {$hasExpiry} {
                    set actual_expiretime [r expiretime $keyname]
                    assert_equal $actual_expiretime $expExpiry
                } else {
                    # Verify no expiry set
                    assert_equal [r expiretime $keyname] -1
                }
                flushallAndVerifyCleanup
            }
        }
    } {} {external:skip needs:save}

    # ========================================================================
    # RDB Flag Tests: ALLOW_IGNORE, RDBLOAD, RDBSAVE
    # ========================================================================

    # Test all combinations except the error case (ALLOW_IGNORE=0, RDBLOAD=0, RDBSAVE=1)
    foreach RDBLOAD {0 1} {
        foreach RDBSAVE {0 1} {
            foreach ALLOW_IGNORE {0 1} {
                # Skip the error case - we'll test it last since it causes RDB load to fail
                if {!$RDBLOAD && $RDBSAVE && !$ALLOW_IGNORE} { continue }

                test "RDB: SAVE and LOAD (ALLOW_IGNORE=$ALLOW_IGNORE, RDBLOAD=$RDBLOAD, RDBSAVE=$RDBSAVE)" {
                    # Flush all data and save empty RDB to start with a clean slate
                    r flushall
                    r save

                    # re-register class 1 with new flags. Expected re-registered same class ID
                    r keymeta.unregister [cname 1]
                    # dummy default spec
                    set newSpec "KEEPONCOPY"
                    if {$ALLOW_IGNORE} { append newSpec ":ALLOWIGNORE" }
                    if {$RDBLOAD} { append newSpec ":RDBLOAD" }
                    if {$RDBSAVE} { append newSpec ":RDBSAVE" }

                    # Must reuse same class-id that it had before
                    assert_equal $classes(1) [r keymeta.register [cname 1] 1 $newSpec]

                    r set key1 "value1"
                    r keymeta.set [cname 1] key1 "key1_meta1"
                    assert_equal [r keymeta.get [cname 1] key1] "key1_meta1"

                    r save
                    r debug reload

                    # Metadata is preserved only when BOTH rdb_save AND rdb_load are enabled
                    # Otherwise metadata is lost (either not saved, or saved but not loaded)
                    set metaPreserved [expr {$RDBSAVE && $RDBLOAD}]
                    set expectedMeta [expr {$metaPreserved ? "key1_meta1" : ""}]

                    assert_equal [r keymeta.get [cname 1] key1] $expectedMeta

                    flushallAndVerifyCleanup
                } {} {external:skip needs:save}
            }
        }
    }

    # Test the error case last (ALLOW_IGNORE=0, RDBLOAD=0, RDBSAVE=1)
    # This test causes RDB load to fail, so we test it last to avoid polluting subsequent tests
    test "RDB: SAVE and LOAD Invalid combination: (ALLOW_IGNORE=0, RDBLOAD=0, RDBSAVE=1)" {
        # re-register class 1 with RDBSAVE flag but no RDBLOAD or ALLOW_IGNORE
        r keymeta.unregister [cname 1]
        set newSpec "KEEPONCOPY:RDBSAVE"
        assert_equal $classes(1) [r keymeta.register [cname 1] 1 $newSpec]

        r set key1 "value1"
        r keymeta.set [cname 1] key1 "key1_meta1"
        assert_equal [r keymeta.get [cname 1] key1] "key1_meta1"

        r save

        # This combination causes RDB load to fail because:
        # - Metadata was saved (RDBSAVE=1)
        # - Class has no rdb_load callback (RDBLOAD=0)
        # - Errors are not ignored (ALLOW_IGNORE=0)
        catch {r debug reload} err
        assert_match "*Error trying to load the RDB dump*" $err
    } {} {external:skip needs:save}

    # ========================================================================
    # DUMP/RESTORE Tests
    # ========================================================================

    test {DUMP/RESTORE: all available metadata classes, optional TTL} {
        foreach withTTL {0 1} {
            for {set numClasses 1} {$numClasses <= $maxClasses} {incr numClasses} {
                # Re-register classes with RDBLOAD and RDBSAVE flags
                for {set cid 1} {$cid <= $numClasses} {incr cid} {
                    r keymeta.unregister [cname $cid]
                    assert_equal $classes($cid) [r keymeta.register [cname $cid] 1 $classesSpec($cid)]
                }

                # Create key with metadata classes
                r set key1 "value1"
                for {set i 1} {$i <= $numClasses} {incr i} {
                    r keymeta.set [cname $i] key1 "meta${i}_value"
                }

                if {$withTTL} { r expire key1 10000 }

                # Verify all metadata before DUMP
                for {set i 1} {$i <= $numClasses} {incr i} {
                    assert_equal [r keymeta.get [cname $i] key1] "meta${i}_value"
                }

                # DUMP the key
                set encoded [r dump key1]

                # Delete and RESTORE
                r del key1
                r restore key1 [expr {$withTTL ? 10000 : 0}] $encoded

                # Verify all metadata was restored
                assert_equal [r get key1] "value1"
                for {set i 1} {$i <= $numClasses} {incr i} {
                    assert_equal [r keymeta.get [cname $i] key1] "meta${i}_value"
                }
                if {$withTTL} { assert_range [r pttl key1] 9000 10000 }

                flushallAndVerifyCleanup
            }
        }
    }

    test {DUMP/RESTORE: REPLACE with metadata} {
        # Create key with metadata
        r set key1 value1
        r keymeta.set [cname 1] key1 "meta1_original"

        # DUMP the key
        set encoded1 [r dump key1]

        # Create different key with different metadata
        r set key1 value2
        r keymeta.set [cname 1] key1 "meta1_new"

        # DUMP the second version
        set encoded2 [r dump key1]

        # Delete and restore first version
        r del key1
        r restore key1 0 $encoded1
        assert_equal [r get key1] "value1"
        assert_equal [r keymeta.get [cname 1] key1] "meta1_original"

        # RESTORE second version with REPLACE
        r restore key1 0 $encoded2 replace
        assert_equal [r get key1] "value2"
        assert_equal [r keymeta.get [cname 1] key1] "meta1_new"

        flushallAndVerifyCleanup
    }

    test {DUMP/RESTORE: unknown modifiers are rejected and REPLACE drops target metadata} {
        r set restore:plain:source replacement
        set encoded [r dump restore:plain:source]

        r set restore:plain:target original
        r keymeta.set [cname 1] restore:plain:target target_meta

        assert_error {ERR syntax error*} {
            r restore restore:plain:target 0 $encoded replace keepmetadata
        }
        assert_equal original [r get restore:plain:target]
        assert_equal target_meta \
            [r keymeta.get [cname 1] restore:plain:target]

        r restore restore:plain:target 0 $encoded replace
        assert_equal replacement [r get restore:plain:target]
        assert_equal {} [r keymeta.get [cname 1] restore:plain:target]

        flushallAndVerifyCleanup
    }

    test {DUMP/RESTORE: duplicate metadata class is rejected} {
        # Payload layout: KEY_META opcode, numClasses, class records, then
        # type+value+version+crc. A plain DUMP of the same value gives the
        # tail length, which lets us cut out the single class record.
        r set plain v
        r set withmeta v
        r keymeta.set [cname 1] withmeta "dupmeta"
        set plain [r dump plain]
        set withmeta [r dump withmeta]
        assert_equal [format %c 243] [string index $withmeta 0]
        assert_equal [format %c 1] [string index $withmeta 1]
        set tailLen [string length $plain]
        set record [string range $withmeta 2 end-$tailLen]
        set tail [string range $withmeta end-[expr {$tailLen - 1}] end]
        r del plain withmeta

        r debug set-skip-checksum-validation 1
        foreach n {1 2 7} {
            set payload "[string index $withmeta 0][format %c $n][string repeat $record $n]$tail"
            if {$n == 1} {
                # Sanity: the rebuilt payload restores fine with one record
                r restore k 0 $payload
                assert_equal dupmeta [r keymeta.get [cname 1] k]
                r del k
            } else {
                set loglines [count_log_lines 0]
                assert_error {*Bad data format*} {r restore k 0 $payload}
                assert_equal 0 [r exists k]
                verify_log_message 0 "*Duplicate key metadata class '[cname 1]'*" $loglines
            }
        }
        r debug set-skip-checksum-validation 0

        flushallAndVerifyCleanup
    }


    # Test all combinations except the error case (ALLOW_IGNORE=0, RDBLOAD=0, RDBSAVE=1)
    foreach RDBLOAD {0 1} {
        foreach RDBSAVE {0 1} {
            foreach ALLOW_IGNORE {0 1} {
                # Skip the error case - we'll test it last since it causes RESTORE to fail
                if {!$RDBLOAD && $RDBSAVE && !$ALLOW_IGNORE} { continue }

                test "DUMP/RESTORE: (ALLOW_IGNORE=$ALLOW_IGNORE, RDBLOAD=$RDBLOAD, RDBSAVE=$RDBSAVE)" {
                    # re-register class 1 with new flags. Expected re-registered same class ID
                    r keymeta.unregister [cname 1]
                    # dummy default spec
                    set newSpec "KEEPONCOPY"
                    if {$ALLOW_IGNORE} { append newSpec ":ALLOWIGNORE" }
                    if {$RDBLOAD} { append newSpec ":RDBLOAD" }
                    if {$RDBSAVE} { append newSpec ":RDBSAVE" }

                    # Must reuse same class-id that it had before
                    assert_equal $classes(1) [r keymeta.register [cname 1] 1 $newSpec]

                    r set key1 "value1"
                    r keymeta.set [cname 1] key1 "key1_meta1"
                    assert_equal [r keymeta.get [cname 1] key1] "key1_meta1"

                    # DUMP & RESTORE
                    set encoded [r dump key1]
                    r del key1
                    r restore key1 0 $encoded

                    # Metadata is preserved only when BOTH rdb_save AND rdb_load are enabled
                    # Otherwise metadata is lost (either not saved, or saved but not loaded)
                    set metaPreserved [expr {$RDBSAVE && $RDBLOAD}]
                    set expectedMeta [expr {$metaPreserved ? "key1_meta1" : ""}]

                    assert_equal [r keymeta.get [cname 1] key1] $expectedMeta

                    flushallAndVerifyCleanup
                }
            }
        }
    }

    # Test the error case last (ALLOW_IGNORE=0, RDBLOAD=0, RDBSAVE=1)
    # This test causes RESTORE to fail, so we test it last to avoid polluting subsequent tests
    test "DUMP/RESTORE: Invalid combination: (ALLOW_IGNORE=0, RDBLOAD=0, RDBSAVE=1)" {
        # re-register class 1 with RDBSAVE flag but no RDBLOAD or ALLOW_IGNORE
        r keymeta.unregister [cname 1]
        set newSpec "KEEPONCOPY:RDBSAVE"
        assert_equal $classes(1) [r keymeta.register [cname 1] 1 $newSpec]

        r set key1 "value1"
        r keymeta.set [cname 1] key1 "key1_meta1"
        assert_equal [r keymeta.get [cname 1] key1] "key1_meta1"

        # DUMP the key
        set encoded [r dump key1]

        # Delete and try to RESTORE
        r del key1

        # This combination causes RESTORE to fail because:
        # - Metadata was saved (RDBSAVE=1)
        # - Class has no rdb_load callback (RDBLOAD=0)
        # - Errors are not ignored (ALLOW_IGNORE=0)
        catch {r restore key1 0 $encoded} err
        assert_match "*Bad data format*" $err

        flushallAndVerifyCleanup
    }
}

start_server {tags {"modules" "bitmap" "external:skip" "cluster:skip" "logreqres:skip"} overrides {appendonly yes appendfsync always save {} aof-use-rdb-preamble no enable-debug-command yes}} {
    test {AOF: bitmap conversion does not serialize NOAOF metadata} {
        r module load $testmodule
        r debug enable-keymeta-runtime-registration 1
        assert_equal 1 [r keymeta.register [cname 1] 1 \
            "ALLOWIGNORE:RDBLOAD:RDBSAVE:NOAOF"]
        set aof [get_last_incr_aof_path r]

        r set bitmap:aof-convert-meta [binary format H* 80]
        r keymeta.set [cname 1] bitmap:aof-convert-meta "conversion_meta"
        r pexpire bitmap:aof-convert-meta 600000
        set expire_at [r pexpiretime bitmap:aof-convert-meta]

        r config set bitmap-default-roaring yes
        assert_equal 1 [r setbit bitmap:aof-convert-meta 0 0]
        r config set bitmap-default-roaring no
        assert_equal bitmap [r type bitmap:aof-convert-meta]
        assert_equal "conversion_meta" \
            [r keymeta.get [cname 1] bitmap:aof-convert-meta]

        set fp [open $aof r]
        fconfigure $fp -translation binary
        set bitconvert_count 0
        set setbit_count 0
        set restore_count 0
        set keymeta_set_count 0
        while {1} {
            set cmd [read_from_aof $fp]
            if {$cmd eq ""} break
            if {[lindex $cmd 0] eq "bitconvert" &&
                [lindex $cmd 1] eq "bitmap:aof-convert-meta"} {
                incr bitconvert_count
            } elseif {[lindex $cmd 0] eq "setbit" &&
                [lindex $cmd 1] eq "bitmap:aof-convert-meta"} {
                incr setbit_count
            } elseif {[lindex $cmd 0] eq "restore" &&
                [lindex $cmd 1] eq "bitmap:aof-convert-meta"} {
                incr restore_count
            } elseif {[lindex $cmd 0] eq "keymeta.set"} {
                incr keymeta_set_count
            }
        }
        close $fp
        assert_equal 1 $bitconvert_count
        assert_equal 1 $setbit_count
        assert_equal 0 $restore_count
        assert_equal 0 $keymeta_set_count

        # The class deliberately has neither an AOF callback nor a persisted
        # command. In-place conversion preserves it while the key exists, but
        # does not invent an AOF representation for module-owned metadata.
        r debug loadaof
        assert_equal bitmap [r type bitmap:aof-convert-meta]
        assert_equal bitmap-roaring [r object encoding bitmap:aof-convert-meta]
        assert_equal $expire_at [r pexpiretime bitmap:aof-convert-meta]
        assert_equal {} \
            [r keymeta.get [cname 1] bitmap:aof-convert-meta]
        flushallAndVerifyCleanup
    }

    test {AOF: bitmap conversion retains AOF metadata recreated by the base file} {
        assert_equal 2 [r keymeta.register [cname 2] 1 "ALLOWIGNORE"]
        r config set auto-aof-rewrite-percentage 0

        set key bitmap:aof-convert-stale-meta
        r set $key [binary format H* 80]
        r keymeta.set [cname 2] $key "base_meta"
        r pexpire $key 600000
        set expire_at [r pexpiretime $key]

        # The base AOF contains an older serialized value. The later KEYMETA.SET
        # is intentionally not persisted, so replay reconstructs the base value
        # and BITCONVERT retains it in place.
        r bgrewriteaof
        waitForBgrewriteaof r
        set incr_aof [get_last_incr_aof_path r]
        r keymeta.set [cname 2] $key "conversion_meta"

        r config set bitmap-default-roaring yes
        assert_equal 1 [r setbit $key 0 0]
        r config set bitmap-default-roaring no
        assert_equal "conversion_meta" [r keymeta.get [cname 2] $key]

        set fp [open $incr_aof r]
        fconfigure $fp -translation binary
        set conversion_bitconvert 0
        set conversion_restore 0
        set keymeta_set_count 0
        while {1} {
            set cmd [read_from_aof $fp]
            if {$cmd eq ""} break
            if {[lindex $cmd 0] eq "bitconvert" && [lindex $cmd 1] eq $key} {
                incr conversion_bitconvert
            } elseif {[lindex $cmd 0] eq "restore" && [lindex $cmd 1] eq $key} {
                incr conversion_restore
            } elseif {[lindex $cmd 0] eq "keymeta.set"} {
                incr keymeta_set_count
            }
        }
        close $fp
        assert_equal 1 $conversion_bitconvert
        assert_equal 0 $conversion_restore
        assert_equal 0 $keymeta_set_count

        set active_before [r keymeta.active]
        r debug loadaof
        assert_equal bitmap [r type $key]
        assert_equal bitmap-roaring [r object encoding $key]
        assert_equal $expire_at [r pexpiretime $key]
        assert_equal "base_meta" [r keymeta.get [cname 2] $key]
        assert_equal $active_before [r keymeta.active]
        flushallAndVerifyCleanup
    }

    test {AOF: bitmap auto-conversion retains AOF-only metadata from the base file} {
        r config set auto-aof-rewrite-percentage 0

        set key bitmap:aof-convert-aof-only-meta
        r set $key [binary format H* 80]
        r keymeta.set [cname 2] $key "aof_only_conversion_meta"
        r pexpire $key 600000
        set expire_at [r pexpiretime $key]

        # The base AOF recreates this non-RDB class through its AOF callback.
        # The following incremental conversion must retain that attached value.
        r bgrewriteaof
        waitForBgrewriteaof r
        set incr_aof [get_last_incr_aof_path r]

        r config set bitmap-default-roaring yes
        assert_equal 1 [r setbit $key 0 0]
        r config set bitmap-default-roaring no
        assert_equal "aof_only_conversion_meta" \
            [r keymeta.get [cname 2] $key]

        set fp [open $incr_aof r]
        fconfigure $fp -translation binary
        set conversion_bitconvert 0
        set conversion_restore 0
        while {1} {
            set cmd [read_from_aof $fp]
            if {$cmd eq ""} break
            if {[lindex $cmd 0] eq "bitconvert" && [lindex $cmd 1] eq $key} {
                incr conversion_bitconvert
            } elseif {[lindex $cmd 0] eq "restore" && [lindex $cmd 1] eq $key} {
                incr conversion_restore
            }
        }
        close $fp
        assert_equal 1 $conversion_bitconvert
        assert_equal 0 $conversion_restore

        set active_before [r keymeta.active]
        r debug loadaof
        assert_equal bitmap [r type $key]
        assert_equal bitmap-roaring [r object encoding $key]
        assert_equal $expire_at [r pexpiretime $key]
        assert_equal "aof_only_conversion_meta" \
            [r keymeta.get [cname 2] $key]
        assert_equal $active_before [r keymeta.active]
        flushallAndVerifyCleanup
    }
}

start_server [list overrides [list loadmodule "$testmodule" enable-debug-command yes] tags {"modules" "bitmap" "repl" "external:skip" "cluster:skip"}] {
    set master [srv 0 client]
    set master_host [srv 0 host]
    set master_port [srv 0 port]

    start_server [list overrides [list loadmodule "$testmodule" enable-debug-command yes] tags {"modules" "bitmap" "repl" "external:skip" "cluster:skip"}] {
        set replica [srv 0 client]

        foreach client [list $master $replica] {
            $client debug enable-keymeta-runtime-registration 1
            # UNLINKFREE makes an accidental replay-side metadata unlink
            # observable: its callback frees the value immediately.
            assert_equal 1 [$client keymeta.register [cname 1] 1 \
                "UNLINKFREE:ALLOWIGNORE"]
            assert_equal 2 [$client keymeta.register [cname 2] 1 \
                "ALLOWIGNORE:RDBLOAD:RDBSAVE:NOAOF"]
            # Leave an unused class between two attached classes so in-place
            # conversion also covers gaps in the metadata bitmask.
            assert_equal 3 [$client keymeta.register [cname 3] 1 "ALLOWIGNORE"]
            assert_equal 4 [$client keymeta.register [cname 4] 1 \
                "ALLOWIGNORE:RDBLOAD:RDBSAVE:NOAOF"]
        }

        $replica replicaof $master_host $master_port
        wait_for_sync $replica
        $replica config set replica-read-only no

        test {Replication: bitmap conversion preserves metadata attached on each node} {
            set keys [list bitmap:repl-meta:setbit bitmap:repl-meta:bitfield]
            foreach key $keys {
                $master set $key [binary format H* 80]
                $master pexpire $key 600000
            }
            wait_for_ofs_sync $master $replica

            foreach key $keys {
                # Non-RDB metadata exists independently on both targets.
                $master keymeta.set [cname 1] $key "local_only_meta"
                $replica keymeta.set [cname 1] $key "local_only_meta"

                # The primary carries two non-contiguous local classes.
                $master keymeta.set [cname 2] $key "primary_meta_2"
                $master keymeta.set [cname 4] $key "primary_meta_4"
            }

            # Each replica key has one different local class and is missing the
            # other. BITCONVERT must preserve this node-local state rather than
            # replacing it from a serialized primary payload.
            $replica keymeta.set [cname 2] [lindex $keys 0] \
                "replica_meta_2"
            $replica keymeta.set [cname 4] [lindex $keys 1] \
                "replica_meta_4"
            assert_equal 6 [$master keymeta.active]
            assert_equal 4 [$replica keymeta.active]

            set expires {}
            foreach key $keys {
                lappend expires [$master pexpiretime $key]
            }

            $master config set bitmap-default-roaring yes
            assert_equal 1 [$master setbit [lindex $keys 0] 0 0]
            assert_equal {1} [$master bitfield [lindex $keys 1] SET u1 0 0]
            $master config set bitmap-default-roaring no
            wait_for_ofs_sync $master $replica

            foreach client [list $master $replica] {
                for {set i 0} {$i < [llength $keys]} {incr i} {
                    set key [lindex $keys $i]
                    assert_equal bitmap [$client type $key]
                    assert_equal bitmap-roaring [$client object encoding $key]
                    assert_equal [lindex $expires $i] [$client pexpiretime $key]
                    assert_equal "local_only_meta" \
                        [$client keymeta.get [cname 1] $key]
                    assert_equal {} [$client keymeta.get [cname 3] $key]
                }
            }

            foreach key $keys {
                assert_equal "primary_meta_2" \
                    [$master keymeta.get [cname 2] $key]
                assert_equal "primary_meta_4" \
                    [$master keymeta.get [cname 4] $key]
            }
            assert_equal "replica_meta_2" \
                [$replica keymeta.get [cname 2] [lindex $keys 0]]
            assert_equal {} \
                [$replica keymeta.get [cname 4] [lindex $keys 0]]
            assert_equal {} \
                [$replica keymeta.get [cname 2] [lindex $keys 1]]
            assert_equal "replica_meta_4" \
                [$replica keymeta.get [cname 4] [lindex $keys 1]]
            assert_equal 6 [$master keymeta.active]
            assert_equal 4 [$replica keymeta.active]

            $master flushall
            wait_for_ofs_sync $master $replica
            assert_equal 0 [$master keymeta.active]
            assert_equal 0 [$replica keymeta.active]
        }

        test {Replication: BITIMPORT retains node-local metadata across conversion and native merges} {
            set key bitmap:repl-meta:bitimport
            $master set $key [binary format H* 80]
            $master pexpire $key 600000
            set expire_at [$master pexpiretime $key]
            wait_for_ofs_sync $master $replica
            $master keymeta.set [cname 1] $key primary_meta
            $replica keymeta.set [cname 1] $key replica_meta

            # A one-element ROARING32 array. First convert the string and
            # import bit 1, then merge bit 2 into the existing native bitmap.
            set header 3a300000010000000000000010000000
            $master config set bitmap-default-roaring yes
            assert_equal OK [$master bitimport $key [binary format H* ${header}0100] FORMAT ROARING32]
            $master config set bitmap-default-roaring no
            assert_equal OK [$master bitimport $key [binary format H* ${header}0200] FORMAT ROARING32]
            wait_for_ofs_sync $master $replica

            foreach client [list $master $replica] expected {primary_meta replica_meta} {
                assert_equal bitmap [$client type $key]
                assert_equal [binary format H* e0] [$client debug bitmap-raw $key]
                assert_equal $expire_at [$client pexpiretime $key]
                assert_equal $expected [$client keymeta.get [cname 1] $key]
            }
        }
    }
}

test "RDB: Load with different module registration order preserves metadata correctly" {
    # This test verifies out-of-order metadata attachment during RDB load.
    # When modules register in different order at load time vs save time,
    # metadata values should still be correctly associated with their classes.
    start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command yes}} {
        r module load $testmodule
        r debug enable-keymeta-runtime-registration 1

        # Helper function to generate class names (needed in inner scope)
        proc cname {id} { return "CLS$id" }

        # Register classes in order: 1, 2, 3
        set spec1 "KEEPONCOPY:ALLOWIGNORE:RDBLOAD:RDBSAVE"
        set spec2 "KEEPONRENAME:ALLOWIGNORE:RDBLOAD:RDBSAVE"
        set spec3 "KEEPONMOVE:ALLOWIGNORE:RDBLOAD:RDBSAVE"

        set class1 [r keymeta.register [cname 1] 1 $spec1]
        set class2 [r keymeta.register [cname 2] 1 $spec2]
        set class3 [r keymeta.register [cname 3] 1 $spec3]

        # Verify class IDs match registration order.
        assert_equal [expr {$class1 + 1}] $class2 "Class 2 follows class 1"
        assert_equal [expr {$class2 + 1}] $class3 "Class 3 follows class 2"

        # OUTER SERVER: Create RDB with classes registered in order 1,2,3
        r flushall
        r set mykey "myvalue"
        r keymeta.set [cname 1] mykey "metadata_for_class1"
        r keymeta.set [cname 2] mykey "metadata_for_class2"
        r keymeta.set [cname 3] mykey "metadata_for_class3"

        # Verify metadata before save
        assert_equal [r keymeta.get [cname 1] mykey] "metadata_for_class1"
        assert_equal [r keymeta.get [cname 2] mykey] "metadata_for_class2"
        assert_equal [r keymeta.get [cname 3] mykey] "metadata_for_class3"

        r save

        # Get RDB file path & Copy RDB to a temp location with unique name
        set rdb_dir [lindex [r config get dir] 1]
        set rdb_file [lindex [r config get dbfilename] 1]
        set rdb_path [file join $rdb_dir $rdb_file]
        set temp_rdb [file join $rdb_dir "temp_metadata_outoforder_[pid].rdb"]
        file copy -force $rdb_path $temp_rdb

        # INNER SERVER: Start new server, register classes in DIFFERENT order, then load RDB
        start_server [list overrides [list dir $rdb_dir enable-debug-command yes]] {
            r module load $testmodule
            r debug enable-keymeta-runtime-registration 1

            # Helper function to generate class names (needed in inner scope)
            proc cname {id} { return "CLS$id" }

            # Register classes in DIFFERENT order: 3, 1, 2
            # This simulates a server where modules load in different order
            set spec1 "KEEPONCOPY:ALLOWIGNORE:RDBLOAD:RDBSAVE"
            set spec2 "KEEPONRENAME:ALLOWIGNORE:RDBLOAD:RDBSAVE"
            set spec3 "KEEPONMOVE:ALLOWIGNORE:RDBLOAD:RDBSAVE"

            set class3 [r keymeta.register [cname 3] 1 $spec3]
            set class1 [r keymeta.register [cname 1] 1 $spec1]
            set class2 [r keymeta.register [cname 2] 1 $spec2]

            # Verify class IDs are assigned by registration order, not name.
            assert_equal [expr {$class3 + 1}] $class1 "Class 1 follows class 3"
            assert_equal [expr {$class1 + 1}] $class2 "Class 2 follows class 1"

            # Copy the saved RDB to this server's dbfilename
            set inner_rdb_file [lindex [r config get dbfilename] 1]
            set inner_rdb_path [file join $rdb_dir $inner_rdb_file]
            file copy -force $temp_rdb $inner_rdb_path

            # NOW load the RDB (AFTER registration in different order)
            # Use 'nosave' to reload from the copied RDB without saving current state first
            r debug reload nosave

            # Verify the key exists
            assert_equal [r exists mykey] 1 "Key should exist after RDB load"
            assert_equal [r get mykey] "myvalue" "Key value should be preserved"

            # Verify metadata values are correctly associated with their classes
            # WITHOUT metadata would be swapped because:
            # - At SAVE time (outer): classes registered in order 1,2,3
            # - At LOAD time (inner): classes registered in order 3,1,2
            # - RDB contains metadata in saved order, but keyMetaClassLookupByName
            #   maps them back to correct classes by NAME, not by registration order
            assert_equal [r keymeta.get [cname 1] mykey] "metadata_for_class1"
            assert_equal [r keymeta.get [cname 2] mykey] "metadata_for_class2"
            assert_equal [r keymeta.get [cname 3] mykey] "metadata_for_class3"
        }

        # Cleanup temp file
        file delete $temp_rdb

    }
} {} {external:skip needs:save}

test "RDB: File size same with/without metadata when no rdb_save callback" {
    # This test verifies that when a metadata class has no rdb_save callback,
    # the metadata is not serialized to RDB, so the RDB file size should be
    # approximately the same (within a small tolerance for header differences).

    start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command yes}} {
        r module load $testmodule
        r debug enable-keymeta-runtime-registration 1

        # Get RDB directory
        set rdb_dir [lindex [r config get dir] 1]
        set rdb_file [lindex [r config get dbfilename] 1]
        set rdb_path [file join $rdb_dir $rdb_file]

        # Test 1: Create key WITHOUT metadata and save
        r flushall
        r set key1 "test_value_12345"
        r save
        set size_without_meta [file size $rdb_path]
        
        # Test 2: Create identical key WITH metadata (but no rdb_save) and save        
        # Register a class WITHOUT rdb_save callback (RDBSAVE=0)
        # Use ALLOWIGNORE so loading doesn't fail when metadata is missing
        set spec "ALLOWIGNORE"
        r keymeta.register [cname 1] 1 $spec
        
        r flushall
        r set key1 "test_value_12345"
        r keymeta.set [cname 1] key1 "some_metadata_value"

        # Verify metadata is attached
        assert_equal [r keymeta.get [cname 1] key1] "some_metadata_value"

        r save
        set size_with_meta [file size $rdb_path]

        # The file sizes should be the same (metadata not serialized)
        assert_equal $size_without_meta $size_with_meta
    }
} {} {external:skip needs:save}

test "AOF: Roaring bitmap rewrite preserves AOF-only metadata" {
    start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command yes}} {
        r module load $testmodule
        r debug enable-keymeta-runtime-registration 1

        # The test module always installs an AOF callback. Omitting RDBSAVE and
        # RDBLOAD makes this metadata class intentionally AOF-only.
        assert_equal 1 [r keymeta.register [cname 1] 1 "ALLOWIGNORE"]

        r config set appendonly yes
        r config set auto-aof-rewrite-percentage 0
        r config set aof-use-rdb-preamble no
        waitForBgrewriteaof r

        r config set bitmap-default-roaring yes
        r setbit bitmap:aof-only-meta 1000 1
        r config set bitmap-default-roaring no
        r keymeta.set [cname 1] bitmap:aof-only-meta "aof_only_meta"

        r bgrewriteaof
        waitForBgrewriteaof r

        set aof_dir [lindex [r config get dir] 1]
        set aof_base_filename [lindex [r config get appendfilename] 1]
        set aof_files [glob -nocomplain -directory $aof_dir appendonlydir/${aof_base_filename}.*.base.aof]
        assert {[llength $aof_files] > 0}
        set fp [open [lindex [lsort $aof_files] end] r]
        set aof_content [read $fp]
        close $fp

        assert_match "*RESTORE*bitmap:aof-only-meta*" $aof_content
        assert_match "*KEYMETA.SET*[cname 1]*bitmap:aof-only-meta*aof_only_meta*" $aof_content
        assert_equal 1 [regexp -all {KEYMETA\.SET} $aof_content]

        r debug loadaof
        assert_equal bitmap [r type bitmap:aof-only-meta]
        assert_equal "aof_only_meta" \
            [r keymeta.get [cname 1] bitmap:aof-only-meta]
    }
} {} {external:skip}

test "AOF: Roaring bitmap rewrite omits metadata without an AOF callback" {
    start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command yes}} {
        r module load $testmodule
        r debug enable-keymeta-runtime-registration 1

        assert_equal 1 [r keymeta.register [cname 1] 1 \
            "ALLOWIGNORE:RDBLOAD:RDBSAVE:NOAOF"]

        r config set appendonly yes
        r config set auto-aof-rewrite-percentage 0
        r config set aof-use-rdb-preamble no
        waitForBgrewriteaof r

        r config set bitmap-default-roaring yes
        r setbit bitmap:rdb-only-meta 1000 1
        r config set bitmap-default-roaring no
        r keymeta.set [cname 1] bitmap:rdb-only-meta "rdb_only_meta"

        r bgrewriteaof
        waitForBgrewriteaof r

        set aof_dir [lindex [r config get dir] 1]
        set aof_base_filename [lindex [r config get appendfilename] 1]
        set aof_files [glob -nocomplain -directory $aof_dir appendonlydir/${aof_base_filename}.*.base.aof]
        assert {[llength $aof_files] > 0}
        set fp [open [lindex [lsort $aof_files] end] r]
        set aof_content [read $fp]
        close $fp

        assert_match "*RESTORE*bitmap:rdb-only-meta*" $aof_content
        assert_no_match "*KEYMETA.SET*" $aof_content

        r debug loadaof
        assert_equal bitmap [r type bitmap:rdb-only-meta]
        assert_equal "" [r keymeta.get [cname 1] bitmap:rdb-only-meta]
    }
} {} {external:skip}

test "AOF: Roaring bitmap rewrite persists AOF-capable KeyMeta once" {
    start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command yes}} {
        r module load $testmodule
        r debug enable-keymeta-runtime-registration 1

        assert_equal 1 [r keymeta.register [cname 1] 1 \
            "ALLOWIGNORE:RDBLOAD:RDBSAVE"]
        assert_equal 2 [r keymeta.register [cname 2] 1 \
            "ALLOWIGNORE:RDBLOAD:RDBSAVE:NOAOF"]
        assert_equal 3 [r keymeta.register [cname 3] 1 "ALLOWIGNORE"]

        r config set appendonly yes
        r config set auto-aof-rewrite-percentage 0
        r config set aof-use-rdb-preamble no
        waitForBgrewriteaof r

        set key bitmap:all-meta-paths
        r config set bitmap-default-roaring yes
        r setbit $key 1000 1
        r config set bitmap-default-roaring no
        r keymeta.set [cname 1] $key dual-path
        r keymeta.set [cname 2] $key rdb-only
        r keymeta.set [cname 3] $key aof-only

        r bgrewriteaof
        waitForBgrewriteaof r

        set aof_dir [lindex [r config get dir] 1]
        set aof_base_filename [lindex [r config get appendfilename] 1]
        set aof_files [glob -nocomplain -directory $aof_dir \
            appendonlydir/${aof_base_filename}.*.base.aof]
        assert {[llength $aof_files] > 0}

        set fp [open [lindex [lsort $aof_files] end] r]
        fconfigure $fp -translation binary
        set restore_count 0
        set restore_payload ""
        set callback_classes {}
        while {1} {
            set cmd [read_from_aof $fp]
            if {$cmd eq ""} break
            if {[lindex $cmd 0] eq "restore" && [lindex $cmd 1] eq $key} {
                incr restore_count
                set restore_payload [lindex $cmd 3]
            } elseif {[lindex $cmd 0] eq "keymeta.set" &&
                      [lindex $cmd 2] eq $key} {
                lappend callback_classes [lindex $cmd 1]
            }
        }
        close $fp

        assert_equal 1 $restore_count
        assert {$restore_payload ne ""}
        assert_equal [lsort [list [cname 1] [cname 3]]] \
            [lsort $callback_classes]

        # Full replay restores only the two classes with AOF callbacks.
        r debug loadaof
        assert_equal bitmap [r type $key]
        assert_equal dual-path [r keymeta.get [cname 1] $key]
        assert_equal "" [r keymeta.get [cname 2] $key]
        assert_equal aof-only [r keymeta.get [cname 3] $key]

        # Replaying the RESTORE payload alone proves that it contains no
        # KeyMeta from any class.
        r restore bitmap:payload-only 0 $restore_payload
        assert_equal "" [r keymeta.get [cname 1] bitmap:payload-only]
        assert_equal "" [r keymeta.get [cname 2] bitmap:payload-only]
        assert_equal "" [r keymeta.get [cname 3] bitmap:payload-only]
    }
} {} {external:skip}

test "RESTORE-based AOF payload omits KeyMeta" {
    start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command yes}} {
        r module load $testmodule
        r debug enable-keymeta-runtime-registration 1

        # Class 1 can restore itself through either RDB or AOF. Class 2 is
        # RDB-only, and class 3 is AOF-only.
        set class1 [r keymeta.register [cname 1] 1 \
            "ALLOWIGNORE:RDBLOAD:RDBSAVE"]
        set class2 [r keymeta.register [cname 2] 1 \
            "ALLOWIGNORE:RDBLOAD:RDBSAVE:NOAOF"]
        set class3 [r keymeta.register [cname 3] 1 "ALLOWIGNORE"]
        assert_equal [expr {$class1 + 1}] $class2
        assert_equal [expr {$class2 + 1}] $class3

        r set source value
        r keymeta.set [cname 1] source dual-path
        r keymeta.set [cname 2] source rdb-only
        r keymeta.set [cname 3] source aof-only

        set normal_payload [r dump source]
        set aof_payload [r debug keymeta-aof-dump source]

        # Normal DUMP keeps every RDB-saveable metadata class.
        r restore normal-copy 0 $normal_payload
        assert_equal dual-path [r keymeta.get [cname 1] normal-copy]
        assert_equal rdb-only [r keymeta.get [cname 2] normal-copy]
        assert_equal "" [r keymeta.get [cname 3] normal-copy]

        # The AOF payload omits all metadata. keyMetaOnAof() is the sole
        # metadata persistence path for command-form AOF rewrites.
        r restore aof-copy 0 $aof_payload
        assert_equal "" [r keymeta.get [cname 1] aof-copy]
        assert_equal "" [r keymeta.get [cname 2] aof-copy]
        assert_equal "" [r keymeta.get [cname 3] aof-copy]
    }
} {} {external:skip}

# ============================================================================
# RM_RemoveKeyMeta
# ============================================================================
start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command yes key-memory-histograms yes}} {
    r module load $testmodule
    r debug enable-keymeta-runtime-registration 1
    # Verify per-slot allocation size tracking stays consistent along the way
    r debug ALLOCSIZE-SLOTS-ASSERT 1

    for {set cid 1} {$cid <= 3} {incr cid} {
        r keymeta.register [cname $cid] 1 "KEEPONCOPY:KEEPONRENAME:ALLOWIGNORE:RDBLOAD:RDBSAVE"
    }

    test {RemoveKeyMeta - releases the slot, MEMORY USAGE shrinks back} {
        r set k1 v1
        set mem_before [r memory usage k1]
        # Attach two classes. Depending on the allocator, a single 8-byte slot
        # might not be enough to cross a size class.
        r keymeta.set [cname 1] k1 "meta1"
        r keymeta.set [cname 2] k1 "meta2"
        set mem_attached [r memory usage k1]
        assert_morethan $mem_attached $mem_before
        assert_equal 1 [r keymeta.attached [cname 1] k1]

        assert_equal OK [r keymeta.remove [cname 1] k1]
        assert_equal 0 [r keymeta.attached [cname 1] k1]
        assert_equal "" [r keymeta.get [cname 1] k1]
        assert_equal OK [r keymeta.remove [cname 2] k1]
        assert_equal $mem_before [r memory usage k1]
        assert_equal v1 [r get k1]
        assert_equal 0 [r keymeta.active]

        # Can be attached again after removal
        r keymeta.set [cname 1] k1 "meta1_again"
        r keymeta.set [cname 2] k1 "meta2_again"
        assert_equal "meta1_again" [r keymeta.get [cname 1] k1]
        assert_equal $mem_attached [r memory usage k1]

        flushallAndVerifyCleanup
    }

    test {RemoveKeyMeta - free callback is invoked on the removed value} {
        r set k1 v1
        r keymeta.set [cname 1] k1 "meta1"
        r keymeta.set [cname 2] k1 "meta2"
        set freecalls [r keymeta.freecalls]

        # Invoked once, only for the removed class
        assert_equal OK [r keymeta.remove [cname 1] k1]
        assert_equal [expr {$freecalls + 1}] [r keymeta.freecalls]
        assert_equal 1 [r keymeta.active]
        assert_equal "meta2" [r keymeta.get [cname 2] k1]

        # Not invoked if the class is not attached
        assert_equal OK [r keymeta.remove [cname 1] k1]
        assert_equal [expr {$freecalls + 1}] [r keymeta.freecalls]

        # Not invoked again for the removed class once the key is deleted
        r del k1
        assert_equal [expr {$freecalls + 2}] [r keymeta.freecalls]
        assert_equal 0 [r keymeta.active]
    }

    test {RemoveKeyMeta - class not attached, missing key, read-only key} {
        r set k1 v1
        set mem_before [r memory usage k1]

        # Not attached: no-op that returns REDISMODULE_OK
        assert_equal OK [r keymeta.remove [cname 1] k1]
        assert_equal $mem_before [r memory usage k1]

        r keymeta.set [cname 1] k1 "meta1"
        assert_equal OK [r keymeta.remove [cname 1] k1]
        assert_equal OK [r keymeta.remove [cname 1] k1]
        assert_equal $mem_before [r memory usage k1]

        # Key not opened for writing
        r keymeta.set [cname 1] k1 "meta1"
        assert_error {*failed to remove metadata*} {r keymeta.remove [cname 1] k1 READONLY}
        assert_equal "meta1" [r keymeta.get [cname 1] k1]

        # Missing key
        assert_equal "" [r keymeta.remove [cname 1] nosuchkey]

        flushallAndVerifyCleanup
    }

    foreach ttl_first {1 0} {
        test "RemoveKeyMeta - key with TTL (TTL set before metadata: $ttl_first)" {
            r set k1 v1
            if {$ttl_first} { r pexpire k1 100000 }
            r keymeta.set [cname 1] k1 "meta1"
            r keymeta.set [cname 2] k1 "meta2"
            if {!$ttl_first} { r pexpire k1 100000 }
            set expiretime [r pexpiretime k1]

            assert_equal OK [r keymeta.remove [cname 1] k1]
            assert_equal $expiretime [r pexpiretime k1]
            assert_equal "meta2" [r keymeta.get [cname 2] k1]
            assert_equal OK [r keymeta.remove [cname 2] k1]
            assert_equal $expiretime [r pexpiretime k1]
            assert_equal v1 [r get k1]
            assert_equal 0 [r keymeta.active]

            # Still registered in db->expires
            r pexpire k1 1
            wait_for_condition 50 20 {
                [r dbsize] == 0
            } else {
                fail "Key was not expired after metadata removal"
            }
            assert_equal 0 [r keymeta.active]
        }
    }

    test {RemoveKeyMeta - remaining classes keep their values} {
        r set k1 v1
        set mem_before [r memory usage k1]
        for {set cid 1} {$cid <= 3} {incr cid} {
            r keymeta.set [cname $cid] k1 "meta$cid"
        }

        # Remove the middle, then the first, then the last one
        assert_equal OK [r keymeta.remove [cname 2] k1]
        assert_equal {1 0 1} [list [r keymeta.attached [cname 1] k1] \
            [r keymeta.attached [cname 2] k1] [r keymeta.attached [cname 3] k1]]
        assert_equal "meta1" [r keymeta.get [cname 1] k1]
        assert_equal "meta3" [r keymeta.get [cname 3] k1]
        assert_equal 2 [r keymeta.active]

        assert_equal OK [r keymeta.remove [cname 1] k1]
        assert_equal "meta3" [r keymeta.get [cname 3] k1]
        assert_equal 1 [r keymeta.active]

        assert_equal OK [r keymeta.remove [cname 3] k1]
        assert_equal 0 [r keymeta.active]
        assert_equal $mem_before [r memory usage k1]
        assert_equal v1 [r get k1]

        flushallAndVerifyCleanup
    }

    test {RemoveKeyMeta - string encodings are preserved} {
        foreach {val enc} [list short embstr [string repeat x 100] raw 12345 int] {
            r set k1 $val
            r keymeta.set [cname 1] k1 "meta1"
            r keymeta.set [cname 2] k1 "meta2"
            assert_equal OK [r keymeta.remove [cname 1] k1]
            assert_equal $val [r get k1]
            assert_encoding $enc k1
            assert_equal "meta2" [r keymeta.get [cname 2] k1]
            assert_equal OK [r keymeta.remove [cname 2] k1]
            assert_equal $val [r get k1]
            assert_encoding $enc k1
            assert_equal 0 [r keymeta.active]
        }
        flushallAndVerifyCleanup
    }

    foreach with_ttl {0 1} {
        test "RemoveKeyMeta - hash with field expiration (key TTL: $with_ttl)" {
            r hset h1 f1 v1 f2 v2
            r hpexpire h1 100000 FIELDS 1 f1
            if {$with_ttl} { r pexpire h1 100000 }
            set expiretime [r pexpiretime h1]
            set fexpiretime [r hpexpiretime h1 FIELDS 2 f1 f2]
            r keymeta.set [cname 1] h1 "meta1"
            r keymeta.set [cname 2] h1 "meta2"

            assert_equal OK [r keymeta.remove [cname 1] h1]
            assert_equal "meta2" [r keymeta.get [cname 2] h1]
            assert_equal $expiretime [r pexpiretime h1]
            assert_equal $fexpiretime [r hpexpiretime h1 FIELDS 2 f1 f2]
            assert_equal {f1 f2 v1 v2} [lsort [r hgetall h1]]

            # Still registered in db->subexpires: field gets actively expired
            r hpexpire h1 1 FIELDS 1 f1
            wait_for_condition 50 20 {
                [r hlen h1] == 1
            } else {
                fail "Hash field was not expired after metadata removal"
            }
            assert_equal "meta2" [r keymeta.get [cname 2] h1]

            # Last field expires, key gets deleted along with remaining metadata
            assert_equal OK [r keymeta.remove [cname 2] h1]
            r keymeta.set [cname 3] h1 "meta3"
            r hpexpire h1 1 FIELDS 1 f2
            wait_for_condition 50 20 {
                [r dbsize] == 0
            } else {
                fail "Hash was not deleted after metadata removal"
            }
            assert_equal 0 [r keymeta.active]
        }
    }

    foreach enc {listpack quicklist} {
        test "SetKeyMeta / RemoveKeyMeta - cached list iterator survives realloc ($enc)" {
            if {$enc eq "quicklist"} {
                r config set list-max-listpack-size 4
            }
            r rpush l1 a b c d e f g h
            assert_encoding $enc l1

            # Attaching a new class and detaching it both reallocate the key
            assert_equal {a b} [r keymeta.listiter [cname 1] l1 SET]
            assert_equal "listiter" [r keymeta.get [cname 1] l1]
            assert_equal {a b} [r keymeta.listiter [cname 1] l1 REMOVE]
            assert_equal 0 [r keymeta.attached [cname 1] l1]
            assert_equal {a b c d e f g h} [r lrange l1 0 -1]

            r config set list-max-listpack-size -2
            flushallAndVerifyCleanup
        }
    }

    test {RemoveKeyMeta - DEBUG RELOAD after removal} {
        r set k1 v1
        r set k2 v2
        r pexpire k2 100000
        set expiretime [r pexpiretime k2]
        foreach key {k1 k2} {
            r keymeta.set [cname 1] $key "meta1"
            r keymeta.set [cname 2] $key "meta2"
            assert_equal OK [r keymeta.remove [cname 1] $key]
        }
        assert_equal OK [r keymeta.remove [cname 2] k2]

        r debug reload

        assert_equal 0 [r keymeta.attached [cname 1] k1]
        assert_equal "meta2" [r keymeta.get [cname 2] k1]
        assert_equal v1 [r get k1]
        assert_equal 0 [r keymeta.attached [cname 1] k2]
        assert_equal 0 [r keymeta.attached [cname 2] k2]
        assert_equal v2 [r get k2]
        assert_equal $expiretime [r pexpiretime k2]
        assert_equal 1 [r keymeta.active]

        flushallAndVerifyCleanup
    } {} {needs:debug}

    test {RemoveKeyMeta - COPY and RENAME after removal} {
        r set k1 v1
        r keymeta.set [cname 1] k1 "meta1"
        r keymeta.set [cname 2] k1 "meta2"
        assert_equal OK [r keymeta.remove [cname 1] k1]

        r copy k1 k2
        assert_equal 0 [r keymeta.attached [cname 1] k2]
        assert_equal "meta2" [r keymeta.get [cname 2] k2]
        assert_equal 2 [r keymeta.active]

        r rename k1 k3
        assert_equal 0 [r keymeta.attached [cname 1] k3]
        assert_equal "meta2" [r keymeta.get [cname 2] k3]
        assert_equal v1 [r get k3]

        # No metadata left at all
        assert_equal OK [r keymeta.remove [cname 2] k3]
        r copy k3 k4
        r rename k3 k5
        foreach key {k4 k5} {
            assert_equal 0 [r keymeta.attached [cname 1] $key]
            assert_equal 0 [r keymeta.attached [cname 2] $key]
            assert_equal v1 [r get $key]
        }
        assert_equal 1 [r keymeta.active]

        flushallAndVerifyCleanup
    }
}

test "Creating key metadata not during OnLoad should fail" {
    # Start server without enabling keymeta runtime registration debug flag
    start_server {tags {"modules" "external:skip" "cluster:skip"} overrides {enable-debug-command no}} {
        r module load $testmodule
        # Creating a class not during server startup should fail
        catch {r keymeta.register [cname 1] 1 "ALLOWIGNORE"} err
        assert_match {*failed to create metadata class*} $err
    }
} {} {external:skip needs:save}
