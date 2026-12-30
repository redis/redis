# A remembered owner is not necessarily a current claim. Cover both the
# initial writable delay and the rejoin delay after booting with no voters.
set old_singledb $::singledb
set ::singledb 1
foreach idle {0 2500} {
    start_multiple_servers 2 {tags {external:skip cluster} overrides {cluster-enabled yes cluster-ping-interval 75 cluster-node-timeout 5000}} {
        test "Withdrawn slots cannot enable early writes after $idle ms idle" {
            after $idle
            R 0 cluster addslotsrange 0 8190
            R 1 cluster addslotsrange 8192 16382
            R 0 cluster meet [srv -1 host] [srv -1 port]
            R 1 cluster meet [srv 0 host] [srv 0 port]
            wait_for_condition 150 10 {
                [CI 0 cluster_slots_assigned] == 16382 &&
                [CI 1 cluster_slots_assigned] == 16382
            } else {
                fail "Initial ranges did not propagate"
            }

            # Seeing the new slot proves the same packet withdrew the old one.
            R 1 multi
            R 1 cluster delslots 16382
            R 1 cluster addslots 16383
            R 1 exec
            wait_for_condition 150 10 {
                [CI 0 cluster_slots_assigned] == 16383
            } else {
                fail "Updated range did not propagate"
            }
            R 0 cluster addslots 8191
            assert_equal 16384 [CI 0 cluster_slots_assigned]
            assert_error {CLUSTERDOWN*} {R 0 set bar early}
        }
    }
}
set ::singledb $old_singledb
