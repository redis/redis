# Builders for portable Roaring payloads used by BITIMPORT.
# Every integer in the format is little-endian.
#
# A 32-bit bitmap groups bits into containers by their upper 16 bits (the
# container key). Its header has a cookie, a (key, cardinality - 1) pair per
# container and, depending on the cookie, a byte offset per container. Then
# comes the data: sorted uint16 values (an array container) for up to 4096
# bits, an 8 KB bitset above that, or a list of runs.
#
# 'options' overrides a field the builder would otherwise compute, so a test
# can make the redundant header metadata disagree with the data:
#   sort 0       keep array values in the order given (default: sort them)
#   offsets L    the container offset table
#   cards L      the declared container cardinalities (run payloads)

proc roaring_bitset_container {values} {
    set bytes [lrepeat 8192 0]
    foreach value $values {
        set i [expr {$value >> 3}]
        lset bytes $i [expr {[lindex $bytes $i] | (1 << ($value & 7))}]
    }
    return [binary format c* $bytes]
}

# A 32-bit payload without run containers (SERIAL_COOKIE_NO_RUNCONTAINER,
# which always has an offset table) holding the given bit offsets.
proc roaring32_array_payload {offsets {options {}}} {
    if {![dict exists $options sort] || [dict get $options sort]} {
        set offsets [lsort -integer -unique $offsets]
    }
    set containers [dict create]
    foreach offset $offsets {
        dict lappend containers [expr {$offset >> 16}] [expr {$offset & 0xffff}]
    }

    set size [dict size $containers]
    set header [binary format ii 12346 $size]
    set data {}
    set data_start [expr {8 + 8 * $size}]
    set container_offsets {}
    dict for {key values} $containers {
        set card [llength $values]
        append header [binary format ss $key [expr {$card - 1}]]
        lappend container_offsets [expr {$data_start + [string length $data]}]
        if {$card > 4096} {
            append data [roaring_bitset_container $values]
        } else {
            append data [binary format s* $values]
        }
    }
    if {[dict exists $options offsets]} {
        set container_offsets [dict get $options offsets]
    }
    foreach offset $container_offsets {
        append header [binary format i $offset]
    }
    return $header$data
}

# A 32-bit payload where every container is a run container (SERIAL_COOKIE).
# 'runs' is an ascending list of inclusive {first last} bit ranges, each within
# one container. The format has no offset table below four containers.
proc roaring32_run_payload {runs {options {}}} {
    set containers [dict create]
    foreach run $runs {
        lassign $run first last
        dict lappend containers [expr {$first >> 16}] [expr {$first & 0xffff}] [expr {$last - $first}]
    }

    set size [dict size $containers]
    set cards {}
    dict for {key pairs} $containers {
        set card 0
        foreach {start length} $pairs {incr card [expr {$length + 1}]}
        lappend cards $card
    }
    if {[dict exists $options cards]} {set cards [dict get $options cards]}

    set header [binary format ss 12347 [expr {$size - 1}]]
    set flags [lrepeat [expr {($size + 7) / 8}] 0]
    for {set i 0} {$i < $size} {incr i} {
        lset flags [expr {$i >> 3}] [expr {[lindex $flags [expr {$i >> 3}]] | (1 << ($i & 7))}]
    }
    append header [binary format c* $flags]
    set data {}
    foreach key [dict keys $containers] card $cards {
        append header [binary format ss $key [expr {$card - 1}]]
        set pairs [dict get $containers $key]
        append data [binary format s [expr {[llength $pairs] / 2}]] [binary format s* $pairs]
    }
    if {$size >= 4} {
        set container_offsets {}
        set offset [expr {[string length $header] + 4 * $size}]
        foreach key [dict keys $containers] {
            lappend container_offsets $offset
            incr offset [expr {2 + 2 * [llength [dict get $containers $key]]}]
        }
        if {[dict exists $options offsets]} {
            set container_offsets [dict get $options offsets]
        }
        foreach offset $container_offsets {
            append header [binary format i $offset]
        }
    }
    return $header$data
}

# A 64-bit payload: a uint64 bucket count, then for each distinct value of the
# upper 32 bits, in ascending order, that value and a 32-bit array payload of
# the lower 32 bits. An empty list gives the eight-byte empty bitmap.
proc roaring64_array_payload {offsets} {
    set buckets [dict create]
    foreach offset [lsort -integer -unique $offsets] {
        dict lappend buckets [expr {$offset >> 32}] [expr {$offset & 0xffffffff}]
    }
    set payload [binary format w [dict size $buckets]]
    dict for {high32 low32} $buckets {
        append payload [binary format i $high32] [roaring32_array_payload $low32]
    }
    return $payload
}

# Wraps a 32-bit payload as the single bucket of a 64-bit payload.
proc roaring64_wrap {payload32 {high32 0}} {
    return [binary format wi 1 $high32]$payload32
}

# Returns a 32-bit payload in the layout BITIMPORT's FORMAT argument names.
proc roaring_as_format {format payload32} {
    if {[string equal -nocase $format ROARING64]} {
        return [roaring64_wrap $payload32]
    }
    return $payload32
}
