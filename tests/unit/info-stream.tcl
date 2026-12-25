################################################################################
# Test the "INFO streams" section.
#
# The section reports per-database, base-2 logarithmic histograms of stream
# properties, identical in form to the "INFO keysizes" section. One sample per
# stream, or per consumer group, per metric:
#   - stream_distrib_streams_cgroups: one sample per STREAM, its consumer-group
#     count. A stream is a sample from birth: with no groups it counts in bin 0.
#   - stream_distrib_cgroups_pel: the group's pending-entry-list (PEL) size.
#   - stream_distrib_cgroups_consumers: the group's consumer count.
#   - stream_distrib_streams_max_entries_behind: one sample per STREAM that
#     has a group whose position is known: for the group furthest behind,
#     entries_added minus the group's entries_read, capped at the stream
#     length. A group created without ENTRIESREAD, at 0, $ or an explicit id,
#     has an unknown position and is not counted until a read pins its counter
#     down (reading the first entry of a tombstone-free stream, or reaching
#     its last entry).
# Collection is gated on the stream-stats directive and reconstructed exactly
# from RDB / replication.
################################################################################

# Map a value to its histogram bin label, matching the C binning (largest power
# of two <= value; 0 -> "0"; >=1024 rendered with K/M/... suffix).
proc hist_label {v} {
    if {$v == 0} { return 0 }
    set power 1
    while { ($power * 2) <= $v } { set power [expr {$power * 2}] }
    if {$power >= 1048576} { return "[expr {$power / 1048576}]M" }
    if {$power >= 1024}    { return "[expr {$power / 1024}]K" }
    return $power
}

# Whole "INFO streams" section, header and whitespace stripped (used to assert
# the section is entirely empty).
proc get_info_stream_stripped {server} {
    return [string map {
        "# Streams" ""
        " " "" "\n" "" "\r" ""
    } [$server info streams]]
}

# Only the "INFO streams" lines for a given metric field (e.g.
# stream_distrib_cgroups_pel), concatenated and whitespace-stripped -- so a per-metric
# assertion isn't disturbed by the other metrics' lines.
proc get_info_stream_field {server field} {
    set out ""
    foreach line [split [$server info streams] "\n"] {
        set line [string trim $line "\r"]
        if {[string match "db*_$field:*" $line]} { append out $line }
    }
    return $out
}

# Reconstruct a metric's expected histogram for 'dbid' directly from the
# keyspace (the INFO-independent cross-check). Per-group metrics: for every
# stream, read the given XINFO GROUPS field per group and bin it; a nil field
# contributes no sample, matching the live histogram. 'pending' is never nil,
# so that branch is unused today; it keeps the helper usable for a metric
# XINFO can report as NULL. The two per-stream metrics are rebuilt from their
# definitions instead: 'groups' bins the group count of XINFO STREAM, and
# 'max_entries_behind' bins, over the stream's groups of known position,
# min(entries-added - smallest entries-read, length), from XINFO STREAM and
# the raw entries-read of XINFO GROUPS; a stream with no such group has no
# sample. XINFO's own lag field is never used: it estimates a lag for a group
# of unknown position, which the row does not count.
# Returns the same canonical form as get_info_stream_field.
proc eval_stream_histogram {server dbid metric xinfo_field} {
    $server select $dbid
    array set bin_counts {}
    foreach key [$server keys *] {
        if {[$server type $key] ne "stream"} continue
        if {$xinfo_field eq "groups"} {
            # A per-stream metric: one sample per stream, from XINFO STREAM.
            incr bin_counts([hist_label [dict get [$server xinfo stream $key] groups]])
            continue
        }
        if {$xinfo_field eq "max_entries_behind"} {
            set min_read {}
            foreach g [$server xinfo groups $key] {
                array set gi $g
                set er $gi(entries-read)
                if {$er ne {} && ($min_read eq {} || $er < $min_read)} { set min_read $er }
                unset gi
            }
            if {$min_read eq {}} continue
            set info [$server xinfo stream $key]
            set added [dict get $info entries-added]
            set behind [expr {$added > $min_read ? $added - $min_read : 0}]
            set len [dict get $info length]
            if {$behind > $len} { set behind $len }
            incr bin_counts([hist_label $behind])
            continue
        }
        foreach g [$server xinfo groups $key] {
            array set gi $g
            set v $gi($xinfo_field)
            if {$v ne {}} { incr bin_counts([hist_label $v]) }
            unset gi
        }
    }
    if {![array size bin_counts]} { return "" }

    # Sort bins by their numeric power (decode K/M suffixes back to a number).
    set pairs {}
    foreach label [array names bin_counts] {
        set power $label
        if {[string match "*K" $label]} { set power [expr {[string trimright $label K] * 1024}] }
        if {[string match "*M" $label]} { set power [expr {[string trimright $label M] * 1048576}] }
        lappend pairs [list $power "$label=$bin_counts($label)"]
    }
    set out {}
    foreach p [lsort -integer -index 0 $pairs] { lappend out [lindex $p 1] }
    return "db${dbid}_$metric:[join $out ,]"
}

# The max-entries-behind row for the single stream 'key' in 'dbid' when only
# the groups in the dict 'touched' are members, as after a lazy enable: the
# sample of the one furthest behind among them, or "" if none has a known
# position. Binned like eval_stream_histogram, from the same XINFO fields.
proc expected_entries_behind_row {server dbid key touched} {
    set info [$server xinfo stream $key]
    set added [dict get $info entries-added]
    set len [dict get $info length]
    set worst -1
    foreach g [$server xinfo groups $key] {
        array set gi $g
        if {[dict exists $touched $gi(name)] && $gi(entries-read) ne {}} {
            set behind [expr {$added > $gi(entries-read) ? $added - $gi(entries-read) : 0}]
            if {$behind > $len} { set behind $len }
            if {$behind > $worst} { set worst $behind }
        }
        unset gi
    }
    if {$worst < 0} { return "" }
    return "db${dbid}_stream_distrib_streams_max_entries_behind:[hist_label $worst]=1"
}

# Checks at full membership: the row equals the keyspace reconstruction and
# the validator, armed for one command, accepts the heap. The validator stays
# off otherwise: it requires full membership, and CONFIG SET stream-stats yes
# rebuilds eagerly while it is armed. Leaves the client on db 0.
proc check_entries_behind_full {server dbid} {
    assert_equal [eval_stream_histogram $server $dbid stream_distrib_streams_max_entries_behind max_entries_behind] \
                 [get_info_stream_field $server stream_distrib_streams_max_entries_behind]
    $server debug stream-stats-assert 1
    $server dbsize ;# runs the validator on 'dbid', still selected
    $server debug stream-stats-assert 0
    $server select 0
}

# Start a new generation of the rows in every db. An enable does that only
# if a sample changed while stats were off. Creating and deleting a stream
# is such a change: a stream counts in the groups-per-stream row from birth.
proc new_stream_stats_generation {server} {
    $server config set stream-stats no
    $server xadd tick * f v
    $server del tick
    $server config set stream-stats yes
}

# Resolve the expected string for metric 'field': the sentinel "__EVAL__ <dbid>"
# reconstructs from the keyspace via XINFO 'xinfo_field'; otherwise the literal,
# with the given short 'placeholder' expanded to the field name.
proc stream_metric_expand {server exp field placeholder xinfo_field} {
    if {[regexp {^__EVAL__\s+(\d+)$} $exp -> dbid]} {
        return [eval_stream_histogram $server $dbid $field $xinfo_field]
    }
    return [string map [list $placeholder $field " " "" "\n" "" "\r" ""] $exp]
}

# Run 'cmd', then assert that metric 'field's INFO stream lines equal 'exp'. In
# replicaMode the assertion is repeated on the replica after it catches up.
proc verify_stream_metric {cmd exp field placeholder xinfo_field waitCond} {
    global replicaMode
    uplevel 1 $cmd

    if {$replicaMode eq 1} {
        set server [srv -1 client]
        set replica [srv 0 client]
    } else {
        set server [srv 0 client]
    }

    set retries [expr {$waitCond ? 50 : 1}]

    wait_for_condition 50 $retries {
        [stream_metric_expand $server $exp $field $placeholder $xinfo_field] eq [get_info_stream_field $server $field]
    } else {
        fail "Expected: `[stream_metric_expand $server $exp $field $placeholder $xinfo_field]` Actual: `[get_info_stream_field $server $field]`. After: $cmd"
    }

    if {$replicaMode eq 1} {
        wait_for_condition 50 50 {
            [stream_metric_expand $server $exp $field $placeholder $xinfo_field] eq [get_info_stream_field $replica $field]
        } else {
            fail "Replica mismatch. Expected: `[stream_metric_expand $server $exp $field $placeholder $xinfo_field]` Actual: `[get_info_stream_field $replica $field]`. After: $cmd"
        }
    }
}

# stream_distrib_cgroups_pel: placeholder "PEL", cross-checked against XINFO 'pending'.
proc verify_pel {cmd exp {waitCond 0}} {
    uplevel 1 [list verify_stream_metric $cmd $exp stream_distrib_cgroups_pel PEL pending $waitCond]
}

# stream_distrib_cgroups_consumers: placeholder "CONS", cross-checked against
# XINFO 'consumers'.
proc verify_consumers {cmd exp {waitCond 0}} {
    uplevel 1 [list verify_stream_metric $cmd $exp stream_distrib_cgroups_consumers CONS consumers $waitCond]
}

# stream_distrib_streams_cgroups: placeholder "SC"; one sample per stream,
# cross-checked against the 'groups' field of XINFO STREAM.
proc verify_streams_cgroups {cmd exp {waitCond 0}} {
    uplevel 1 [list verify_stream_metric $cmd $exp stream_distrib_streams_cgroups SC groups $waitCond]
}

# stream_distrib_streams_max_entries_behind: placeholder "BEHIND"; one sample
# per stream, for the group furthest behind among its groups of known
# position. Cross-checked against a reconstruction from XINFO STREAM
# entries-added / length and XINFO GROUPS entries-read (see
# eval_stream_histogram), never against XINFO's lag field.
proc verify_streams_max_entries_behind {cmd exp {waitCond 0}} {
    uplevel 1 [list verify_stream_metric $cmd $exp stream_distrib_streams_max_entries_behind BEHIND max_entries_behind $waitCond]
}

# Sum of all bin counts on one INFO histogram line ("" -> 0).
proc hist_total {line} {
    set total 0
    foreach part [split [lindex [split $line ":"] 1] ","] {
        if {$part ne ""} { incr total [lindex [split $part "="] 1] }
    }
    return $total
}

# Number of stream keys in the selected db.
proc count_stream_keys {server} {
    set n 0
    foreach key [$server keys *] { if {[$server type $key] eq "stream"} { incr n } }
    return $n
}

# Seed a stream with 'n' entries 1-1..n-1.
proc seed_stream {server key n} {
    for {set i 1} {$i <= $n} {incr i} { $server xadd $key $i-1 f v }
}

# The value of 'field' that XINFO GROUPS reports for 'group' of stream 'key'.
proc xinfo_group_field {server key group field} {
    foreach g [$server xinfo groups $key] {
        if {[dict get $g name] eq $group} { return [dict get $g $field] }
    }
    error "stream $key has no group $group"
}

