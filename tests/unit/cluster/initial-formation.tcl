# Exercise the first state transition without waiting for cluster_setup.
set old_singledb $::singledb
set ::singledb 1

start_server {tags {external:skip cluster} overrides {cluster-enabled yes}} {
    test "A new primary becomes writable as soon as its slots are covered" {
        r cluster addslotsrange 0 16382
        assert_equal fail [CI 0 cluster_state]
        assert_error {CLUSTERDOWN*} {r set key value}

        r cluster addslots 16383
        assert_equal ok [CI 0 cluster_state]
        assert_equal OK [r set key value]
    }
}

start_server {tags {external:skip cluster} overrides {cluster-enabled yes cluster-require-full-coverage no}} {
    test "A primary allowing partial coverage still observes the startup delay" {
        r cluster addslots 0
        assert_equal fail [CI 0 cluster_state]
        wait_for_cluster_state ok
    }
}

start_cluster 1 0 {tags {external:skip cluster}} {
    test "A restarted primary still waits for configuration updates" {
        r set key value
        r cluster saveconfig
        restart_server 0 true false true save
        assert_equal fail [CI 0 cluster_state]
        assert_error {CLUSTERDOWN*} {r set key other}
        wait_for_cluster_state ok
        assert_equal value [r get key]
    }

    test "Recovering slots from data without nodes.conf retains the startup delay" {
        r set key value
        set dir [lindex [r config get dir] 1]
        set config [file join $dir [lindex [r config get cluster-config-file] 1]]
        set slot [r cluster keyslot key]
        catch {r shutdown save}
        wait_for_condition 100 50 {
            ![is_alive [srv 0 pid]]
        } else {
            fail "Primary did not shut down"
        }
        file delete $config
        restart_server 0 true false
        assert_equal 1 [CI 0 cluster_slots_assigned]
        r cluster addslotsrange 0 [expr {$slot - 1}] [expr {$slot + 1}] 16383
        assert_equal fail [CI 0 cluster_state]
        wait_for_cluster_state ok
        assert_equal value [r get key]
    }
}

start_server {tags {external:skip cluster} overrides {cluster-enabled yes cluster-node-timeout 1000}} {
    test "Waiting for the first slot assignment is not a minority partition" {
        # Let clusterCron evaluate the empty configuration past the startup delay.
        after 2500
        assert_equal 0 [CI 0 cluster_size]
        assert_equal fail [CI 0 cluster_state]
        r cluster addslotsrange 0 16383
        assert_equal ok [CI 0 cluster_state]

        # Losing one slot keeps its primary and quorum. There must be no
        # remaining rejoin timer from the empty cluster at startup.
        r cluster delslots 1
        assert_equal fail [CI 0 cluster_state]
        r cluster addslots 1
        assert_equal ok [CI 0 cluster_state]

        # The same empty slot map after formation still triggers the rejoin delay.
        r cluster delslotsrange 0 16383
        assert_equal fail [CI 0 cluster_state]
        r cluster addslotsrange 0 16383
        assert_equal fail [CI 0 cluster_state]
        wait_for_cluster_state ok
    }
}

set ::singledb $old_singledb
