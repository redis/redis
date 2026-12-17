#
# Copyright (c) 2009-Present, Redis Ltd.
# All rights reserved.
#
# Copyright (c) 2024-present, Valkey contributors.
# All rights reserved.
#
# Licensed under your choice of (a) the Redis Source Available License 2.0
# (RSALv2); or (b) the Server Side Public License v1 (SSPLv1); or (c) the
# GNU Affero General Public License v3 (AGPLv3).
#
# Portions of this file are available under BSD3 terms; see REDISCONTRIBUTIONS for more information.
#

run_solo {cluster} {
    start_cluster 16 7 {tags {external:skip cluster} overrides {cluster-ping-interval 1000 cluster-node-timeout 15000}} {
        test "Cluster recovers when 7 of 16 primaries fail simultaneously" {
            # Replicas 16-22 follow primaries 0-6. The other 9 primaries
            # form the smallest majority that can elect their replacements.
            set paused {}
            for {set j 0} {$j < 7} {incr j} {
                pause_process [srv -$j pid]
                lappend paused $j
            }

            # Split votes can require two retries, 60 seconds apart.
            set maxtries [expr {$::valgrind ? 3000 : 1500}]
            for {set j 16} {$j < 23} {incr j} {
                wait_for_condition $maxtries 100 {
                    [s -$j role] eq "master"
                } else {
                    fail "Replica $j did not take over for primary [expr {$j - 16}]"
                }
            }
            wait_for_cluster_state ok $paused

            foreach j $paused {
                resume_process [srv -$j pid]
            }
        }
    }
}
