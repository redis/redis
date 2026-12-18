set testmodule [file normalize tests/modules/stream.so]

start_server {tags {"modules external:skip"}} {
    r module load $testmodule
    # Also cover the INFO Streams bookkeeping: the module stream API.
    arm_stream_stats_assert

    test {Module stream add and delete} {
        r del mystream
        # add to empty key
        set streamid1 [r stream.add mystream item 1 value a]
        # add to existing stream
        set streamid2 [r stream.add mystream item 2 value b]
        # check result
        assert { [string match "*-*" $streamid1] }
        set items [r XRANGE mystream - +]
        assert_equal $items \
            "{$streamid1 {item 1 value a}} {$streamid2 {item 2 value b}}"
        # delete one of them and try deleting non-existing ID
        assert_equal OK [r stream.delete mystream $streamid1]
        assert_error "ERR StreamDelete*" {r stream.delete mystream 123-456}
        assert_error "Invalid stream ID*" {r stream.delete mystream foo}
        assert_equal "{$streamid2 {item 2 value b}}" [r XRANGE mystream - +]
        # check error condition: wrong type
        r del mystream
        r set mystream mystring
        assert_error "ERR StreamAdd*" {r stream.add mystream item 1 value a}
        assert_error "ERR StreamDelete*" {r stream.delete mystream 123-456}
    }

    test {Module stream add unblocks blocking xread} {
        r del mystream

        # Blocking XREAD on an empty key
        set rd1 [redis_deferring_client]
        $rd1 XREAD BLOCK 3000 STREAMS mystream $
        # wait until client is actually blocked
        wait_for_condition 50 100 {
            [s 0 blocked_clients] eq {1}
        } else {
            fail "Client is not blocked"
        }
        set id [r stream.add mystream field 1 value a]
        assert_equal "{mystream {{$id {field 1 value a}}}}" [$rd1 read]

        # Blocking XREAD on an existing stream
        set rd2 [redis_deferring_client]
        $rd2 XREAD BLOCK 3000 STREAMS mystream $
        # wait until client is actually blocked
        wait_for_condition 50 100 {
            [s 0 blocked_clients] eq {1}
        } else {
            fail "Client is not blocked"
        }
        set id [r stream.add mystream field 2 value b]
        assert_equal "{mystream {{$id {field 2 value b}}}}" [$rd2 read]
    }

    test {Module stream add benchmark (1M stream add)} {
        set n 1000000
        r del mystream
        set result [r stream.addn mystream $n field value]
        assert_equal $result $n
    }

    test {Module stream XADD big fields doesn't create empty key} {
        set original_proto [config_get_set proto-max-bulk-len 2147483647] ;#2gb
        set original_query [config_get_set client-query-buffer-limit 2147483647] ;#2gb

        r del mystream
        r write "*4\r\n\$10\r\nstream.add\r\n\$8\r\nmystream\r\n\$5\r\nfield\r\n"
        catch {
            write_big_bulk 1073741824 ;#1gb
        } err
        assert {$err eq "ERR StreamAdd failed"}
        assert_equal 0 [r exists mystream]

        # restore defaults
        r config set proto-max-bulk-len $original_proto
        r config set client-query-buffer-limit $original_query
    } {OK} {large-memory}

    test {Module stream iterator} {
        r del mystream
        set streamid1 [r xadd mystream * item 1 value a]
        set streamid2 [r xadd mystream * item 2 value b]
        # range result
        set result1 [r stream.range mystream "-" "+"]
        set expect1 [r xrange mystream "-" "+"]
        assert_equal $result1 $expect1
        # reverse range
        set result_rev [r stream.range mystream "+" "-"]
        set expect_rev [r xrevrange mystream "+" "-"]
        assert_equal $result_rev $expect_rev

        # only one item: range with startid = endid
        set result2 [r stream.range mystream "-" $streamid1]
        assert_equal $result2 "{$streamid1 {item 1 value a}}"
        assert_equal $result2 [list [list $streamid1 {item 1 value a}]]
        # only one item: range with startid = endid
        set result3 [r stream.range mystream $streamid2 $streamid2]
        assert_equal $result3 "{$streamid2 {item 2 value b}}"
        assert_equal $result3 [list [list $streamid2 {item 2 value b}]]
    }

    test {Module stream iterator delete} {
        r del mystream
        set id1 [r xadd mystream * normal item]
        set id2 [r xadd mystream * selfdestruct yes]
        set id3 [r xadd mystream * another item]
        # stream.range deletes the "selfdestruct" item after returning it
        assert_equal \
            "{$id1 {normal item}} {$id2 {selfdestruct yes}} {$id3 {another item}}" \
            [r stream.range mystream - +]
        # now, the "selfdestruct" item is gone
        assert_equal \
            "{$id1 {normal item}} {$id3 {another item}}" \
            [r stream.range mystream - +]
    }

    test {Module stream trim by length} {
        r del mystream
        # exact maxlen
        r xadd mystream * item 1 value a
        r xadd mystream * item 2 value b
        r xadd mystream * item 3 value c
        assert_equal 3 [r xlen mystream]
        assert_equal 0 [r stream.trim mystream maxlen = 5]
        assert_equal 3 [r xlen mystream]
        assert_equal 2 [r stream.trim mystream maxlen = 1]
        assert_equal 1 [r xlen mystream]
        assert_equal 1 [r stream.trim mystream maxlen = 0]
        # check that there is no limit for exact maxlen
        r stream.addn mystream 20000 item x value y
        assert_equal 20000 [r stream.trim mystream maxlen = 0]
        # approx maxlen (100 items per node implies default limit 10K items)
        r stream.addn mystream 20000 item x value y
        assert_equal 20000 [r xlen mystream]
        assert_equal 10000 [r stream.trim mystream maxlen ~ 2]
        assert_equal 9900  [r stream.trim mystream maxlen ~ 2]
        assert_equal 0     [r stream.trim mystream maxlen ~ 2]
        assert_equal 100   [r xlen mystream]
        assert_equal 100   [r stream.trim mystream maxlen ~ 0]
        assert_equal 0     [r xlen mystream]
    }

    test {Module stream trim by ID} {
        r del mystream
        # exact minid
        r xadd mystream * item 1 value a
        r xadd mystream * item 2 value b
        set minid [r xadd mystream * item 3 value c]
        assert_equal 3 [r xlen mystream]
        assert_equal 0 [r stream.trim mystream minid = -]
        assert_equal 3 [r xlen mystream]
        assert_equal 2 [r stream.trim mystream minid = $minid]
        assert_equal 1 [r xlen mystream]
        assert_equal 1 [r stream.trim mystream minid = +]
        # check that there is no limit for exact minid
        r stream.addn mystream 20000 item x value y
        assert_equal 20000 [r stream.trim mystream minid = +]
        # approx minid (100 items per node implies default limit 10K items)
        r stream.addn mystream 19980 item x value y
        set minid [r xadd mystream * item x value y]
        r stream.addn mystream 19 item x value y
        assert_equal 20000 [r xlen mystream]
        assert_equal 10000 [r stream.trim mystream minid ~ $minid]
        assert_equal 9900  [r stream.trim mystream minid ~ $minid]
        assert_equal 0     [r stream.trim mystream minid ~ $minid]
        assert_equal 100   [r xlen mystream]
        assert_equal 100   [r stream.trim mystream minid ~ +]
        assert_equal 0     [r xlen mystream]
    }

    # Regression: the module stream API (RM_StreamAdd / RM_StreamDelete /
    # RM_StreamIteratorDelete / RM_StreamTrimBy*) must keep the keysizes entries
    # histogram in sync, exactly like the XADD/XDEL/XTRIM command handlers. With
    # DEBUG KEYSIZES-HIST-ASSERT enabled, the server validates the histogram
    # against the keyspace after every command and panics on any mismatch.
    test {Module stream API keeps the keysizes histogram consistent} {
        r DEBUG KEYSIZES-HIST-ASSERT 1
        r del mystream
        # RM_StreamAdd (single and bulk)
        r stream.add mystream item 1 value a
        set id [r stream.add mystream item 2 value b]
        r stream.addn mystream 50 field value
        # RM_StreamDelete
        r stream.delete mystream $id
        # RM_StreamIteratorDelete (stream.range deletes the "selfdestruct" entry)
        r xadd mystream * selfdestruct yes
        r stream.range mystream - +
        # RM_StreamTrimByLength then RM_StreamTrimByID (down to an empty stream)
        r stream.trim mystream maxlen = 5
        r stream.trim mystream minid = +
        assert_equal 0 [r xlen mystream]
        r DEBUG KEYSIZES-HIST-ASSERT 0
    } {OK} {needs:debug}

    # The module stream API must move the INFO streams max-entries-behind row
    # like XADD, XDEL and XTRIM do. The group below has read nothing, so the
    # stream's sample equals its length and every call shows in the row. A row
    # prints a bin by its lower bound: lengths 4 to 7 read as "4". The
    # validator armed at the top of this file also checks the row after each
    # command.
    test {Module stream API keeps stream_distrib_streams_max_entries_behind in sync} {
        # The row of whichever db the test client is on, e.g. "4=1".
        proc module_stream_entries_behind_row {} {
            regexp {db\d+_stream_distrib_streams_max_entries_behind:(\S+)} [r info streams] -> row
            return $row
        }
        r del mystream
        # RM_StreamAdd, the fast path below the next bin and across it.
        r stream.add mystream item 1 value a
        r xgroup create mystream g 0 entriesread 0
        assert_equal "1=1" [module_stream_entries_behind_row]
        set id [r stream.add mystream item 2 value b]
        assert_equal "2=1" [module_stream_entries_behind_row]
        r stream.addn mystream 6 item x value y
        assert_equal "8=1" [module_stream_entries_behind_row]
        # RM_StreamDelete: 7 entries left.
        r stream.delete mystream $id
        assert_equal "4=1" [module_stream_entries_behind_row]
        # RM_StreamIteratorDelete: stream.range deletes the "selfdestruct"
        # entry, taking the stream from 8 entries back to 7.
        r xadd mystream * selfdestruct yes
        assert_equal "8=1" [module_stream_entries_behind_row]
        r stream.range mystream - +
        assert_equal "4=1" [module_stream_entries_behind_row]
        # RM_StreamTrimByLength: 3 entries left.
        r stream.trim mystream maxlen = 3
        assert_equal "2=1" [module_stream_entries_behind_row]
        # RM_StreamTrimByID: the stream is empty, so nothing is left to read.
        r stream.trim mystream minid = +
        assert_equal "0=1" [module_stream_entries_behind_row]
    } {} {needs:debug}

    test "Unload the module - stream" {
        assert_equal {OK} [r module unload stream]
    }
}
