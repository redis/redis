run_solo {cluster} {
    start_cluster 32 15 {tags {external:skip cluster} overrides {cluster-ping-interval 1000 cluster-node-timeout 15000}} {
        test "Cluster recovers when 15 of 32 primaries fail simultaneously" {
            # Replicas 32-46 follow primaries 0-14. The other 17 primaries
            # form the smallest majority that can elect their replacements.
            set paused {}
            for {set j 0} {$j < 15} {incr j} {
                pause_process [srv -$j pid]
                lappend paused $j
            }

            # Split votes can require two retries, 60 seconds apart.
            for {set j 32} {$j < 47} {incr j} {
                wait_for_condition 1500 100 {
                    [s -$j role] eq "master"
                } else {
                    fail "Replica $j did not take over for primary [expr {$j - 32}]"
                }
            }
            wait_for_cluster_state ok $paused

            foreach j $paused {
                resume_process [srv -$j pid]
            }
        }
    }
}
