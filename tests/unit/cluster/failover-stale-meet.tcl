# A CLUSTER MEET message carries the sender's role and config epoch, but not
# its shard ID, so the receiver finds the shard ID by following the sender's
# chain of masters. If the receiver is stalled while roles change, it can read a
# MEET that was sent before a failover after it has learned about that failover.
# The outdated role in the MEET must not hang the receiver, even when it makes
# two nodes look like replicas of each other.

# Wait until all nodes have different config epochs, then give node 0 all slots. A
# takeover doesn't raise the epoch of a node that already has the highest one. If
# the old master had the same epoch, it would win the tie and stay the master.
proc allocate_slots_after_epochs_differ {masters replicas} {
    wait_for_condition 100 100 {
        [llength [lsort -unique [my_config_epochs]]] == [llength $::servers]
    } else {
        fail "Some nodes still have the same config epoch: [my_config_epochs]"
    }
    R 0 CLUSTER ADDSLOTSRANGE 0 16383
}

proc my_config_epochs {} {
    set epochs {}
    for {set i 0} {$i < [llength $::servers]} {incr i} {
        lappend epochs [dict get [cluster_get_myself $i] config_epoch]
    }
    return $epochs
}

# Make node 'from' send a MEET to node 'to', which is paused and can't read it.
proc queue_meet {from to} {
    set sent [CI $from cluster_stats_messages_meet_sent]
    R $from CLUSTER MEET [srv -$to host] [srv -$to port]
    wait_for_condition 100 100 {
        [CI $from cluster_stats_messages_meet_sent] > $sent
    } else {
        fail "Node $from did not send a MEET to node $to"
    }
}

# Make node 'from' close its link to node 'to_id' and open a new one. Nodes also do
# this on their own, when a link has been silent for half of the node timeout.
proc reopen_link {from to_id} {
    R $from DEBUG CLUSTERLINK KILL to $to_id
    wait_for_condition 100 100 {
        [string match "*direction to node $to_id*" [R $from CLUSTER LINKS]]
    } else {
        fail "Node $from did not open a new link"
    }
}

# Promote node 'id', a replica of 'old_master', and wait until it sees 'old_master'
# as its replica. The old master announces its new role to all nodes at once, so by
# then the message is also waiting for any paused node.
proc take_over {id old_master} {
    wait_for_condition 100 100 {
        [dict get [cluster_get_myself $id] slaveof] eq $old_master
    } else {
        fail "Node $id does not follow the master it should replace"
    }
    R $id CLUSTER FAILOVER TAKEOVER
    wait_for_condition 100 100 {
        [dict get [cluster_get_node_by_id $id $old_master] slaveof] eq [R $id CLUSTER MYID]
    } else {
        fail "The old master did not become a replica of node $id"
    }
}

# Wait until node 'peer' keeps getting PONGs from 'node_id', which was resumed at
# 'resumed'. Don't ask the node itself: if it hangs, that would block the test.
proc wait_for_node_to_answer {peer node_id resumed} {
    wait_for_condition 100 100 {
        [dict get [cluster_get_node_by_id $peer $node_id] pong_recv] > $resumed + 1000
    } else {
        fail "The node hangs after reading an outdated MEET"
    }
}

# The node timeout is long, so that pausing a node doesn't close its links or
# start an automatic failover. TLS is skipped because its handshake needs the
# paused node, so no MEET can be waiting for it.
start_cluster 1 4 {tags {external:skip tls:skip cluster} overrides {cluster-node-timeout 15000}} {
    for {set i 0} {$i < 5} {incr i} {
        set id($i) [R $i CLUSTER MYID]
    }

    test "Old master survives a MEET that its new master sent before the failover" {
        pause_process [srv 0 pid]
        queue_meet 1 0
        R 1 CLUSTER FAILOVER TAKEOVER
        assert_equal "master" [lindex [R 1 role] 0]

        # Node 0 learns that node 1 is its master, and then reads that node 1 is
        # its replica.
        resume_process [srv 0 pid]
        wait_for_node_to_answer 1 $id(0) [clock milliseconds]
        assert_equal $id(1) [dict get [cluster_get_myself 0] slaveof]
        wait_for_cluster_propagation
    }

    test "Observer survives MEETs that were sent two failovers ago" {
        # Node 1 is the master now. Nodes 2 and 4 send their MEETs as its replicas.
        # A paused node reads the links that were open first, and then new
        # connections in the order they were made. So node 3 will read all other
        # messages first, then node 2's MEET, and node 4's MEET last.
        pause_process [srv -3 pid]
        reopen_link 2 $id(3)
        reopen_link 4 $id(3)
        queue_meet 2 3
        queue_meet 4 3

        # Node 2 replaces node 1, and then node 0 replaces node 2. Node 1 is
        # paused in between, so its last message says it's a replica of node 2.
        take_over 2 $id(1)
        pause_process [srv -1 pid]
        take_over 0 $id(2)

        # Node 3 learns that node 1 is a replica of node 2, and then reads that
        # node 2 is a replica of node 1. The two nodes now form a cycle. Last, it
        # reads that node 4 is a replica of node 1, so node 4's chain leads into
        # the cycle, but never back to node 4.
        resume_process [srv -3 pid]
        wait_for_node_to_answer 0 $id(3) [clock milliseconds]

        # Once node 1 is back, every node must agree that node 0 is the master.
        resume_process [srv -1 pid]
        wait_for_cluster_propagation
        for {set i 1} {$i < 5} {incr i} {
            wait_for_condition 100 100 {
                [dict get [cluster_get_myself $i] slaveof] eq $id(0)
            } else {
                fail "Node $i does not follow the new master"
            }
        }
    }
} allocate_slots_after_epochs_differ ;# start_cluster