proc test_all_stream_stats { {replMode 0} } {
    global replicaMode
    set replicaMode $replMode
    if {$replicaMode eq 1} {
        set server [srv -1 client]
        set suffix "(replica)"
    } else {
        set server [srv 0 client]
        set suffix ""
    }

    test "STREAM-STATS - PEL bin boundaries 1,2,4,8,... $suffix" {
        # Read exactly n entries into a fresh group -> PEL = n, which must land
        # in the bin for the largest power of two <= n.
        foreach n {1 2 3 4 7 8 15 16 300 512} {
            verify_pel {$server FLUSHALL} {}
            seed_stream $server st $n
            $server xgroup create st g 0
            verify_pel {$server xreadgroup group g c count $n streams st >} "db0_PEL:[hist_label $n]=1"
        }
    }

    test "STREAM-STATS - empty group counts in bin 0 $suffix" {
        verify_pel {$server FLUSHALL} {}
        verify_pel {$server xgroup create st g0 0 mkstream} {db0_PEL:0=1}
    }

    test "STREAM-STATS - XREADGROUP grows, XACK shrinks $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g 0
        verify_pel {} {db0_PEL:0=1}
        verify_pel {$server xreadgroup group g c count 4 streams st >} {db0_PEL:4=1}
        verify_pel {$server xack st g 1-1} {db0_PEL:2=1}
        verify_pel {$server xack st g 2-1 3-1} {db0_PEL:1=1}
        verify_pel {$server xack st g 4-1} {db0_PEL:0=1}
    }

    test "STREAM-STATS - XACKDEL shrinks PEL $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g 0
        $server xreadgroup group g c count 4 streams st >
        verify_pel {} {db0_PEL:4=1}
        verify_pel {$server xackdel st g ids 2 1-1 2-1} {db0_PEL:2=1}
    }

    test "STREAM-STATS - XNACK FORCE grows PEL $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 4
        verify_pel {$server xgroup create st g 0} {db0_PEL:0=1}
        # FORCE creates unowned PEL entries for existing stream IDs.
        verify_pel {$server xnack st g SILENT IDS 3 1-1 2-1 3-1 FORCE} {db0_PEL:2=1}
    }

    test "STREAM-STATS - XCLAIM FORCE grows, claim of deleted shrinks $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g 0
        # XCLAIM FORCE creates PEL entries for the four (existing) IDs -> PEL=4.
        # Bin boundaries are chosen so the later purge crosses one (4 -> "4",
        # 3 -> "2"), otherwise the shrink would be invisible at this granularity.
        verify_pel {$server xclaim st g c 0 1-1 2-1 3-1 4-1 FORCE} {db0_PEL:4=1}
        # XDEL removes the stream entry but leaves its PEL reference dangling;
        # XDEL does not touch the PEL, so the histogram must stay at 4.
        verify_pel {$server xdel st 1-1} {db0_PEL:4=1}
        # Re-claiming the now-dangling ID purges it from the PEL -> PEL=3, which
        # crosses a bin boundary (4 -> "2"), so the purge is observable.
        verify_pel {$server xclaim st g c2 0 1-1 2-1 3-1 4-1 FORCE} {db0_PEL:2=1}
    }

    test "STREAM-STATS - XAUTOCLAIM purges deleted PEL entries $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g 0
        verify_pel {$server xreadgroup group g c count 4 streams st >} {db0_PEL:4=1}
        # XDEL leaves the deleted entries' PEL references dangling; it does not
        # touch the PEL, so the histogram must stay at 4.
        verify_pel {$server xdel st 1-1 2-1} {db0_PEL:4=1}
        # XAUTOCLAIM purges the two now-dangling refs -> PEL=2, crossing a bin
        # boundary (4 -> "2"), so the shrink is observable.
        verify_pel {$server xautoclaim st g c2 0 0} {db0_PEL:2=1}
    }

    test "STREAM-STATS - XGROUP DELCONSUMER removes its PEL entries $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g 0
        $server xreadgroup group g c1 count 3 streams st >
        $server xreadgroup group g c2 count 1 streams st >
        verify_pel {} {db0_PEL:4=1}
        verify_pel {$server xgroup delconsumer st g c1} {db0_PEL:1=1}
    }

    test "STREAM-STATS - XGROUP DESTROY removes the sample $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g1 0
        $server xgroup create st g2 0
        verify_pel {$server xreadgroup group g1 c count 4 streams st >} {db0_PEL:0=1,4=1}
        verify_pel {$server xgroup destroy st g1} {db0_PEL:0=1}
        verify_pel {$server xgroup destroy st g2} {}
    }

    test "STREAM-STATS - XDELEX DELREF purges across groups $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g1 0
        $server xgroup create st g2 0
        $server xreadgroup group g1 c count 4 streams st >
        $server xreadgroup group g2 c count 4 streams st >
        verify_pel {} {db0_PEL:4=2}
        # DELREF removes the entry's PEL references from every group at once.
        verify_pel {$server xdelex st DELREF IDS 2 1-1 2-1} {db0_PEL:2=2}
    }

    test "STREAM-STATS - XADD/XTRIM DELREF purges across groups $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server st 8
        $server xgroup create st g1 0
        $server xgroup create st g2 0
        $server xreadgroup group g1 c count 8 streams st >
        $server xreadgroup group g2 c count 8 streams st >
        verify_pel {} {db0_PEL:8=2}
        # Trim with DELREF prunes the trimmed entries' PEL refs in both groups.
        verify_pel {$server xtrim st DELREF maxlen 4} {db0_PEL:4=2}
    }

    test "STREAM-STATS - consumers bin boundaries 1,2,4,8,... $suffix" {
        # XGROUP CREATECONSUMER adds exactly one consumer per call, so n calls
        # put the group in the bin for the largest power of two <= n.
        foreach n {1 2 3 4 7 8 15 16} {
            verify_consumers {$server FLUSHALL} {}
            $server xgroup create st g 0 mkstream
            for {set i 1} {$i < $n} {incr i} { $server xgroup createconsumer st g c$i }
            verify_consumers {$server xgroup createconsumer st g c$n} "db0_CONS:[hist_label $n]=1"
        }
    }

    test "STREAM-STATS - a new group has no consumers (bin 0) $suffix" {
        verify_consumers {$server FLUSHALL} {}
        verify_consumers {$server xgroup create st g 0 mkstream} {db0_CONS:0=1}
    }

    test "STREAM-STATS - XREADGROUP creates a consumer only on first sight $suffix" {
        verify_consumers {$server FLUSHALL} {}
        seed_stream $server st 4
        verify_consumers {$server xgroup create st g 0} {db0_CONS:0=1}
        # A first read under a new name creates the consumer: 0 -> 1.
        verify_consumers {$server xreadgroup group g alice count 1 streams st >} {db0_CONS:1=1}
        # The same name again does not; the count stays at 1.
        verify_consumers {$server xreadgroup group g alice count 1 streams st >} {db0_CONS:1=1}
        # A different name does: 1 -> 2.
        verify_consumers {$server xreadgroup group g bob count 1 streams st >} {db0_CONS:2=1}
    }

    test "STREAM-STATS - XGROUP CREATECONSUMER / DELCONSUMER move the sample $suffix" {
        verify_consumers {$server FLUSHALL} {}
        $server xgroup create st g 0 mkstream
        verify_consumers {$server xgroup createconsumer st g c1} {db0_CONS:1=1}
        verify_consumers {$server xgroup createconsumer st g c2} {db0_CONS:2=1}
        # Re-creating an existing consumer is a no-op (replies 0) and must not move it.
        verify_consumers {$server xgroup createconsumer st g c2} {db0_CONS:2=1}
        verify_consumers {$server xgroup delconsumer st g c1} {db0_CONS:1=1}
        verify_consumers {$server xgroup delconsumer st g c2} {db0_CONS:0=1}
    }

    test "STREAM-STATS - XCLAIM and XAUTOCLAIM create the claiming consumer $suffix" {
        verify_consumers {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g 0
        $server xreadgroup group g alice count 4 streams st >
        verify_consumers {} {db0_CONS:1=1}
        # A previously unseen claimer is created: 1 -> 2 crosses into "2".
        verify_consumers {$server xclaim st g bob 0 1-1} {db0_CONS:2=1}
        # Claiming under an existing name creates nothing.
        verify_consumers {$server xclaim st g bob 0 2-1} {db0_CONS:2=1}
        # Park a third consumer so the next creation crosses a bin boundary (3 -> 4).
        $server xgroup createconsumer st g carol
        verify_consumers {$server xautoclaim st g dave 0 0 count 1} {db0_CONS:4=1}
    }

    test "STREAM-STATS - XGROUP DESTROY removes the consumers sample $suffix" {
        verify_consumers {$server FLUSHALL} {}
        $server xgroup create st g1 0 mkstream
        $server xgroup create st g2 0
        verify_consumers {$server xgroup createconsumer st g1 c1} {db0_CONS:0=1,1=1}
        verify_consumers {$server xgroup destroy st g1} {db0_CONS:0=1}
        verify_consumers {$server xgroup destroy st g2} {}
    }

    test "STREAM-STATS - XACK does not touch the consumer count $suffix" {
        verify_consumers {$server FLUSHALL} {}
        seed_stream $server st 4
        $server xgroup create st g 0
        verify_consumers {$server xreadgroup group g c count 4 streams st >} {db0_CONS:1=1}
        verify_pel {$server xack st g 1-1 2-1} {db0_PEL:2=1}
        verify_consumers {} {db0_CONS:1=1}
    }

    test "STREAM-STATS - streams_cgroups bin boundaries 1,2,4,8,... $suffix" {
        foreach n {1 2 3 4 7 8 15 16} {
            verify_streams_cgroups {$server FLUSHALL} {}
            seed_stream $server st 1
            for {set i 1} {$i < $n} {incr i} { $server xgroup create st g$i 0 }
            verify_streams_cgroups {$server xgroup create st g$n 0} "db0_SC:[hist_label $n]=1"
        }
    }

    test "STREAM-STATS - a stream is a sample from birth; no groups is bin 0 $suffix" {
        verify_streams_cgroups {$server FLUSHALL} {}
        # The XADD that creates the key enters the stream with 0 groups...
        verify_streams_cgroups {$server xadd st 1-1 f v} {db0_SC:0=1}
        # ...further XADDs change nothing...
        verify_streams_cgroups {$server xadd st 2-1 f v} {db0_SC:0=1}
        # ...groups move it up...
        verify_streams_cgroups {$server xgroup create st g1 0} {db0_SC:1=1}
        verify_streams_cgroups {$server xgroup create st g2 0} {db0_SC:2=1}
        # ...destroying them walks it back down to bin 0, not out of the row...
        verify_streams_cgroups {$server xgroup destroy st g1} {db0_SC:1=1}
        verify_streams_cgroups {$server xgroup destroy st g2} {db0_SC:0=1}
        # ...and only deleting the key removes the sample.
        verify_streams_cgroups {$server del st} {}
    }

    test "STREAM-STATS - XGROUP CREATE MKSTREAM births the stream with one group $suffix" {
        verify_streams_cgroups {$server FLUSHALL} {}
        verify_streams_cgroups {$server xgroup create st g 0 mkstream} {db0_SC:1=1}
        # A duplicate group is rejected (BUSYGROUP) and must not move the sample.
        catch {$server xgroup create st g 0}
        verify_streams_cgroups {} {db0_SC:1=1}
    }

    test "STREAM-STATS - streams with and without groups side by side $suffix" {
        verify_streams_cgroups {$server FLUSHALL} {}
        seed_stream $server a 1
        seed_stream $server b 1
        seed_stream $server c 1
        $server xgroup create c g1 0
        $server xgroup create c g2 0
        verify_streams_cgroups {$server xgroup create c g3 0} {db0_SC:0=2,2=1}
        # Every stream is exactly one sample, so the row totals the stream keys.
        assert_equal 3 [hist_total [get_info_stream_field $server stream_distrib_streams_cgroups]]
    }

    test "STREAM-STATS - group-level traffic leaves the stream sample alone $suffix" {
        verify_streams_cgroups {$server FLUSHALL} {}
        seed_stream $server st 4
        verify_streams_cgroups {$server xgroup create st g 0} {db0_SC:1=1}
        $server xreadgroup group g c count 4 streams st >
        $server xack st g 1-1
        $server xgroup createconsumer st g c2
        $server xclaim st g c3 0 2-1
        verify_streams_cgroups {$server xgroup delconsumer st g c2} {db0_SC:1=1}
    }

    test "STREAM-STATS - multiple streams and databases $suffix" {
        verify_pel {$server FLUSHALL} {}
        seed_stream $server sa 2
        seed_stream $server sb 4
        $server xgroup create sa g 0
        $server xgroup create sb g 0
        $server xreadgroup group g c count 2 streams sa >
        $server xreadgroup group g c count 4 streams sb >
        verify_pel {} {db0_PEL:2=1,4=1}
        $server select 5
        seed_stream $server sc 8
        $server xgroup create sc g 0
        $server xreadgroup group g c count 8 streams sc >
        verify_pel {} {db0_PEL:2=1,4=1 db5_PEL:8=1}
        verify_consumers {} {db0_CONS:1=2 db5_CONS:1=1}
        verify_streams_cgroups {} {db0_SC:1=2 db5_SC:1=1}
        $server select 0
    }

    test "STREAM-STATS - streams_max_entries_behind: XADD grows the sample across bins 1,2,4,8 $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 1
        # A group created at 0 has an unknown position: no sample yet...
        verify_streams_max_entries_behind {$server xgroup create st g 0} {}
        # ...its first read pins the position (entries_read 1), 0 behind.
        verify_streams_max_entries_behind {$server xreadgroup group g c count 1 streams st >} {db0_BEHIND:0=1}
        # Every XADD now puts the group one more entry behind; the sample
        # moves at 1, 2, 4, 8.
        for {set i 2} {$i <= 9} {incr i} {
            verify_streams_max_entries_behind {$server xadd st $i-1 f v} "db0_BEHIND:[hist_label [expr {$i - 1}]]=1"
        }
    }

    test "STREAM-STATS - streams_max_entries_behind: the group furthest behind sets the sample, reads lower it $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 8
        $server xgroup create st g1 0
        $server xgroup create st g2 0
        # g1 catches up: 0 behind. g2 is still unknown, so it does not count.
        verify_streams_max_entries_behind {$server xreadgroup group g1 c count 8 streams st >} {db0_BEHIND:0=1}
        # g2 reads 2 of 8: it is 6 behind, now the furthest in the stream.
        verify_streams_max_entries_behind {$server xreadgroup group g2 c count 2 streams st >} {db0_BEHIND:4=1}
        verify_streams_max_entries_behind {$server xreadgroup group g2 c count 4 streams st >} {db0_BEHIND:2=1}
        verify_streams_max_entries_behind {$server xreadgroup group g2 c count 2 streams st >} {db0_BEHIND:0=1}
    }

    test "STREAM-STATS - streams_max_entries_behind: XGROUP DESTROY of the group furthest behind re-elects $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 8
        $server xgroup create st g1 0
        $server xgroup create st g2 0
        $server xgroup create st g3 0
        $server xreadgroup group g1 c count 8 streams st >   ;# 0 behind
        $server xreadgroup group g2 c count 1 streams st >   ;# 7 behind
        verify_streams_max_entries_behind {$server xreadgroup group g3 c count 6 streams st >} {db0_BEHIND:4=1}   ;# 2 behind
        verify_streams_max_entries_behind {$server xgroup destroy st g2} {db0_BEHIND:2=1}
        verify_streams_max_entries_behind {$server xgroup destroy st g3} {db0_BEHIND:0=1}
        # Without groups a stream has nothing to report: no sample, not bin 0.
        verify_streams_max_entries_behind {$server xgroup destroy st g1} {}
    }

    test "STREAM-STATS - streams_max_entries_behind: trims and deletes cap the sample at the length $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 8
        $server xgroup create st g 0
        verify_streams_max_entries_behind {$server xreadgroup group g c count 1 streams st >} {db0_BEHIND:4=1}   ;# 7 behind
        # The group is 7 behind, but only 2 entries are left to deliver.
        verify_streams_max_entries_behind {$server xtrim st maxlen 2} {db0_BEHIND:2=1}
        verify_streams_max_entries_behind {$server xdel st 7-1 8-1} {db0_BEHIND:0=1}
        verify_streams_max_entries_behind {$server xadd st 9-1 f v} {db0_BEHIND:1=1}
    }

    test "STREAM-STATS - streams_max_entries_behind: a group with an unknown position is not counted $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 8
        # Created at an explicit id without ENTRIESREAD: unknown, no sample.
        verify_streams_max_entries_behind {$server xgroup create st g 4-1} {}
        # A read that stops short of the last entry cannot pin the counter...
        verify_streams_max_entries_behind {$server xreadgroup group g c count 1 streams st >} {}
        # ...reaching the last entry does: entries_read 8, 0 behind.
        verify_streams_max_entries_behind {$server xreadgroup group g c count 3 streams st >} {db0_BEHIND:0=1}
        # A group created at $ is unknown too, so it does not count...
        verify_streams_max_entries_behind {$server xgroup create st g2 $} {db0_BEHIND:0=1}
        verify_streams_max_entries_behind {$server xadd st 9-1 f v} {db0_BEHIND:1=1}
        # ...until it reads to the tip; then g, one behind, is the worst.
        verify_streams_max_entries_behind {$server xreadgroup group g2 c count 1 streams st >} {db0_BEHIND:1=1}
        verify_streams_max_entries_behind {$server xreadgroup group g c count 1 streams st >} {db0_BEHIND:0=1}
    }

    test "STREAM-STATS - streams_max_entries_behind: XSETID ENTRIESADDED moves the sample and clamps the groups $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 8
        $server xgroup create st g1 0
        $server xgroup create st g2 0
        verify_streams_max_entries_behind {$server xreadgroup group g1 c count 8 streams st >} {db0_BEHIND:0=1}
        verify_streams_max_entries_behind {$server xreadgroup group g2 c count 4 streams st >} {db0_BEHIND:4=1}
        # Two entries left: the cap by length brings g2 from 4 behind down to
        # 2.
        verify_streams_max_entries_behind {$server xtrim st maxlen 2} {db0_BEHIND:2=1}
        # Lowering entries_added to 3, below both read counts (8 and 4), clamps
        # them to 3: 0 behind for both, with no group command involved.
        verify_streams_max_entries_behind {$server xsetid st 8-1 entriesadded 3} {db0_BEHIND:0=1}
        # Raising it moves the sample up again, capped by the two entries.
        verify_streams_max_entries_behind {$server xsetid st 8-1 entriesadded 10} {db0_BEHIND:2=1}
        # g1 moves ahead to 1 behind; g2 has read 3 of 10, 7 behind capped to
        # the two entries, and stays the furthest behind: the row holds.
        verify_streams_max_entries_behind {$server xgroup setid st g1 8-1 entriesread 9} {db0_BEHIND:2=1}
        # A partial clamp: only g1 has read more than 4 and is clamped to it
        # (0 behind); g2 is untouched and shrinks to 1 behind with
        # entries_added.
        verify_streams_max_entries_behind {$server xsetid st 8-1 entriesadded 4} {db0_BEHIND:1=1}
        # Both back at the cap of 2.
        verify_streams_max_entries_behind {$server xsetid st 8-1 entriesadded 10} {db0_BEHIND:2=1}
        # Destroying g1, which is not the furthest behind, leaves the sample
        # in place.
        verify_streams_max_entries_behind {$server xgroup destroy st g1} {db0_BEHIND:2=1}
        # Lowering without a clamp: g2 has read 3, below 4; only how far it is
        # behind moves.
        verify_streams_max_entries_behind {$server xsetid st 8-1 entriesadded 4} {db0_BEHIND:1=1}
    }

    # redis.conf lists three ways in which the sample differs from the lag of
    # XINFO GROUPS. The next three tests pin them in that order, with the two
    # values side by side. They are the only tests that read XINFO's lag
    # field.
    test "STREAM-STATS - streams_max_entries_behind: an unread entry deleted by ID still counts, where XINFO GROUPS reports a nil lag $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 10
        $server xgroup create st g 0
        # The group has read 2 of 10 entries: the sample and the lag are both 8.
        verify_streams_max_entries_behind {$server xreadgroup group g c count 2 streams st >} {db0_BEHIND:8=1}
        assert_equal 8 [xinfo_group_field $server st g lag]
        # An entry that the group has not read is deleted by ID. XINFO GROUPS
        # now reports a nil lag. The sample still counts the deleted entry...
        verify_streams_max_entries_behind {$server xdel st 9-1} {db0_BEHIND:8=1}
        assert_equal {} [xinfo_group_field $server st g lag]
        # ...so it is an upper bound: the sample is 8, and the group has 7
        # entries left to read. They take its pending entries from 2 to 9.
        verify_streams_max_entries_behind {$server xreadgroup group g c count 100 streams st >} {db0_BEHIND:0=1}
        assert_equal 9 [xinfo_group_field $server st g pending]
    }

    test "STREAM-STATS - streams_max_entries_behind: the sample can be 0 while a group with a nil entries-read has entries left to read $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 8
        # g1 is created at 0 and reads nothing. Its entries-read is nil, so it
        # is not counted, while XINFO GROUPS works its lag out: all 8 entries.
        verify_streams_max_entries_behind {$server xgroup create st g1 0} {}
        assert_equal {} [xinfo_group_field $server st g1 entries-read]
        assert_equal 8 [xinfo_group_field $server st g1 lag]
        # g2 reads everything. It is the only group with a known entries-read,
        # so the sample is its 0, and g1 is still 8 entries behind.
        $server xgroup create st g2 0
        verify_streams_max_entries_behind {$server xreadgroup group g2 c count 8 streams st >} {db0_BEHIND:0=1}
        assert_equal 8 [xinfo_group_field $server st g1 lag]
    }

    # The example that redis.conf gives: the sample stays entries-added minus
    # entries-read, capped at the length, while XINFO GROUPS reports the
    # difference uncapped.
    test "STREAM-STATS - streams_max_entries_behind: a counter set by a client makes the sample differ from the XINFO GROUPS lag $suffix" {
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        seed_stream $server st 8
        $server xgroup create st g 0
        # The group has read all 8 entries: the sample and the lag are both 0.
        verify_streams_max_entries_behind {$server xreadgroup group g c count 8 streams st >} {db0_BEHIND:0=1}
        assert_equal 0 [xinfo_group_field $server st g lag]
        # entries-added set to 100 on the stream of 8 entries: XINFO GROUPS
        # reports 100 - 8, and the sample is the length.
        verify_streams_max_entries_behind {$server xsetid st 8-1 entriesadded 100} {db0_BEHIND:8=1}
        assert_equal 92 [xinfo_group_field $server st g lag]
    }

    # XADD stops incrementing entries_added at 2^63-1, a value only XSETID
    # sets. The stream still grows there, and so does a sample that
    # is capped at the length, while entries_added stands still. The second
    # start value is one below, so that an XADD is what reaches the stop.
    test "STREAM-STATS - streams_max_entries_behind: XADD moves the sample when entries_added has stopped counting $suffix" {
        foreach added {9223372036854775807 9223372036854775806} {
            verify_streams_max_entries_behind {$server FLUSHALL} {}
            seed_stream $server st 2
            $server xsetid st 2-1 entriesadded $added
            # The group has read 0 entries, so it is behind by the length: 2.
            verify_streams_max_entries_behind {$server xgroup create st g 0 entriesread 0} {db0_BEHIND:2=1}
            # Every XADD adds one to the length and so to the sample: it
            # moves to bin 4 at 4 entries and to bin 8 at 8.
            for {set i 3} {$i <= 9} {incr i} {
                verify_streams_max_entries_behind {$server xadd st $i-1 f v} "db0_BEHIND:[hist_label $i]=1"
            }
            assert_equal 9223372036854775807 [dict get [$server xinfo stream st] entries-added]
        }
    }

    test "STREAM-STATS - randomized sequence matches keyspace cross-check $suffix" {
        verify_pel {$server FLUSHALL} {}
        for {set s 0} {$s < 6} {incr s} {
            seed_stream $server strm$s [expr {int(rand()*30)+1}]
            $server xgroup create strm$s g0 0
            $server xgroup create strm$s g1 0
            catch {$server xreadgroup group g0 c count [expr {int(rand()*20)}] streams strm$s >}
            catch {$server xreadgroup group g1 c count [expr {int(rand()*20)}] streams strm$s >}
            catch {$server xack strm$s g0 [expr {int(rand()*10)+1}]-1}
            # Trims and deletes must leave the PEL alone -- they only leave
            # dangling references behind -- so they check the histogram stays put.
            catch {$server xtrim strm$s maxlen [expr {int(rand()*10)}]}
            catch {$server xdel strm$s [expr {int(rand()*15)+1}]-1}
        }
        # All four metrics must match an independent reconstruction from XINFO
        # (GROUPS pending / consumers / entries-read, STREAM groups /
        # entries-added / length) -- across trims/deletes/reads/acks.
        verify_pel {} {__EVAL__ 0}
        verify_consumers {} {__EVAL__ 0}
        verify_streams_cgroups {} {__EVAL__ 0}
        verify_streams_max_entries_behind {} {__EVAL__ 0}
    }

    test "STREAM-STATS - streams_max_entries_behind: 520 groups under random operations $suffix" {
        # One stream with about 520 groups: a heap of ten levels whose count
        # drifts across 512, so sifts, removals and inserts meet both a full
        # tree and a partial bottom level. The stream is short, so positions
        # collide and equal keys stop sifts early. The armed validator checks
        # the heap against every group's stamp after each command; the
        # cross-check at the end compares the row with the keyspace. Set
        # STREAM_ENTRIES_BEHIND_SEED to replay a run.
        verify_streams_max_entries_behind {$server FLUSHALL} {}
        set seed [expr {[clock microseconds] % 2147483647}]
        if {[info exists ::env(STREAM_ENTRIES_BEHIND_SEED)]} { set seed $::env(STREAM_ENTRIES_BEHIND_SEED) }
        expr {srand($seed)}
        if {[catch {
            set groups 520
            set added 100
            seed_stream $server st $added
            set live {}
            for {set g 0} {$g < $groups} {incr g} {
                $server xgroup create st g$g 0
                $server xreadgroup group g$g c count [expr {int(rand()*$added)+1}] streams st >
                lappend live g$g
            }
            set next $groups
            for {set i 0} {$i < 2000} {incr i} {
                set g [lindex $live [expr {int(rand()*[llength $live])}]]
                set op [expr {int(rand()*100)}]
                if {$op < 35} {
                    # Re-key down by reading.
                    $server xreadgroup group $g c count [expr {int(rand()*20)+1}] streams st >
                } elseif {$op < 50} {
                    # Re-key either way; a value above entries_added is clamped.
                    $server xgroup setid st $g [expr {int(rand()*$added)}]-1 entriesread [expr {int(rand()*($added+5))}]
                } elseif {$op < 55} {
                    # Unknown position: the key becomes the sentinel and sinks.
                    $server xgroup setid st $g [expr {int(rand()*$added)}]-1
                } elseif {$op < 65} {
                    # Equal destroy and create weights: the count walks across 512.
                    $server xgroup destroy st $g
                    set live [lsearch -all -inline -not -exact $live $g]
                } elseif {$op < 75} {
                    # A fresh group at 0 is the furthest behind: a full-depth
                    # sift up.
                    $server xgroup create st g$next 0
                    lappend live g$next
                    incr next
                } elseif {$op < 85} {
                    # Threshold crossings.
                    incr added
                    $server xadd st $added-1 f v
                } elseif {$op < 90} {
                    $server xdel st [expr {int(rand()*$added)+1}]-1
                } elseif {$op < 95} {
                    $server xtrim st maxlen [expr {int(rand()*$added)}]
                } else {
                    # Lower entries_added towards the length: clamps every
                    # group above it with no group command involved.
                    set info [$server xinfo stream st]
                    set len [dict get $info length]
                    set ea [dict get $info entries-added]
                    $server xsetid st [dict get $info last-generated-id] entriesadded [expr {$len + int(rand()*($ea - $len + 1))}]
                }
            }
            verify_pel {} {__EVAL__ 0}
            verify_consumers {} {__EVAL__ 0}
            verify_streams_cgroups {} {__EVAL__ 0}
            verify_streams_max_entries_behind {} {__EVAL__ 0}
        } err]} { error "seed $seed: $err" }
    }

    # The verify_* helpers read replicaMode. Turn it off again, so that they
    # also work in the single-server blocks after the replica run.
    set replicaMode 0
}

