# Form a pair without cluster_setup so we control the order of MEET and ADDSLOTS.
set old_singledb $::singledb
set ::singledb 1

start_multiple_servers 2 {tags {external:skip cluster} overrides {cluster-enabled yes}} {
    test "Primaries with slots exchange their slot maps without a cron tick" {
        R 0 cluster addslotsrange 0 8191
        R 1 cluster addslotsrange 8192 16383

        # A single MEET must establish both directions. Pausing cron makes this
        # independent of where the command lands in the 100 ms cron interval.
        R 0 debug pause-cron 1
        R 1 debug pause-cron 1
        R 0 cluster meet [srv -1 host] [srv -1 port]
        wait_for_condition 100 20 {
            [CI 0 cluster_slots_assigned] == 16384 &&
            [CI 1 cluster_slots_assigned] == 16384
        } else {
            fail "Slot maps did not converge with cron paused"
        }
        R 0 debug pause-cron 0
        R 1 debug pause-cron 0
        wait_for_cluster_state ok
    }
}

start_multiple_servers 2 {tags {external:skip cluster} overrides {cluster-enabled yes}} {
    test "A slotless primary can receive slots after MEET" {
        R 0 debug pause-cron 1
        R 0 cluster meet [srv -1 host] [srv -1 port]
        assert_equal 0 [llength [R 0 cluster links]]
        R 0 cluster addslotsrange 0 8191
        R 1 cluster addslotsrange 8192 16383
        R 0 debug pause-cron 0
        wait_for_cluster_state ok
    }
}

set ::singledb $old_singledb
