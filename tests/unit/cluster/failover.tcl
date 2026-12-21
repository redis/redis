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

# Check the basic monitoring and failover capabilities.

start_cluster 5 5 {tags {external:skip cluster}} {

test "Cluster is writable" {
    cluster_write_test [srv 0 port]
}

test "Instance #5 is a slave" {
    assert {[s -5 role] eq {slave}}
}

test "Instance #5 synced with the master" {
    wait_for_condition 1000 50 {
        [s -5 master_link_status] eq {up}
    } else {
        fail "Instance #5 master link status is not up"
    }
}

set current_epoch [CI 1 cluster_current_epoch]

test "Killing one master node" {
    cluster_kill_node 0
}

test "Wait for failover" {
    wait_for_condition 1000 50 {
        [CI 1 cluster_current_epoch] > $current_epoch
    } else {
        fail "No failover detected"
    }
}

test "Cluster should eventually be up again" {
    wait_for_cluster_state ok {0}
}

test "Cluster is writable" {
    cluster_write_test [srv -1 port]
}

test "Instance #5 is now a master" {
    assert {[s -5 role] eq {master}}
}

test "Restarting the previously killed master node" {
    cluster_restart_node 0
}

test "Instance #0 gets converted into a slave" {
    wait_for_condition 1000 50 {
        [s 0 role] eq {slave}
    } else {
        fail "Old master was not converted into slave"
    }
}

} ;# start_cluster

start_cluster 3 6 {tags {external:skip cluster}} {

    test "Cluster is up" {
        wait_for_cluster_state ok
    }

    test "Cluster is writable" {
        cluster_write_test [srv 0 port]
        wait_for_ofs_sync [Rn 0] [Rn 3]
        wait_for_ofs_sync [Rn 0] [Rn 6]
    }

    set current_epoch [CI 1 cluster_current_epoch]

    set paused_pid [srv 0 pid]
    test "Pausing the first primary node" {
        pause_process $paused_pid
    }

    test "Wait for failover" {
        wait_for_condition 1000 50 {
            [CI 1 cluster_current_epoch] > $current_epoch
        } else {
            fail "No failover detected"
        }
    }

    test "Cluster should eventually be up again" {
        wait_for_cluster_state ok {0}
    }

    test "Resuming the first primary node" {
        resume_process $paused_pid
    }

    test "Instance #0 gets converted into a replica" {
        wait_for_condition 1000 50 {
            [s 0 role] eq {slave}
        } else {
            fail "Old primary was not converted into replica"
        }
        wait_for_cluster_propagation
    }

    test "Make sure the replicas always get the different ranks" {
        set log3 [exec cat [srv -3 stdout]]
        set log6 [exec cat [srv -6 stdout]]

        set srv3_has_rank0 [string match "*Start of election*(rank #0*" $log3]
        set srv3_has_rank1 [string match "*Start of election*(rank #1*" $log3]
        set srv6_has_rank0 [string match "*Start of election*(rank #0*" $log6]
        set srv6_has_rank1 [string match "*Start of election*(rank #1*" $log6]

        # One should have rank #0, other should have rank #1 (different ranks)
        if {!(($srv3_has_rank0 && $srv6_has_rank1) || ($srv3_has_rank1 && $srv6_has_rank0))} {
            fail "Replicas should have different ranks: srv3_rank0=$srv3_has_rank0, srv3_rank1=$srv3_has_rank1, srv6_rank0=$srv6_has_rank0, srv6_rank1=$srv6_has_rank1"
        }
    }

} ;# start_cluster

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
        set primary_ids {}
        foreach primary {0 1 2} {
            lappend primary_ids [R $primary CLUSTER MYID]
            pause_process [srv -$primary pid]
        }
        foreach voter {3 4 5 6} {
            # Replica 8 needs all four votes. A voter will reject a request
            # if it still considers the requesting replica's primary healthy.
            foreach primary_id $primary_ids {
                wait_node_marked_fail $voter $primary_id
            }

            # The receive counter includes dropped packets. Keep the filter
            # in place until this voter has dropped replica 7's first request.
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