start_server {tags {"external:skip" "needs:debug"} overrides {stream-stats yes}} {
    r select 0
    # Rebuild the stream histograms from the keyspace after every command and
    # panic on any disagreement, so each test below also covers the bookkeeping:
    # a missed update site, or one computed against mismatched state, fails
    # immediately.
    r debug stream-stats-assert 1

    test_all_stream_stats 0

    # createComplexDataset drives streams with consumer groups through random
    # XADD / XADD MAXLEN / XTRIM / XREADGROUP / XACKDEL / XDEL sequences, i.e. the
    # PEL traffic nobody hand-wrote a case for. Two checks run here: the
    # armed DEBUG STREAM-STATS-ASSERT rebuilds after every one of those commands,
    # and the cross-check below compares the final histograms with XINFO GROUPS.
    test "STREAM-STATS - Test complex dataset" {
        verify_pel {r FLUSHALL} {}
        createComplexDataset r 1000
        verify_pel {} {__EVAL__ 0}
        verify_consumers {} {__EVAL__ 0}
        verify_streams_cgroups {} {__EVAL__ 0}
        verify_streams_max_entries_behind {} {__EVAL__ 0}
        # Every stream is exactly one sample of the groups-per-stream row.
        assert_equal [count_stream_keys r] [hist_total [get_info_stream_field r stream_distrib_streams_cgroups]]

        # A reload must reconstruct all four metrics for a random dataset too.
        set before_pel [get_info_stream_field r stream_distrib_cgroups_pel]
        set before_cons [get_info_stream_field r stream_distrib_cgroups_consumers]
        set before_sc [get_info_stream_field r stream_distrib_streams_cgroups]
        set before_behind [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        r DEBUG RELOAD
        assert_equal $before_pel [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal $before_cons [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal $before_sc [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal $before_behind [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        verify_pel {r FLUSHALL} {}
        createComplexDataset r 1000 {useexpire}
        verify_pel {} {__EVAL__ 0}
        verify_consumers {} {__EVAL__ 0}
        verify_streams_cgroups {} {__EVAL__ 0}
        verify_streams_max_entries_behind {} {__EVAL__ 0}
    } {} {cluster:skip}

    test "STREAM-STATS - DEBUG RELOAD reconstructs the histogram from RDB" {
        r FLUSHALL
        seed_stream r st 8
        r xgroup create st g1 0
        r xgroup create st g2 0
        r xreadgroup group g1 c count 8 streams st >
        r xreadgroup group g2 c count 3 streams st >
        r xack st g1 1-1
        set before [get_info_stream_stripped r]
        r DEBUG RELOAD
        assert_equal $before [get_info_stream_stripped r]
        # All four metrics match an independent reconstruction from XINFO.
        assert_equal [eval_stream_histogram r 0 stream_distrib_cgroups_pel pending] [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal [eval_stream_histogram r 0 stream_distrib_cgroups_consumers consumers] \
            [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal [eval_stream_histogram r 0 stream_distrib_streams_cgroups groups] \
            [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal [eval_stream_histogram r 0 stream_distrib_streams_max_entries_behind max_entries_behind] \
            [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - streams_max_entries_behind: a stream that appears whole enrols every group at once" {
        r FLUSHALL
        seed_stream r st 8
        r xgroup create st g1 0
        r xgroup create st g2 0
        r xreadgroup group g1 c count 8 streams st >
        r xreadgroup group g2 c count 2 streams st >
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # COPY and RESTORE build the new stream's heap from all its groups in
        # one go; RENAME is a removal and an appearance under another name.
        r copy st st2
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=2" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        r restore st3 0 [r dump st]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=3" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        r rename st3 st4
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=3" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # MOVE takes the sample along. INFO lists db 0 then db 1, and the
        # helper concatenates the two lines.
        r move st2 1
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=2db1_stream_distrib_streams_max_entries_behind:4=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # The rebuilt heap is live: a read by the group furthest behind in the
        # moved copy lowers it.
        r select 1
        r xreadgroup group g2 c count 4 streams st2 >
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=2db1_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        r flushdb
        r select 0
        r del st4
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        assert_equal [eval_stream_histogram r 0 stream_distrib_streams_max_entries_behind max_entries_behind] [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    } {} {cluster:skip}

    test "STREAM-STATS - section is empty after the streams are removed" {
        r FLUSHALL
        assert_equal "" [get_info_stream_stripped r]
        seed_stream r st 4
        r xgroup create st g 0
        r xreadgroup group g c count 4 streams st >
        assert_equal "db0_stream_distrib_cgroups_pel:4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        r del st
        assert_equal "" [get_info_stream_stripped r]
    }

    # Start a replica to verify the histogram is reconstructed via replication.
    start_server {tags {needs:repl external:skip} overrides {stream-stats yes}} {
        set primary [srv -1 client]
        set primary_host [srv -1 host]
        set primary_port [srv -1 port]
        set replica [srv 0 client]

        $replica replicaof $primary_host $primary_port
        wait_for_condition 50 100 { [s 0 role] eq {slave} } else { fail "Replication not started." }

        $primary select 0
        # Arm the assertion on both sides: the replica maintains its histograms
        # from the propagated commands, which is a separate path.
        $primary debug stream-stats-assert 1
        $replica debug stream-stats-assert 1
        test_all_stream_stats 1
    }
}

# The section is in `all`/`everything` and by name, not in `default`, and is
# gated on the stream-stats directive.
start_server {tags {"external:skip" "needs:debug"} overrides {stream-stats no}} {
    r select 0

    test "STREAM-STATS - section is not part of default INFO" {
        assert_equal 0 [string match "*# Streams*" [r info]]
        assert_equal 1 [string match "*# Streams*" [r info everything]]
        assert_equal 1 [string match "*# Streams*" [r info streams]]
    }

    test "STREAM-STATS - disabled: section present but carries no lines" {
        r FLUSHALL
        seed_stream r st 4
        r xgroup create st g 0
        r xreadgroup group g c count 4 streams st >
        assert_equal "" [get_info_stream_stripped r]
    }

    # The lazy-enable tests below run with the assertion unarmed on purpose:
    # re-enabling stream-stats while armed primes a full rebuild (see
    # applyStreamStats), which would register every object and hide exactly the
    # pre-existing / never-counted state these tests exercise.

    test "STREAM-STATS - lazy enable: a first update registers the object and steals nothing" {
        r config set stream-stats no
        r FLUSHALL
        seed_stream r A 4
        r xgroup create A gA 0
        seed_stream r B 4
        r xgroup create B gB 0
        r config set stream-stats yes
        # Nothing is counted yet: both groups predate the enable.
        assert_equal "" [get_info_stream_stripped r]
        # gB's first read enters its consumers sample (the new consumer) and its
        # PEL sample (at 1); the ack then moves the PEL 1 -> 0.
        r xreadgroup group gB c count 1 streams B >
        r xack B gB 1-1
        assert_equal "db0_stream_distrib_cgroups_pel:0=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        # The read pinned gB's position at the first entry: 3 behind, bin "2".
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # gA's first change used to decrement bin 0 -- gB's tally -- because gA
        # was never in it. Now it registers gA instead: 0=1 (gB) and 1=1 (gA).
        r xreadgroup group gA c count 1 streams A >
        assert_equal "db0_stream_distrib_cgroups_pel:0=1,1=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=2" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=2" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: removing a never-counted stream steals nothing" {
        r config set stream-stats no
        r FLUSHALL
        seed_stream r A 4
        r xgroup create A gA 0
        seed_stream r B 4
        r xgroup create B gB 0
        r config set stream-stats yes
        r xreadgroup group gB c count 1 streams B >
        r xack B gB 1-1
        assert_equal "db0_stream_distrib_cgroups_pel:0=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        # DEL of a stream whose group was never counted must remove nothing.
        r del A
        assert_equal "db0_stream_distrib_cgroups_pel:0=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: a two-metric command on a stale group is exact" {
        # XCLAIM and XGROUP DELCONSUMER update PEL and consumers in one command.
        # Each row enters the group's sample from its own new value, so no
        # untrusted old value is ever decremented and the result is exact.
        r config set stream-stats no
        r FLUSHALL
        seed_stream r A 4
        r xgroup create A gA 0
        r xreadgroup group gA alice count 4 streams A >
        seed_stream r B 4
        r xgroup create B gB 0
        r xreadgroup group gB bob count 2 streams B >
        r xgroup createconsumer B gB carol
        r config set stream-stats yes
        # A new claimer on stale gA: PEL stays 4, consumers 1 -> 2.
        r xclaim A gA zed 0 1-1
        assert_equal "db0_stream_distrib_cgroups_pel:4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:2=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # DELCONSUMER on stale gB: PEL stays 2, consumers 2 -> 1.
        r xgroup delconsumer B gB carol
        assert_equal "db0_stream_distrib_cgroups_pel:2=1,4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1,2=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1,2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # Both groups are now counted, and the rows match the keyspace exactly.
        assert_equal [eval_stream_histogram r 0 stream_distrib_cgroups_pel pending] [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal [eval_stream_histogram r 0 stream_distrib_cgroups_consumers consumers] [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal [eval_stream_histogram r 0 stream_distrib_streams_max_entries_behind max_entries_behind] [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: a change within the same bin registers a stale group" {
        r config set stream-stats no
        r FLUSHALL
        seed_stream r A 8
        r xgroup create A g 0
        r xreadgroup group g c count 5 streams A >
        r config set stream-stats yes
        # PEL 5 -> 4 stays in bin "4". Before, a same-bin change was an early
        # return and the group stayed invisible; now the change enters its sample.
        r xack A g 1-1
        assert_equal "db0_stream_distrib_cgroups_pel:4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: a read by an existing consumer registers every row" {
        # A steady workload is reads and acks by consumers that already exist;
        # it must fill in all three rows, not only the PEL one.
        r config set stream-stats no
        r FLUSHALL
        r xadd s 1-0 f v
        r xgroup create s g 0
        r xreadgroup group g c streams s >
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        r xadd s 2-0 f v
        r xreadgroup group g c streams s >
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal [eval_stream_histogram r 0 stream_distrib_streams_cgroups groups] [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal [eval_stream_histogram r 0 stream_distrib_cgroups_consumers consumers] [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        assert_equal [eval_stream_histogram r 0 stream_distrib_streams_max_entries_behind max_entries_behind] [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: an ack registers every row of the group and its stream" {
        r config set stream-stats no
        r FLUSHALL
        seed_stream r s 4
        r xgroup create s g 0
        r xreadgroup group g c count 2 streams s >
        r config set stream-stats yes
        r xack s g 1-1
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:1=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: a read that delivers nothing registers every row" {
        # Workers blocked or polling on an idle group never reach the serving
        # loop; the registration must not depend on an entry being delivered.
        r config set stream-stats no
        r FLUSHALL
        seed_stream r s 3
        r xgroup create s g 0
        r xreadgroup group g c count 3 streams s >
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        assert_equal {} [r xreadgroup group g c2 streams s >]
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:2=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        # The group has read everything: it enrols at 0 behind.
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: XGROUP CREATECONSUMER registers every row, backlog included" {
        # The group has a backlog nobody reads; administering it must still
        # enter its PEL sample, or the row would read as "no backlog".
        r config set stream-stats no
        r FLUSHALL
        seed_stream r s 4
        r xgroup create s g 0
        r xreadgroup group g c count 3 streams s >
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        r xgroup createconsumer s g c2
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:2=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:1=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: XGROUP DELCONSUMER registers every row" {
        r config set stream-stats no
        r FLUSHALL
        seed_stream r s 4
        r xgroup create s g 0
        r xreadgroup group g c1 count 1 streams s >
        r xreadgroup group g c2 count 2 streams s >
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        r xgroup delconsumer s g c1
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:1=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: XGROUP SETID registers every row" {
        r config set stream-stats no
        r FLUSHALL
        seed_stream r s 4
        r xgroup create s g 0
        r xreadgroup group g c count 2 streams s >
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        r xgroup setid s g 0
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        # SETID without ENTRIESREAD makes the position unknown: the group
        # enrols, but a group with an unknown position is not counted, so no
        # sample...
        assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # ...and with ENTRIESREAD 0 the group is behind by the whole stream,
        # capped at 4.
        r xgroup setid s g 0 entriesread 0
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: XNACK registers every row" {
        r config set stream-stats no
        r FLUSHALL
        seed_stream r s 4
        r xgroup create s g 0
        r xreadgroup group g c count 2 streams s >
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        r xnack s g SILENT IDS 2 1-1 2-1
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: streams_max_entries_behind sees a group only once it is touched" {
        # Membership in the stream's heap is lazy per group, like every row's
        # sample. Until the group furthest behind is touched, the stream's
        # sample is the worst over the members it has, not over all its
        # groups.
        r config set stream-stats no
        r FLUSHALL
        seed_stream r s 8
        r xgroup create s g1 0
        r xgroup create s g2 0
        r xreadgroup group g1 c count 8 streams s >
        r xreadgroup group g2 c count 2 streams s >
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        # g1 is touched first: it alone is a member, and it has read everything.
        r xack s g1 1-1
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # Touching g2 enrols it, and the stream's sample becomes g2's: 6
        # behind.
        r xgroup createconsumer s g2 c2
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        assert_equal [eval_stream_histogram r 0 stream_distrib_streams_max_entries_behind max_entries_behind] [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - lazy enable: a stream moved to another db while off is counted there" {
        # An in-place FLUSHDB gives db 0 a generation of its own. A MOVE while
        # stats are off carries db 0's stamps into db 1, and the re-enable must
        # not mistake them for db 1's: the moved group must register, and an
        # ack on it must not touch another group's sample.
        r config set stream-stats yes
        r FLUSHALL
        r multi
        r flushdb
        r exec
        seed_stream r s 2
        r xgroup create s g 0
        r xreadgroup group g c count 1 streams s >
        r config set stream-stats no
        r move s 1
        r config set stream-stats yes
        r select 1
        r xgroup setid s g 0
        assert_equal "db1_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db1_stream_distrib_cgroups_pel:1=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db1_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        # The moved group's old heap belongs to db 0's generation and is gone;
        # SETID left its position unknown, so the max-entries-behind row has
        # no sample.
        assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        seed_stream r t 1
        r xgroup create t g 0
        r xreadgroup group g c count 1 streams t >
        r xack s g 1-1
        assert_equal "db1_stream_distrib_cgroups_pel:0=1,1=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        # t's group read its one entry: 0 behind. s's is still unknown.
        assert_equal "db1_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        r select 0
    }

    test "STREAM-STATS - FLUSHDB of one database leaves another's counts intact" {
        r config set stream-stats yes
        r FLUSHALL
        seed_stream r A 4
        r xgroup create A g 0
        r xreadgroup group g c count 4 streams A >
        r select 5
        seed_stream r X 2
        r xgroup create X g 0
        r flushdb
        r select 0
        # The generation is per database: flushing db 5 must not un-count db 0.
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # ...and db 0's objects are still counted, so a change is an exact move.
        r xack A g 1-1 2-1
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
    }

    test "STREAM-STATS - a failed multi-setting CONFIG SET leaves the histograms intact" {
        r config set stream-stats yes
        r FLUSHALL
        seed_stream r st 4
        r xgroup create st g 0
        r xreadgroup group g c count 4 streams st >
        assert_equal "db0_stream_distrib_cgroups_pel:4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        # Apply hooks run in argument order: `stream-stats no` is applied before
        # key-memory-histograms is rejected, and the rollback re-applies
        # `stream-stats yes`. Disabling leaves the rows alone and nothing can
        # run in between, so the re-enable finds them exact and keeps them.
        catch {r config set stream-stats no key-memory-histograms yes} err
        assert_match "*cannot be enabled at runtime*" $err
        assert_equal {yes} [lindex [r config get stream-stats] 1]
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # The generation survived too: the group is still counted, so PEL 4 -> 3
        # is an exact move into bin "2". A lost generation would re-enter the
        # sample instead and leave bin "4" behind (2=1,4=1).
        r xack st g 1-1
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal [eval_stream_histogram r 0 stream_distrib_cgroups_pel pending] [get_info_stream_field r stream_distrib_cgroups_pel]
    }

    test "STREAM-STATS - a failed multi-setting CONFIG SET that enabled tracking leaves it off" {
        r config set stream-stats no
        r FLUSHALL
        seed_stream r st 4
        r xgroup create st g 0
        # The forward `yes` starts a new generation (streams changed while off),
        # the rollback turns tracking off again: hidden, and nothing counted.
        catch {r config set stream-stats yes key-memory-histograms yes} err
        assert_match "*cannot be enabled at runtime*" $err
        assert_equal {no} [lindex [r config get stream-stats] 1]
        assert_equal "" [get_info_stream_stripped r]
        # Enabling for real is lazy as usual: the group predates the generation
        # and is not counted until touched.
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        r xreadgroup group g c count 1 streams st >
        assert_equal "db0_stream_distrib_cgroups_pel:1=1" [get_info_stream_field r stream_distrib_cgroups_pel]
    }

    test "STREAM-STATS - disabling and re-enabling with no stream change keeps the counts" {
        r config set stream-stats yes
        r FLUSHALL
        seed_stream r st 4
        r xgroup create st g 0
        r xreadgroup group g c count 4 streams st >
        r config set stream-stats no
        # Hidden while off; non-stream traffic does not disturb the rows.
        assert_equal "" [get_info_stream_stripped r]
        r set unrelated 1
        # Nor does a group creation that is rejected.
        assert_error "*BUSYGROUP*" {r xgroup create st g 0}
        # Nor does a write that fails or changes nothing the rows depend on:
        # an XADD with an ID that is too small, an XDEL or XDELEX of a missing
        # entry, an XTRIM that removes nothing, an XSETID that moves only the
        # last ID.
        assert_error "*equal or smaller*" {r xadd st 1-1 f v}
        assert_equal 0 [r xdel st 99-1]
        assert_equal 0 [r xtrim st maxlen 100]
        assert_equal {-1} [r xdelex st keepref ids 1 99-1]
        r xsetid st 50-1
        r config set stream-stats yes
        assert_equal "db0_stream_distrib_cgroups_pel:4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal [eval_stream_histogram r 0 stream_distrib_cgroups_pel pending] [get_info_stream_field r stream_distrib_cgroups_pel]
        # The heap survived the cycle with the rows: the group is still a member.
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        assert_equal [eval_stream_histogram r 0 stream_distrib_streams_max_entries_behind max_entries_behind] [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # A stream change while off does: enabling starts a new generation and
        # the group is counted again only once touched.
        r config set stream-stats no
        r xack st g 1-1
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        r xack st g 2-1
        assert_equal "db0_stream_distrib_cgroups_pel:2=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - a write that changes the stream while off starts a new generation" {
        # The max-entries-behind row is computed from the stream's length and
        # entries_added. Each command here changes one of them, and the
        # change is noted once it has happened, so the next enable starts
        # over.
        foreach cmd {
            {xadd st 5-1 f v}
            {xdel st 2-1}
            {xdelex st keepref ids 1 2-1}
            {xtrim st maxlen 2}
            {xsetid st 4-1 entriesadded 9}
        } {
            r config set stream-stats yes
            r FLUSHALL
            seed_stream r st 4
            r xgroup create st g 0
            r xreadgroup group g c count 4 streams st >
            set epoch [r debug stream-stats-epoch]
            r config set stream-stats no
            r {*}$cmd
            r config set stream-stats yes
            assert {[r debug stream-stats-epoch] != $epoch}
            assert_equal "" [get_info_stream_stripped r]
        }
    }

    test "STREAM-STATS - runtime enable is lazy, reload makes it exact" {
        # Start from stats off: the tests above may leave them enabled.
        r config set stream-stats no
        r FLUSHALL
        seed_stream r st 4
        r xgroup create st g 0
        r xreadgroup group g c count 4 streams st >

        # Enabling at runtime does not rescan: the group, created while tracking
        # was off, is not counted until a group command next touches it.
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]

        # A reload rebuilds the gauges exactly from the keyspace.
        r DEBUG RELOAD
        assert_equal "db0_stream_distrib_cgroups_pel:4=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # Disabling hides the section; the rows are kept for an exact re-enable
        # if nothing changes meanwhile.
        r config set stream-stats no
        assert_equal "" [get_info_stream_stripped r]
    }

    test "STREAM-STATS - XGROUP DESTROY while off frees the entries-behind heap, the survivor re-enrols" {
        r config set stream-stats yes
        r FLUSHALL
        seed_stream r st 8
        r xgroup create st g1 0
        r xgroup create st g2 0
        r xreadgroup group g1 c count 8 streams st >
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        r xreadgroup group g2 c count 4 streams st >
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # Disabling keeps the rows and the heap. A DESTROY while off sets
        # stream_stats_needs_reset, which condemns this generation, so it frees
        # the heap outright rather than taking g2 out of it; g1 is left with a
        # stale in-heap bit and no heap behind it.
        r config set stream-stats no
        assert_equal 1 [r xgroup destroy st g2]

        # Unarmed (see above), so the enable takes production's lazy path and
        # g1's stale bit is what the next commands meet.
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]

        # XADD stamps the stream into the new generation and finds no heap to
        # free; the group is still uncounted.
        r xadd st 9-1 f v
        assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # The read refreshes g1's stamp, clearing the stale bit, and enrols it
        # in a fresh heap. It has read everything: 0 behind.
        r xreadgroup group g1 c count 1 streams st >
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        r xadd st 10-1 f v
        assert_equal "db0_stream_distrib_streams_max_entries_behind:1=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # A second member with a known position, less far behind: g3 reads all
        # ten entries. The row still shows g1, the worst.
        r xgroup create st g3 0
        r xreadgroup group g3 c count 10 streams st >
        assert_equal "db0_stream_distrib_streams_max_entries_behind:1=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # With stats on, DESTROY takes g1 out of the live heap. g3 becomes the
        # sample with no further group command, so the heap was not wiped.
        assert_equal 1 [r xgroup destroy st g1]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:0=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - XGROUP DESTROY of a member in a new generation, before its stream is touched" {
        r config set stream-stats yes
        r FLUSHALL
        # Ten entries. g1 has read none of them, 10 behind. g2 has read 5, 5
        # behind.
        seed_stream r st 10
        r xgroup create st g1 0 entriesread 0
        r xgroup create st g2 0 entriesread 5
        assert_equal "db0_stream_distrib_streams_max_entries_behind:8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # A new generation. The heap of the old one is still attached to the
        # stream and holds both groups.
        new_stream_stats_generation r
        assert_equal "" [get_info_stream_stripped r]

        # DESTROY refreshes g1's stamp first, which clears its in-heap bit, so
        # g1 is not taken out of the old heap. The command then refreshes the
        # stream's stamp, which frees that heap. No group is a member now.
        assert_equal 1 [r xgroup destroy st g1]
        assert_equal "db0_stream_distrib_streams_cgroups:1=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # g2 joins a new heap on its next command. It is 5 behind, in the
        # bucket for 4 to 7.
        r xack st g2 0-1
        assert_equal "db0_stream_distrib_streams_max_entries_behind:4=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        check_entries_behind_full r 0
    }

    test "STREAM-STATS - a group command or an XSETID clamp while off frees the entries-behind heap" {
        r config set stream-stats yes
        r FLUSHALL
        # Two streams of ten entries with entries_added raised to 20. In
        # each, g1 has read 20 and g2 has read 12: g2 is 8 behind. Both groups
        # are in their stream's heap.
        foreach s {sg sx} {
            seed_stream r $s 10
            r xsetid $s 10-1 entriesadded 20
            r xgroup create $s g1 0 entriesread 20
            r xgroup create $s g2 0 entriesread 12
        }
        assert_equal "db0_stream_distrib_streams_max_entries_behind:8=2" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # While off nothing keeps a heap up to date. A command that changes
        # no group position leaves it alone: XDEL of a missing entry frees
        # nothing.
        r config set stream-stats no
        set before [r memory usage sg]
        assert_equal 0 [r xdel sg 99-1]
        assert_equal $before [r memory usage sg]
        # A group command frees it, here an XACK that acknowledges nothing.
        assert_equal 0 [r xack sg g1 0-1]
        assert {[r memory usage sg] < $before}
        # So does an XSETID that lowers a group's read count: g1 goes from
        # 20 to 15.
        set before [r memory usage sx]
        r xsetid sx 10-1 entriesadded 15
        assert {[r memory usage sx] < $before}

        # The enable starts a new generation. Each group joins a new heap on
        # its next command. In sg, g2 is still 8 behind. In sx, 15 were added
        # and g2 has read 12: 3 behind, in the bucket for 2 to 3.
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]
        foreach s {sg sx} { foreach g {g1 g2} { r xack $s $g 0-1 } }
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1,8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        check_entries_behind_full r 0
    }

    test "STREAM-STATS - streams_max_entries_behind: generation churn with hundreds of groups" {
        # Every path that starts a generation or rebuilds the heap whole, with
        # 520 groups. After a lazy enable the row must reflect exactly the
        # groups touched so far; a whole-stream path must bring all of them
        # back at once. Set STREAM_ENTRIES_BEHIND_SEED to replay a run.
        set seed [expr {[clock microseconds] % 2147483647}]
        if {[info exists ::env(STREAM_ENTRIES_BEHIND_SEED)]} { set seed $::env(STREAM_ENTRIES_BEHIND_SEED) }
        expr {srand($seed)}
        if {[catch {
            r config set stream-stats yes
            r FLUSHALL
            set groups 520
            seed_stream r st 100
            set live {}
            for {set g 0} {$g < $groups} {incr g} {
                r xgroup create st g$g 0
                r xreadgroup group g$g c count [expr {int(rand()*100)+1}] streams st >
                lappend live g$g
            }
            check_entries_behind_full r 0

            # Changes while off (reads, destroys) force a new generation on
            # the next enable; a destroy while off also frees the heap. The
            # enable is lazy: nothing is counted until touched.
            r config set stream-stats no
            for {set i 0} {$i < 20} {incr i} {
                set g [lindex $live [expr {int(rand()*[llength $live])}]]
                r xgroup destroy st $g
                set live [lsearch -all -inline -not -exact $live $g]
            }
            for {set i 0} {$i < 20} {incr i} {
                r xreadgroup group [lindex $live [expr {int(rand()*[llength $live])}]] c count 3 streams st >
            }
            r config set stream-stats yes
            assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

            # Touch the groups in random order, half by a read, half by a
            # no-op ack. Every 50 touches the row must show the furthest
            # behind of the touched groups only; once all are back, the full
            # check.
            set order [lshuffle $live]
            set touched [dict create]
            set i 0
            foreach g $order {
                if {$i % 2} { r xack st $g 0-1 } else { r xreadgroup group $g c count 1 streams st > }
                dict set touched $g 1
                if {[incr i] % 50 == 0} {
                    assert_equal [expected_entries_behind_row r 0 st $touched] [get_info_stream_field r stream_distrib_streams_max_entries_behind]
                }
            }
            check_entries_behind_full r 0

            # An in-place FLUSHDB of another db moves the generation counter
            # but not this db's epoch: row and heap are untouched. In MULTI
            # because a plain FLUSHDB swaps in a new keyspace and moves nothing.
            set gen [r debug stream-stats-generation]
            set db0_epoch [r debug stream-stats-epoch]
            r select 1
            r multi
            r flushdb
            r exec
            assert_equal [expr {$gen + 1}] [r debug stream-stats-epoch]
            r select 0
            assert_equal $db0_epoch [r debug stream-stats-epoch]
            check_entries_behind_full r 0

            # MOVE rebuilds the heap from all groups at once in the target
            # db, there and back; DEBUG RELOAD does the same from the RDB.
            r move st 1
            check_entries_behind_full r 1
            r select 1
            r move st 0
            r select 0
            check_entries_behind_full r 0
            r debug reload
            check_entries_behind_full r 0

            # An XADD while off also forces a new generation. The first XADD
            # after the enable stamps the stream into it and frees the old
            # heap; the groups then re-enrol one by one.
            r config set stream-stats no
            r xadd st 101-1 f v
            r config set stream-stats yes
            assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
            r xadd st 102-1 f v
            assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
            set touched [dict create]
            set i 0
            foreach g [lshuffle $live] {
                r xreadgroup group $g c count 1 streams st >
                dict set touched $g 1
                if {[incr i] % 50 == 0} {
                    assert_equal [expected_entries_behind_row r 0 st $touched] [get_info_stream_field r stream_distrib_streams_max_entries_behind]
                }
            }
            check_entries_behind_full r 0

            # Destroys while off free the heap; after the enable the
            # survivors re-enrol in random order.
            r config set stream-stats no
            for {set i 0} {$i < 50} {incr i} {
                set g [lindex $live [expr {int(rand()*[llength $live])}]]
                r xgroup destroy st $g
                set live [lsearch -all -inline -not -exact $live $g]
            }
            r config set stream-stats yes
            assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
            set touched [dict create]
            set i 0
            foreach g [lshuffle $live] {
                if {$i % 2} { r xack st $g 0-1 } else { r xreadgroup group $g c count 1 streams st > }
                dict set touched $g 1
                if {[incr i] % 50 == 0} {
                    assert_equal [expected_entries_behind_row r 0 st $touched] [get_info_stream_field r stream_distrib_streams_max_entries_behind]
                }
            }
            check_entries_behind_full r 0
        } err]} { error "seed $seed: $err" }
    }
}

# The wrap of the generation counter. It has a server of its own: the wrap is
# recorded for the life of the process and relaxes two assertions from then on.
start_server {tags {"external:skip" "needs:debug"} overrides {stream-stats yes}} {
    r select 0

    test "STREAM-STATS - streams_max_entries_behind: an old stamp passes as current after the counter wraps" {
        r FLUSHALL
        set dbs [lindex [r config get databases] 1]
        # The counter never holds the never-counted sentinel, 2^32-1.
        assert_error "*out of range*" {r debug stream-stats-generation 4294967295}
        assert_error "*out of range*" {r debug stream-stats-generation -1}

        # Generation A. The counter's value before a reset decides the number
        # db0 gets, so setting it to base again later brings db0 back here.
        set base [expr {[r debug stream-stats-generation] + 1000}]
        r debug stream-stats-generation $base
        new_stream_stats_generation r
        assert_equal [expr {$base + $dbs}] [r debug stream-stats-generation]
        set db0_epoch_a [r debug stream-stats-epoch]
        assert {$db0_epoch_a > $base && $db0_epoch_a <= $base + $dbs}

        # Ten entries and entries_added raised to 20: a group that has read n
        # is 20-n behind. The groups are created in ascending read order, so
        # the i-th one takes heap slot i:
        #   gd  has read 10, slot 0    left untouched, destroyed below
        #   ga  has read 12, slot 1    left untouched, acks below
        #   gx1 has read 17, slot 2    left untouched, lowered by XSETID below
        #   k1, k2, k3 have read 18, 19, 20, slots 3-5
        #   gx2 has read 20, slot 6    left untouched, lowered by XSETID below
        seed_stream r st 10
        r xsetid st 10-1 entriesadded 20
        foreach {g n} {gd 10  ga 12  gx1 17  k1 18  k2 19  k3 20  gx2 20} {
            r xgroup create st $g 0 entriesread $n
        }
        check_entries_behind_full r 0
        # gd is the furthest behind, 10, which falls in the bucket for 8 to
        # 15.
        assert_equal "db0_stream_distrib_streams_max_entries_behind:8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # Generation B: only k1, k2, k3 are touched and take slots 0-2 of a
        # new heap. The other four keep the stamp of generation A, with its
        # in-heap bit and its slot.
        r debug stream-stats-generation [expr {$base + 100}]
        new_stream_stats_generation r
        assert_not_equal $db0_epoch_a [r debug stream-stats-epoch]
        foreach g {k1 k2 k3} { r xack st $g 0-1 }
        # k1 is the worst of the three: it has read 18 of 20, 2 behind.
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # The wrap. The next number would be the never-counted sentinel, so
        # the counter restarts at 1 and the server records the wrap.
        r debug stream-stats-generation 4294967294
        new_stream_stats_generation r
        assert_equal $dbs [r debug stream-stats-generation]

        # The counter is set to base again, so db0 is back on generation A's
        # number. The four untouched groups carry it, so their stamps pass as
        # current. The stream and k1, k2, k3 carry B's number and are stale.
        r debug stream-stats-generation $base
        new_stream_stats_generation r
        assert_equal $db0_epoch_a [r debug stream-stats-epoch]
        assert_equal "" [get_info_stream_stripped r]

        # XSETID walks the groups and lowers every read count above 15 to 15.
        # A lowered group must be re-sorted in the heap, so XSETID first asks
        # the heap whether the slot in the group's stamp holds that group.
        # The heap is still B's here, since XSETID refreshes the stream last:
        # gx1's slot 2 holds k3 and gx2's slot 6 is past the end. So neither
        # is a member and the heap is left alone. The refresh then frees it.
        r xsetid st 10-1 entriesadded 15
        assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # ga's stamp now names a slot and there is no heap. ga joins a new
        # one. It has read 12 of 15: 3 behind, in the bucket for 2 to 3.
        r xack st ga 0-1
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # After a reset, a group's first command normally adds the group to
        # the pending and consumers rows. ga's old stamp passed as current and
        # says both already count ga, so nothing was added and both are empty.
        # This proves the stamp was trusted. A wrap is allowed to lose counts.
        assert_equal "" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "" [get_info_stream_field r stream_distrib_cgroups_consumers]

        # gd's old stamp says it sits in heap slot 0. That was its place in
        # generation A's heap. In the new heap, slot 0 holds ga. DESTROY
        # removes a group from the heap by its slot, so it must see that the
        # slot holds another group and leave ga in. The row keeps ga's sample.
        assert_equal 1 [r xgroup destroy st gd]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # ga gets its first consumer. Its stamp says the consumers row holds
        # ga in bin 0, which is empty: nothing leaves it, and ga enters bin 1.
        assert_equal 1 [r xgroup createconsumer st ga c]
        assert_equal "db0_stream_distrib_cgroups_consumers:1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "" [get_info_stream_field r stream_distrib_cgroups_pel]

        # For contrast k1, whose stamp is stale: its first command enters it
        # in every row. It has read 15 of 15: 0 behind, so ga stays the worst.
        r xack st k1 0-1
        assert_equal "db0_stream_distrib_cgroups_pel:0=1" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:0=1,1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # A clean generation with a number no stamp carries. Once every group
        # is touched the rows are exact again and the validator accepts them.
        r debug stream-stats-generation [expr {$base + 1000}]
        new_stream_stats_generation r
        foreach g {ga gx1 gx2 k1 k2 k3} { r xack st $g 0-1 }
        check_entries_behind_full r 0
        # One stream with six groups. No group has a pending entry and only
        # ga has a consumer: the two rows that lost ga count it again.
        assert_equal "db0_stream_distrib_streams_cgroups:4=1" [get_info_stream_field r stream_distrib_streams_cgroups]
        assert_equal "db0_stream_distrib_cgroups_pel:0=6" [get_info_stream_field r stream_distrib_cgroups_pel]
        assert_equal "db0_stream_distrib_cgroups_consumers:0=5,1=1" [get_info_stream_field r stream_distrib_cgroups_consumers]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
    }

    test "STREAM-STATS - streams_max_entries_behind: a heap does not outlive a group stamp that XDELEX DELREF refreshed" {
        r FLUSHALL
        # Generation A, on a number the test can come back to.
        set base [expr {[r debug stream-stats-generation] + 1000}]
        r debug stream-stats-generation $base
        new_stream_stats_generation r
        set db0_epoch_a [r debug stream-stats-epoch]

        # Ten entries and two groups, both in the heap. gp reads the first
        # entry, which is then deleted. gp's PEL keeps a reference to it. gp
        # has read 1 of 10 and nine entries are left: 9 behind. gp is the root
        # of the heap and g2, which has read 8, is below it.
        seed_stream r st 10
        r xgroup create st gp 0 entriesread 0
        r xgroup create st g2 0 entriesread 8
        r xreadgroup group gp c count 1 streams st >
        assert_equal 1 [r xdel st 1-1]
        assert_equal "db0_stream_distrib_streams_max_entries_behind:8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # Generation B. XDELEX DELREF removes the PEL reference and updates
        # gp's PEL sample. That moves gp's stamp to B and clears its in-heap
        # bit. The entry is gone already, so nothing is deleted and the
        # stream's stamp is not refreshed. The heap of generation A still
        # holds gp, so it must be freed here.
        r debug stream-stats-generation [expr {$base + 100}]
        new_stream_stats_generation r
        assert_equal {-1} [r xdelex st delref ids 1 1-1]
        assert_equal "db0_stream_distrib_cgroups_pel:0=1" [get_info_stream_field r stream_distrib_cgroups_pel]

        # The wrap, then db0 back on generation A's number. The stamps of the
        # stream and of g2 pass as current.
        r debug stream-stats-generation 4294967294
        new_stream_stats_generation r
        r debug stream-stats-generation $base
        new_stream_stats_generation r
        assert_equal $db0_epoch_a [r debug stream-stats-epoch]

        # g2's stamp names a slot and there is no heap, so g2 joins a new one
        # alone. It has read 8 of 10: 2 behind. A heap kept from generation A
        # would still hold gp, and the sample would be gp's 9.
        r xack st g2 0-1
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # gp is destroyed, then g2's read count drops to 0. In a heap kept
        # from generation A, gp's entry would have outlived gp, and g2 would
        # now sort above it: the swap would read the freed group.
        assert_equal 1 [r xgroup destroy st gp]
        r xgroup setid st g2 0 entriesread 0
        assert_equal "db0_stream_distrib_streams_max_entries_behind:8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # A clean generation with a number no stamp carries. Once g2 is
        # touched the rows are exact and the validator accepts them.
        r debug stream-stats-generation [expr {$base + 1000}]
        new_stream_stats_generation r
        r xack st g2 0-1
        # The exact row is the one the wrap left: g2 at 9 behind.
        assert_equal "db0_stream_distrib_streams_max_entries_behind:8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        check_entries_behind_full r 0
    }

    test "STREAM-STATS - streams_max_entries_behind: a heap does not outlive a group position changed while stats are off" {
        r FLUSHALL
        # Generation A, on a number the test can come back to.
        set base [expr {[r debug stream-stats-generation] + 1000}]
        r debug stream-stats-generation $base
        new_stream_stats_generation r
        set db0_epoch_a [r debug stream-stats-epoch]

        # Three streams of ten entries, each with two groups in its heap. In
        # sr and ss, ga has read none: 10 behind. In sx, entries_added is
        # raised to 20 and gb has read 12: 8 behind. All three are in the
        # bucket for 8 to 15.
        foreach s {sr ss} {
            seed_stream r $s 10
            r xgroup create $s ga 0 entriesread 0
            r xgroup create $s gb 0 entriesread 8
        }
        seed_stream r sx 10
        r xsetid sx 10-1 entriesadded 20
        r xgroup create sx ga 0 entriesread 20
        r xgroup create sx gb 0 entriesread 12
        assert_equal "db0_stream_distrib_streams_max_entries_behind:8=3" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # The number the next generation, B, will get.
        r debug stream-stats-generation [expr {$base + 100}]

        # Stats are switched off. ga's position then changes in each stream:
        # by a read in sr, by XGROUP SETID in ss and by the XSETID clamp in
        # sx. The heap would keep ga's old position, so each command frees it.
        r config set stream-stats no
        r xreadgroup group ga c count 10 streams sr >
        r xgroup setid ss ga $ entriesread 10
        r xsetid sx 10-1 entriesadded 14

        # Stats are switched on again. The changes made while off make this
        # enable start generation B.
        r config set stream-stats yes
        assert_equal "" [get_info_stream_stripped r]

        # The wrap, then db0 back on generation A's number. Commands made
        # while stats are off do not touch stamps, so the stamps of the three
        # streams and of all six groups pass as current.
        r debug stream-stats-generation 4294967294
        new_stream_stats_generation r
        r debug stream-stats-generation $base
        new_stream_stats_generation r
        assert_equal $db0_epoch_a [r debug stream-stats-epoch]

        # Every group's stamp names a slot and there is no heap. gb joins a
        # new one in each stream: it is 2 behind. A heap kept from generation
        # A would be taken for a current one, with ga at its old position.
        foreach s {sr ss sx} { r xack $s gb 0-1 }
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=3" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        # ga joins at its real position: 0 behind. gb stays the worst.
        foreach s {sr ss sx} { r xack $s ga 0-1 }
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=3" [get_info_stream_field r stream_distrib_streams_max_entries_behind]

        # A clean generation with a number no stamp carries. Once every group
        # is touched the rows are exact and the validator accepts them.
        r debug stream-stats-generation [expr {$base + 1000}]
        new_stream_stats_generation r
        foreach s {sr ss sx} { foreach g {ga gb} { r xack $s $g 0-1 } }
        # The exact row is the one the wrap left: gb at 2 behind in each
        # stream.
        assert_equal "db0_stream_distrib_streams_max_entries_behind:2=3" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        check_entries_behind_full r 0
    }
}

# The group limit of the max-entries-behind row, lowered so that a test can
# reach it. It has a server of its own, which leaves the limit at 2^24
# everywhere else.
start_server {tags {"external:skip" "needs:debug"} overrides {stream-stats yes}} {
    r select 0
    r debug stream-stats-assert 1

    test "STREAM-STATS - DEBUG STREAM-STATS-GROUPS-LIMIT reads and sets the group limit" {
        r FLUSHALL
        assert_equal 16777216 [r debug stream-stats-groups-limit]
        assert_error "*out of range*" {r debug stream-stats-groups-limit 0}
        assert_error "*out of range*" {r debug stream-stats-groups-limit 16777217}
        assert_equal 16777216 [r debug stream-stats-groups-limit]

        # Ten entries and two groups. g1 has read none of them: 10 behind,
        # which falls in the bucket for 8 to 15.
        seed_stream r st 10
        r xgroup create st g1 0 entriesread 0
        r xgroup create st g2 0 entriesread 10
        verify_streams_max_entries_behind {} {db0_BEHIND:8=1}
        # A new limit rebuilds the rows. The stream has no sample under a
        # limit of one group, and has it again under a limit of two.
        verify_streams_max_entries_behind {r debug stream-stats-groups-limit 1} {}
        verify_streams_max_entries_behind {r debug stream-stats-groups-limit 2} {db0_BEHIND:8=1}
        assert_equal 2 [r debug stream-stats-groups-limit]
    }

    test "STREAM-STATS - streams_max_entries_behind: the sample leaves when the stream goes over the group limit" {
        r FLUSHALL
        r debug stream-stats-groups-limit 4
        # Ten entries. g1 has read none of them: 10 behind, in the bucket for
        # 8 to 15. The other three groups have read them all.
        seed_stream r st 10
        verify_streams_max_entries_behind {r xgroup create st g1 0 entriesread 0} {db0_BEHIND:8=1}
        foreach g {g2 g3 g4} {
            verify_streams_max_entries_behind {r xgroup create st $g 0 entriesread 10} {db0_BEHIND:8=1}
        }
        # The fifth group takes the stream over the limit, and the sample
        # leaves the row. It returns when a group is destroyed. Doing this
        # again must not leave a sample behind, nor enter one twice.
        for {set i 0} {$i < 3} {incr i} {
            verify_streams_max_entries_behind {r xgroup create st g5 0 entriesread 10} {}
            verify_streams_max_entries_behind {r xgroup destroy st g5} {db0_BEHIND:8=1}
        }
        # Deleting the stream while it is over the limit leaves nothing.
        verify_streams_max_entries_behind {r xgroup create st g5 0 entriesread 10} {}
        r del st
        assert_equal "" [get_info_stream_stripped r]
    }

    test "STREAM-STATS - streams_max_entries_behind: the sample returns from over the group limit with its current value" {
        r FLUSHALL
        seed_stream r st 10
        r xgroup create st g1 0 entriesread 0
        foreach g {g2 g3 g4} { r xgroup create st $g 0 entriesread 10 }
        verify_streams_max_entries_behind {r xgroup create st g5 0 entriesread 10} {}
        # Over the limit no command enters a sample. Six more entries take
        # g1 from 10 behind to 16, across a bin boundary the row does not see.
        for {set i 11} {$i <= 16} {incr i} {
            verify_streams_max_entries_behind {r xadd st $i-1 f v} {}
        }
        verify_streams_max_entries_behind {r xdel st 16-1} {}
        verify_streams_max_entries_behind {r xack st g1 1-1} {}
        verify_streams_max_entries_behind {r xgroup setid st g2 0 entriesread 3} {}
        # Back at the limit the sample is the current one. 16 entries were
        # added and one was deleted, so g1 is capped at the length, 15.
        verify_streams_max_entries_behind {r xgroup destroy st g5} {db0_BEHIND:8=1}
        # XADD moves it from here on: one more entry makes it 16.
        verify_streams_max_entries_behind {r xadd st 17-1 f v} {db0_BEHIND:16=1}
    }

    test "STREAM-STATS - streams_max_entries_behind: a group created over the group limit joins on its next command" {
        r FLUSHALL
        seed_stream r st 10
        r xgroup create st g1 0 entriesread 0
        foreach g {g2 g3 g4} { r xgroup create st $g 0 entriesread 10 }
        # g5 has read 5 of 10. It is created over the limit, so it is not in
        # the heap.
        verify_streams_max_entries_behind {r xgroup create st g5 0 entriesread 5} {}
        # Destroying g1 brings the stream back to the limit. The row holds
        # the furthest behind among the members, g2 to g4, which is 0.
        verify_streams_max_entries_behind {r xgroup destroy st g1} {db0_BEHIND:0=1}
        # g5's next command enrols it. It is 5 behind, in the bucket for 4 to
        # 7.
        verify_streams_max_entries_behind {r xack st g5 1-1} {db0_BEHIND:4=1}
    }

    test "STREAM-STATS - streams_max_entries_behind: a stream loaded over the group limit has no sample" {
        r FLUSHALL
        seed_stream r st 10
        r xgroup create st g1 0 entriesread 0
        foreach g {g2 g3 g4 g5} { r xgroup create st $g 0 entriesread 10 }
        verify_streams_max_entries_behind {} {}
        verify_streams_max_entries_behind {r debug reload} {}
        # The load built no heap. Back at the limit the groups join one by
        # one, each on its next command: g2 at 0 behind, then g1 at 10.
        verify_streams_max_entries_behind {r xgroup destroy st g5} {}
        verify_streams_max_entries_behind {r xack st g2 1-1} {db0_BEHIND:0=1}
        verify_streams_max_entries_behind {r xack st g1 1-1} {db0_BEHIND:8=1}
    }

    test "STREAM-STATS - a group limit set while stats are off starts a new generation at the next enable" {
        r FLUSHALL
        # While stats are off there is nothing to rebuild, so the change is
        # only noted. The validator is disarmed: while it is armed, an enable
        # rebuilds the rows whether or not a change was noted.
        r debug stream-stats-assert 0
        r config set stream-stats no
        set epoch [r debug stream-stats-epoch]
        r debug stream-stats-groups-limit 8
        r config set stream-stats yes
        assert {[r debug stream-stats-epoch] != $epoch}
        assert_equal 8 [r debug stream-stats-groups-limit]
    }
}

# Slot allocation sizes while an entries-behind heap comes and goes. Memory
# tracking can only be enabled at startup, so these tests have a server of
# their own.
start_server {tags {"external:skip" "needs:debug"} overrides {stream-stats yes key-memory-histograms yes}} {
    r select 0
    # After every command, check each slot's allocation size and the
    # allocation-size histogram against a scan of the keyspace. The server
    # panics if they differ. That is the check these tests rely on, so
    # most of their commands have no assert after them.
    r debug allocsize-slots-assert 1

    test "STREAM-STATS - slot sizes follow the entries-behind heap as commands grow, re-sort and free it" {
        r flushall
        seed_stream r st 10
        # The heap appears with the first group and grows as more join.
        for {set i 1} {$i <= 9} {incr i} { r xgroup create st g$i 0 entriesread $i }
        # Now the group commands, with all nine groups already in the heap.
        # The heap's size does not change in this part, and the slot's size
        # must stay right after each command. XREADGROUP and XGROUP SETID
        # change a group's read count, which is the group's key in the
        # heap. The other commands leave the read counts alone. XGROUP
        # DESTROY takes g9 out of the heap.
        r xreadgroup group g1 c count 3 streams st >
        r xack st g1 2-1
        r xclaim st g1 c2 0 3-1
        r xautoclaim st g1 c3 0 0-0 count 1
        r xnack st g1 fail ids 1 1-1
        r xackdel st g1 delref ids 1 3-1
        r xgroup setid st g2 0 entriesread 0
        r xgroup createconsumer st g3 c
        r xgroup delconsumer st g3 c
        r xgroup destroy st g9
        # Stream commands move the sample and leave the heap alone. The last
        # XSETID lowers g3's read count from 20 to 12, which re-sorts g3.
        r xadd st 11-1 f v
        r xdel st 5-1
        r xtrim st maxlen 8
        r xsetid st 11-1 entriesadded 20
        r xgroup setid st g3 0 entriesread 20
        r xsetid st 11-1 entriesadded 12
        check_entries_behind_full r 0

        # In a new generation, the first command that refreshes the stream's
        # stamp frees the heap of the old one. XDELEX DELREF frees it too,
        # although it deletes nothing here. Each command takes its turn on a
        # stream with two groups, where g1 has a pending entry that was
        # deleted from the stream.
        foreach first {
            {r xack st g1 0-1}
            {r xreadgroup group g2 c count 1 streams st >}
            {r xclaim st g1 c2 0 1-1}
            {r xautoclaim st g1 c2 0 0-0 count 1}
            {r xackdel st g1 delref ids 1 1-1}
            {r xnack st g1 fail ids 1 1-1}
            {r xgroup setid st g2 0 entriesread 9}
            {r xgroup createconsumer st g2 c2}
            {r xgroup create st g3 0 entriesread 0}
            {r xgroup destroy st g2}
            {r xdel st 10-1}
            {r xdelex st delref ids 1 1-1}
            {r xtrim st maxlen 5}
            {r xadd st maxlen 5 11-1 f v}
            {r xsetid st 10-1 entriesadded 30}
        } {
            r flushall
            seed_stream r st 10
            r xgroup create st g1 0 entriesread 0
            r xgroup create st g2 0 entriesread 5
            r xreadgroup group g1 c count 1 streams st >
            assert_equal 1 [r xdel st 1-1]
            assert_equal "db0_stream_distrib_streams_max_entries_behind:8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
            set size_with_heap [r memory usage st]
            new_stream_stats_generation r
            # The old heap is still there: the stream has no sample in the
            # new rows yet, and its size has not changed.
            assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
            assert_equal $size_with_heap [r memory usage st]
            eval $first
            assert_equal PONG [r ping]
            # The command freed the old heap. With every group back in a
            # heap, the validator accepts the stream.
            foreach g [r xinfo groups st] { r xack st [dict get $g name] 0-1 }
            check_entries_behind_full r 0
        }

        # Two commands that free a heap while stats are off. The first is a
        # group command. The XACK acks nothing, and it still frees the heap
        # that holds g1 and g2. The XDEL is there for the XSETID further
        # down, which cannot set entries_added below the stream's length.
        r flushall
        seed_stream r st 10
        r xgroup create st g1 0 entriesread 0
        r xgroup create st g2 0 entriesread 10
        assert_equal 1 [r xdel st 1-1]
        set with_heap [r memory usage st]
        r config set stream-stats no
        r xack st g1 0-1
        set without_heap [r memory usage st]
        assert {$without_heap < $with_heap}
        # With stats back on, an XACK on each group puts it in a second heap.
        r config set stream-stats yes
        foreach g {g1 g2} { r xack st $g 0-1 }
        assert {[r memory usage st] > $without_heap}
        # The second is an XSETID that lowers g2's read count from 10 to 9.
        # It frees the second heap.
        r config set stream-stats no
        r xsetid st 10-1 entriesadded 9
        assert_equal $without_heap [r memory usage st]
        # With stats back on, an XACK on each group puts it in a third heap,
        # and the row has the stream's sample again.
        r config set stream-stats yes
        foreach g {g1 g2} { r xack st $g 0-1 }
        assert {[r memory usage st] > $without_heap}
        assert_equal "db0_stream_distrib_streams_max_entries_behind:8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
        check_entries_behind_full r 0
    }

    test "STREAM-STATS - slot sizes: removing a key frees the entries-behind heap of an older generation" {
        foreach remove {
            {r del st}
            {r unlink st}
            {r set st x}
            {r pexpire st 1; after 20; r exists st}
            {r rename st st2}
            {r move st 9}
        } {
            r flushall
            # A stream whose entries-behind heap holds two groups.
            seed_stream r st 10
            r xgroup create st g1 0 entriesread 0
            r xgroup create st g2 0 entriesread 5
            assert_equal "db0_stream_distrib_streams_max_entries_behind:8=1" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
            set size [r memory usage st]
            # A new generation. The stream is not touched in it, so it still
            # has the heap of the old one: the stream has no sample in the
            # new rows yet, and its size has not changed.
            new_stream_stats_generation r
            assert_equal "" [get_info_stream_field r stream_distrib_streams_max_entries_behind]
            assert_equal $size [r memory usage st]
            # Removing the key drops its samples, which frees that heap. The
            # key's size is taken out of its slot only after that.
            eval $remove
            assert_equal PONG [r ping]
            assert {[r type st] ne "stream"}
        }
    }
}
