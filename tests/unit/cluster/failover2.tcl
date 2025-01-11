start_cluster 5 2 {tags {external:skip cluster} overrides {cluster-replica-no-failover yes}} {
    test "Automatic failover ranks failed primaries by shard ID" {
        set primary0 [R 0 CLUSTER MYID]
        set primary1 [R 1 CLUSTER MYID]
        set replicas {5 6}
        if {[string compare [R 0 CLUSTER MYSHARDID] [R 1 CLUSTER MYSHARDID]] > 0} {
            set replicas {6 5}
        }

        foreach replica $replicas {
            wait_for_condition 1000 50 {
                [s -$replica master_link_status] eq "up"
            } else {
                fail "Replica $replica is not connected to its primary"
            }
        }
        pause_process [srv 0 pid]
        pause_process [srv -1 pid]

        # Give both replicas the same view of the failures before either can run an election.
        foreach replica $replicas {
            wait_for_condition 1000 50 {
                [cluster_has_flag [cluster_get_node_by_id $replica $primary0] fail] &&
                [cluster_has_flag [cluster_get_node_by_id $replica $primary1] fail]
            } else {
                fail "Replica $replica did not detect both primary failures"
            }
        }

        lassign $replicas first second
        R $second CONFIG SET cluster-replica-no-failover no
        wait_for_log_messages -$second {"*Start of election*primary rank #1,*"} 0 200 25
        R $first CONFIG SET cluster-replica-no-failover no
        wait_for_log_messages -$first {"*Start of election*primary rank #0,*"} 0 200 25

        wait_for_cluster_state ok {0 1}
        foreach replica $replicas {
            assert_equal master [s -$replica role]
        }
        resume_process [srv 0 pid]
        resume_process [srv -1 pid]
    }
}
