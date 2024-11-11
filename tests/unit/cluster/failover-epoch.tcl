start_cluster 7 3 {tags {external:skip cluster} overrides {cluster-node-timeout 5000}} {
    test "Retry a pending failover when another primary claims its election epoch or higher" {
        set CLUSTERMSG_TYPE_FAILOVER_AUTH_REQUEST 5
        foreach replica {7 8 9} {
            wait_for_condition 1000 50 {
                [s -$replica master_link_status] eq "up"
            } else {
                fail "Replica $replica did not synchronize"
            }
        }

        # Hold back the other elections and drop the first vote request at
        # every surviving voter so that replica 7 must retry.
        foreach replica {8 9} {
            R $replica CONFIG SET cluster-replica-no-failover yes
        }
        foreach voter {3 4 5 6} {
            R $voter DEBUG DROP-CLUSTER-PACKET-FILTER $CLUSTERMSG_TYPE_FAILOVER_AUTH_REQUEST
        }
        foreach primary {0 1 2} {
            pause_process [srv -$primary pid]
        }
        foreach voter {3 4 5 6} {
            wait_for_condition 300 50 {
                [CI $voter cluster_stats_messages_auth-req_received] eq "1"
            } else {
                fail "Voter $voter did not receive the first election request"
            }
            R $voter DEBUG DROP-CLUSTER-PACKET-FILTER -1
        }

        # Replica 8 can now win and publish its config epoch. Replica 7
        # should retry without waiting for the normal 20-second retry timer.
        R 8 CONFIG SET cluster-replica-no-failover no
        wait_for_log_messages -7 {"*Failover election in progress*Resetting the election*"} 0 200 50
        wait_for_condition 200 50 {
            [s -7 role] eq "master" && [s -8 role] eq "master"
        } else {
            fail "Replica 7 did not retry after replica 8 won"
        }
        assert {[CI 7 cluster_my_epoch] > [CI 8 cluster_my_epoch]}

        # A later claim must not reset an election that has already won.
        R 9 CONFIG SET cluster-replica-no-failover no
        wait_for_cluster_state ok {0 1 2}
        assert_equal master [s -9 role]
        assert_equal 1 [count_log_message -7 "Failover election in progress"]
        foreach replica {7 8 9} {
            assert_equal 0 [count_log_message -$replica "Failover election in progress for epoch 0"]
            assert_equal 0 [count_log_message -$replica "Failover attempt expired"]
        }
        foreach primary {0 1 2} {
            resume_process [srv -$primary pid]
        }
    }
}
