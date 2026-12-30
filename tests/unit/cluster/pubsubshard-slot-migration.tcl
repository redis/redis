start_cluster 3 3 {tags {external:skip cluster}} {

set cluster [redis_cluster 127.0.0.1:[srv 0 port]]

proc get_addr_replica_serving_slot slot {
    set cluster [redis_cluster 127.0.0.1:[srv 0 port]]
    array set node [$cluster masternode_for_slot $slot]

    set replicanodeinfo [$cluster cluster replicas $node(id)]
    set args [split $replicanodeinfo " "]
    set addr [lindex [split [lindex $args 1] @] 0]
    set replicahost [lindex [split $addr :] 0]
    set replicaport [lindex [split $addr :] 1]
    $cluster close
    return [list $replicahost $replicaport]
}

test "Migrate a slot, verify client receives sunsubscribe on primary serving the slot." {

    # Setup the to and from node
    set channelname mychannel
    set slot [$cluster cluster keyslot $channelname]
    array set nodefrom [$cluster masternode_for_slot $slot]
    array set nodeto [$cluster masternode_notfor_slot $slot]

    set subscribeclient [redis_deferring_client_by_addr $nodefrom(host) $nodefrom(port)]

    $subscribeclient deferred 1
    $subscribeclient ssubscribe $channelname
    $subscribeclient read

    assert_equal {OK} [$nodefrom(link) cluster setslot $slot migrating $nodeto(id)]
    assert_equal {OK} [$nodeto(link) cluster setslot $slot importing $nodefrom(id)]

    # Verify subscribe is still valid, able to receive messages.
    $nodefrom(link) spublish $channelname hello
    assert_equal {smessage mychannel hello} [$subscribeclient read]

    assert_equal {OK} [$nodefrom(link) cluster setslot $slot node $nodeto(id)]

    set msg [$subscribeclient read]
    assert {"sunsubscribe" eq [lindex $msg 0]}
    assert {$channelname eq [lindex $msg 1]}
    assert {"0" eq [lindex $msg 2]}

    assert_equal {OK} [$nodeto(link) cluster setslot $slot node $nodeto(id)]

    $subscribeclient close
}

test "Client subscribes to multiple channels, migrate a slot, verify client receives sunsubscribe on primary serving the slot." {

    # Setup the to and from node
    set channelname ch3
    set anotherchannelname ch7
    set slot [$cluster cluster keyslot $channelname]
    array set nodefrom [$cluster masternode_for_slot $slot]
    array set nodeto [$cluster masternode_notfor_slot $slot]

    set subscribeclient [redis_deferring_client_by_addr $nodefrom(host) $nodefrom(port)]

    $subscribeclient deferred 1
    $subscribeclient ssubscribe $channelname
    $subscribeclient read

    $subscribeclient ssubscribe $anotherchannelname
    $subscribeclient read

    assert_equal {OK} [$nodefrom(link) cluster setslot $slot migrating $nodeto(id)]
    assert_equal {OK} [$nodeto(link) cluster setslot $slot importing $nodefrom(id)]

    # Verify subscribe is still valid, able to receive messages.
    $nodefrom(link) spublish $channelname hello
    assert_equal {smessage ch3 hello} [$subscribeclient read]

    assert_equal {OK} [$nodefrom(link) cluster setslot $slot node $nodeto(id)]

    # Verify the client receives sunsubscribe message for the channel(slot) which got migrated.
    set msg [$subscribeclient read]
    assert {"sunsubscribe" eq [lindex $msg 0]}
    assert {$channelname eq [lindex $msg 1]}
    assert {"1" eq [lindex $msg 2]}

    assert_equal {OK} [$nodeto(link) cluster setslot $slot node $nodeto(id)]

    $nodefrom(link) spublish $anotherchannelname hello

    # Verify the client is still connected and receives message from the other channel.
    set msg [$subscribeclient read]
    assert {"smessage" eq [lindex $msg 0]}
    assert {$anotherchannelname eq [lindex $msg 1]}
    assert {"hello" eq [lindex $msg 2]}

    $subscribeclient close
}

test "Migrate a slot, verify client receives sunsubscribe on replica serving the slot." {

    # Setup the to and from node
    set channelname mychannel1
    set slot [$cluster cluster keyslot $channelname]
    array set nodefrom [$cluster masternode_for_slot $slot]
    array set nodeto [$cluster masternode_notfor_slot $slot]

    # Get replica node serving slot (mychannel) to connect a client.
    set replica_addr [get_addr_replica_serving_slot $slot]
    set replicahost [lindex $replica_addr 0]
    set replicaport [lindex $replica_addr 1]
    set subscribeclient [redis_deferring_client_by_addr $replicahost $replicaport]

    $subscribeclient deferred 1
    $subscribeclient ssubscribe $channelname
    $subscribeclient read

    assert_equal {OK} [$nodefrom(link) cluster setslot $slot migrating $nodeto(id)]
    assert_equal {OK} [$nodeto(link) cluster setslot $slot importing $nodefrom(id)]

    # Verify subscribe is still valid, able to receive messages.
    $nodefrom(link) spublish $channelname hello
    assert_equal {smessage mychannel1 hello} [$subscribeclient read]

    assert_equal {OK} [$nodefrom(link) cluster setslot $slot node $nodeto(id)]
    assert_equal {OK} [$nodeto(link) cluster setslot $slot node $nodeto(id)]

    set msg [$subscribeclient read]
    assert {"sunsubscribe" eq [lindex $msg 0]}
    assert {$channelname eq [lindex $msg 1]}
    assert {"0" eq [lindex $msg 2]}

    $subscribeclient close
}

test "Move a replica to another primary, verify client receives sunsubscribe on replica serving the slot." {
    # Setup the to and from node
    set channelname mychannel2
    set slot [$cluster cluster keyslot $channelname]

    array set nodefrom [$cluster masternode_for_slot $slot]
    array set nodeto [$cluster masternode_notfor_slot $slot]
    set replica_addr [get_addr_replica_serving_slot $slot]
    set replica_host [lindex $replica_addr 0]
    set replica_port [lindex $replica_addr 1]
    set replica_client [redis_client_by_addr $replica_host $replica_port]
    set subscribeclient [redis_deferring_client_by_addr $replica_host $replica_port]

    $subscribeclient deferred 1
    $subscribeclient ssubscribe $channelname
    $subscribeclient read

    # Verify subscribe is still valid, able to receive messages.
    $nodefrom(link) spublish $channelname hello
    assert_equal {smessage mychannel2 hello} [$subscribeclient read]

    assert_equal {OK} [$replica_client cluster replicate $nodeto(id)]

    set msg [$subscribeclient read]
    assert {"sunsubscribe" eq [lindex $msg 0]}
    assert {$channelname eq [lindex $msg 1]}
    assert {"0" eq [lindex $msg 2]}

    $replica_client close
    $subscribeclient close
}

test "Delete a slot, verify sunsubscribe message" {
    set channelname ch2
    set slot [$cluster cluster keyslot $channelname]

    array set primary_client [$cluster masternode_for_slot $slot]

    set subscribeclient [redis_deferring_client_by_addr $primary_client(host) $primary_client(port)]
    $subscribeclient deferred 1
    $subscribeclient ssubscribe $channelname
    $subscribeclient read

    $primary_client(link) cluster DELSLOTS $slot

    set msg [$subscribeclient read]
    assert {"sunsubscribe" eq [lindex $msg 0]}
    assert {$channelname eq [lindex $msg 1]}
    assert {"0" eq [lindex $msg 2]}

    $subscribeclient close
}

test "Migrate a slot with multi-user shard subscriptions, verify sunsubscribe is delivered correctly" {
    set channelname ch5
    set slot [$cluster cluster keyslot $channelname]
    array set nodefrom [$cluster masternode_for_slot $slot]
    array set nodeto [$cluster masternode_notfor_slot $slot]

    $nodefrom(link) ACL SETUSER slotuser on nopass ~* &* +@all

    set subscribeclient [redis_deferring_client_by_addr $nodefrom(host) $nodefrom(port)]
    $subscribeclient deferred 1

    $subscribeclient hello 3 AUTH slotuser slotuser
    $subscribeclient read

    $subscribeclient ssubscribe $channelname
    $subscribeclient read

    $subscribeclient auth default ""
    $subscribeclient read

    $nodefrom(link) spublish $channelname pre-migrate
    assert_equal "smessage $channelname pre-migrate" [$subscribeclient read]

    assert_equal {OK} [$nodefrom(link) cluster setslot $slot migrating $nodeto(id)]
    assert_equal {OK} [$nodeto(link) cluster setslot $slot importing $nodefrom(id)]
    assert_equal {OK} [$nodefrom(link) cluster setslot $slot node $nodeto(id)]

    set msg [$subscribeclient read]
    assert {"sunsubscribe" eq [lindex $msg 0]}
    assert {$channelname eq [lindex $msg 1]}
    assert {"0" eq [lindex $msg 2]}

    assert_equal {OK} [$nodeto(link) cluster setslot $slot node $nodeto(id)]

    $subscribeclient close
    $nodefrom(link) ACL DELUSER slotuser
}

# tot-mem excluding the query buffer of the client with the given id, and the
# sum of tot-mem of the clients counted in mem_clients_normal
proc client_mem_no_qbuf_by_id {link id} {
    foreach c [split [string trim [$link client list]] "\r\n"] {
        if {[string match "id=$id *" $c]} {
            regexp {tot-mem=([0-9]+)} $c - mem
            regexp { qbuf=([0-9]+)} $c - qbuf
            regexp {qbuf-free=([0-9]+)} $c - qbuf_free
            return [expr {$mem - $qbuf - $qbuf_free}]
        }
    }
    fail "client id=$id not found"
}

proc normal_clients_tot_mem {link} {
    set sum 0
    foreach type {normal pubsub} {
        foreach c [split [string trim [$link client list type $type]] "\r\n"] {
            regexp {tot-mem=([0-9]+)} $c - mem
            incr sum $mem
        }
    }
    return $sum
}

test "Migrate a slot, verify the shard channel name is uncharged from its subscribers" {
    set channelname "{big}[string repeat x 50000]"
    set slot [$cluster cluster keyslot $channelname]
    array set nodefrom [$cluster masternode_for_slot $slot]
    array set nodeto [$cluster masternode_notfor_slot $slot]

    # Avoid reply buffer resizing changing the client memory between the measurements
    $nodefrom(link) debug replybuffer resizing 0

    # Two subscribers sharing the channel name object
    set clients {}
    set ids {}
    for {set i 0} {$i < 2} {incr i} {
        set c [redis_deferring_client_by_addr $nodefrom(host) $nodefrom(port)]
        $c client id
        lappend ids [$c read]
        $c ssubscribe $channelname
        $c read
        lappend clients $c
    }
    set mems {}
    foreach id $ids { lappend mems [client_mem_no_qbuf_by_id $nodefrom(link) $id] }

    assert_equal {OK} [$nodefrom(link) cluster setslot $slot migrating $nodeto(id)]
    assert_equal {OK} [$nodeto(link) cluster setslot $slot importing $nodefrom(id)]
    assert_equal {OK} [$nodefrom(link) cluster setslot $slot node $nodeto(id)]
    foreach c $clients {
        assert_equal sunsubscribe [lindex [$c read] 0]
    }

    foreach id $ids mem $mems {
        assert_morethan_equal [expr {$mem - [client_mem_no_qbuf_by_id $nodefrom(link) $id]}] 50000
    }
    # The clients memory stats are refreshed by clientsCron, after which the
    # name, no longer charged to anyone, isn't removed from the total either.
    wait_for_condition 50 100 {
        abs([status $nodefrom(link) mem_clients_normal] - [normal_clients_tot_mem $nodefrom(link)]) < 50000
    } else {
        fail "mem_clients_normal [status $nodefrom(link) mem_clients_normal] != clients tot-mem [normal_clients_tot_mem $nodefrom(link)]"
    }

    assert_equal {OK} [$nodeto(link) cluster setslot $slot node $nodeto(id)]
    $nodefrom(link) debug replybuffer resizing 1
    foreach c $clients { $c close }
}

test "Reset cluster, verify sunsubscribe message" {
    set channelname ch4
    set slot [$cluster cluster keyslot $channelname]

    array set primary_client [$cluster masternode_for_slot $slot]

    set subscribeclient [redis_deferring_client_by_addr $primary_client(host) $primary_client(port)]
    $subscribeclient deferred 1
    $subscribeclient ssubscribe $channelname
    $subscribeclient read

    $cluster cluster reset HARD

    set msg [$subscribeclient read]
    assert {"sunsubscribe" eq [lindex $msg 0]}
    assert {$channelname eq [lindex $msg 1]}
    assert {"0" eq [lindex $msg 2]}

    $cluster close
    $subscribeclient close
}

} ;# start_cluster
