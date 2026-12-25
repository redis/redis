#
# Copyright (c) 2009-Present, Redis Ltd.
# All rights reserved.
#
# Copyright (c) 2024-present, Valkey contributors.
# All rights reserved.
#
# Licensed under your choice of the Redis Source Available License 2.0
# (RSALv2) or the Server Side Public License v1 (SSPLv1).
#
# Portions of this file are available under BSD3 terms; see REDISCONTRIBUTIONS for more information.
#

start_server {tags {"introspection"}} {
    test "PING" {
        assert_equal {PONG} [r ping]
        assert_equal {redis} [r ping redis]
        assert_error {*wrong number of arguments for 'ping' command} {r ping hello redis}
    }

    test {CLIENT LIST} {
        set client_list [r client list]
        if {[lindex [r config get io-threads] 1] == 1} {
            assert_match {id=* addr=*:* laddr=*:* fd=* name=* age=* idle=* flags=N db=* sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=26 qbuf-free=* argv-mem=* multi-mem=0 rbs=* rbp=* obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=* events=r cmd=client|list user=* redir=-1 resp=* lib-name=* lib-ver=* io-thread=* tot-net-in=* tot-net-out=* tot-cmds=* read-events=* avg-pipeline-len-sum=* avg-pipeline-len-cnt=*} $client_list
        } else {
            assert_match {id=* addr=*:* laddr=*:* fd=* name=* age=* idle=* flags=N db=* sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=* argv-mem=* multi-mem=0 rbs=* rbp=* obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=* events=r cmd=client|list user=* redir=-1 resp=* lib-name=* lib-ver=* io-thread=* tot-net-in=* tot-net-out=* tot-cmds=* read-events=* avg-pipeline-len-sum=* avg-pipeline-len-cnt=*} $client_list
        }
    }

    test {CLIENT LIST with IDs} {
        set myid [r client id]
        set cl [split [r client list id $myid] "\r\n"]
        assert_match "id=$myid * cmd=client|list *" [lindex $cl 0]
    }

    test {CLIENT INFO} {
        set client [r client info]
        if {[lindex [r config get io-threads] 1] == 1} {
            assert_match {id=* addr=*:* laddr=*:* fd=* name=* age=* idle=* flags=N db=* sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=26 qbuf-free=* argv-mem=* multi-mem=0 rbs=* rbp=* obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=* events=r cmd=client|info user=* redir=-1 resp=* lib-name=* lib-ver=* io-thread=* tot-net-in=* tot-net-out=* tot-cmds=* read-events=* avg-pipeline-len-sum=* avg-pipeline-len-cnt=*} $client
        } else {
            assert_match {id=* addr=*:* laddr=*:* fd=* name=* age=* idle=* flags=N db=* sub=0 psub=0 ssub=0 multi=-1 watch=0 qbuf=0 qbuf-free=* argv-mem=* multi-mem=0 rbs=* rbp=* obl=0 oll=0 omem=0 omem-shared=0 omem-unshared=0 tot-mem=* events=r cmd=client|info user=* redir=-1 resp=* lib-name=* lib-ver=* io-thread=* tot-net-in=* tot-net-out=* tot-cmds=* read-events=* avg-pipeline-len-sum=* avg-pipeline-len-cnt=*} $client
        }
    }

    proc get_field_in_client_info {info field} {
        set info [string trim $info]
        foreach item [split $info " "] {
            set kv [split $item "="]
            set k [lindex $kv 0]
            if {[string match $field $k]} {
                return [lindex $kv 1]   
            }
        }
        return ""
    }

    proc get_field_in_client_list {id client_list filed} {
        set list [split $client_list "\r\n"]
        foreach info $list {
            if {[string match "id=$id *" $info] } {
                return [get_field_in_client_info $info $filed]
            }
        }
        return ""
    }

    # Client tot-mem excluding the query buffer, which may keep a large argument around
    proc client_mem_no_qbuf {info} {
        set tot [get_field_in_client_info $info "tot-mem"]
        set qbuf [get_field_in_client_info $info "qbuf"]
        set qbuf_free [get_field_in_client_info $info "qbuf-free"]
        return [expr {$tot - $qbuf - $qbuf_free}]
    }

    proc client_mem_no_qbuf_by_id {id} {
        foreach info [split [r client list] "\r\n"] {
            if {[string match "id=$id *" $info]} {
                return [client_mem_no_qbuf $info]
            }
        }
        fail "client id=$id not found"
    }

    test {CLIENT INFO tot-mem includes watched key names} {
        # Avoid reply buffer resizing changing tot-mem between the measurements
        r debug replybuffer resizing 0
        set rr [redis_client]
        set name [string repeat x 50000]
        set mem0 [client_mem_no_qbuf [$rr client info]]

        $rr watch $name
        set mem1 [client_mem_no_qbuf [$rr client info]]
        assert_morethan_equal [expr {$mem1 - $mem0}] 50000

        # Watching the same key again is not charged again
        $rr watch $name
        assert_range [client_mem_no_qbuf [$rr client info]] [expr {$mem1 - 5000}] [expr {$mem1 + 5000}]

        # Every way of dropping the watched keys uncharges them
        foreach cleanup {{unwatch} {multi exec} {multi discard} {reset}} {
            $rr watch $name
            assert_morethan_equal [expr {[client_mem_no_qbuf [$rr client info]] - $mem0}] 50000
            foreach cmd $cleanup { $rr $cmd }
            assert_range [client_mem_no_qbuf [$rr client info]] [expr {$mem0 - 5000}] [expr {$mem0 + 5000}]
        }
        $rr close
        r debug replybuffer resizing 1
    } {OK} {needs:debug}

    foreach {sub unsub} {subscribe unsubscribe psubscribe punsubscribe ssubscribe sunsubscribe} {
        test "CLIENT LIST tot-mem includes pubsub names - $sub $unsub" {
            # Avoid reply buffer resizing changing tot-mem between the measurements
            r debug replybuffer resizing 0
            set rd [redis_deferring_client]
            $rd client id
            set id [$rd read]
            set name [string repeat x 50000]
            set mem0 [client_mem_no_qbuf_by_id $id]

            $rd $sub $name
            $rd read
            set mem1 [client_mem_no_qbuf_by_id $id]
            assert_morethan_equal [expr {$mem1 - $mem0}] 50000

            # Subscribing again is not charged again
            $rd $sub $name
            $rd read
            assert_range [client_mem_no_qbuf_by_id $id] [expr {$mem1 - 5000}] [expr {$mem1 + 5000}]

            $rd $unsub $name
            $rd read
            assert_range [client_mem_no_qbuf_by_id $id] [expr {$mem0 - 5000}] [expr {$mem0 + 5000}]
            $rd close
            r debug replybuffer resizing 1
        } {OK} {needs:debug}
    }

    test {CLIENT INFO input/output/cmds-processed stats} {
        set info1 [r client info]
        set input1 [get_field_in_client_info $info1 "tot-net-in"]
        set output1 [get_field_in_client_info $info1 "tot-net-out"]
        set cmd1 [get_field_in_client_info $info1 "tot-cmds"]

        # Run a command by that client and test if the stats change correctly
        set info2 [r client info]
        set input2 [get_field_in_client_info $info2 "tot-net-in"]
        set output2 [get_field_in_client_info $info2 "tot-net-out"]
        set cmd2 [get_field_in_client_info $info2 "tot-cmds"]

        # NOTE if CLIENT INFO changes it's stats the output_bytes here and in the
        # other related tests will need to be updated.
        set input_bytes 26 ; # CLIENT INFO request
        set output_bytes 300 ; # CLIENT INFO result
        set cmds_processed 1 ; # processed the command CLIENT INFO
        assert_equal [expr $input1+$input_bytes] $input2
        assert {[expr $output1+$output_bytes] < $output2}
        assert_equal [expr $cmd1+$cmds_processed] $cmd2
    }

    test {CLIENT INFO input/output/cmds-processed stats for blocking command} {
        r del mylist
        set rd [redis_deferring_client]
        $rd client id
        set rd_id [$rd read]
 
        set info_list [r client list]
        set input1 [get_field_in_client_list $rd_id $info_list "tot-net-in"]
        set output1 [get_field_in_client_list $rd_id $info_list "tot-net-out"]
        set cmd1 [get_field_in_client_list $rd_id $info_list "tot-cmds"]
        $rd blpop mylist 0

        # Make sure to wait for the $rd client to be blocked
        wait_for_blocked_client

        # Check if input stats have changed for $rd. Since command is blocking
        # and has not been unblocked yet we expect no change in output/cmds-processed
        # stats.
        set info_list [r client list]
        set input2 [get_field_in_client_list $rd_id $info_list "tot-net-in"]
        set output2 [get_field_in_client_list $rd_id $info_list "tot-net-out"]
        set cmd2 [get_field_in_client_list $rd_id $info_list "tot-cmds"]
        assert_equal [expr $input1+34] $input2
        assert_equal $output1 $output2
        assert_equal $cmd1 $cmd2

        # Unblock the $rd client (which will send a reply and thus update output
        # and cmd-processed stats).
        r lpush mylist a

        # Note that the per-client stats are from the POV of the server. The
        # deferred client may have not read the response yet, but the stats
        # are still updated.
        set info_list [r client list]
        set input3 [get_field_in_client_list $rd_id $info_list "tot-net-in"]
        set output3 [get_field_in_client_list $rd_id $info_list "tot-net-out"]
        set cmd3 [get_field_in_client_list $rd_id $info_list "tot-cmds"]
        assert_equal $input2 $input3
        assert_equal [expr $output2+23] $output3
        assert_equal [expr $cmd2+1] $cmd3

        $rd close
    }

    test {CLIENT INFO cmds-processed stats for recursive command} {
        set info [r client info]
        set tot_cmd_before [get_field_in_client_info $info "tot-cmds"]
        r eval "redis.call('ping')" 0
        set info [r client info]
        set tot_cmd_after [get_field_in_client_info $info "tot-cmds"]

        # We executed 3 commands - EVAL, which in turn executed PING and finally CLIENT INFO
        assert_equal [expr $tot_cmd_before+3] $tot_cmd_after
    }

    test {CLIENT INFO read-events and pipeline-length stats} {
        # Use a fresh client so counters start from a known state
        set r2 [redis_client]

        # Baseline: the redis_client constructor issues some commands internally,
        # so capture the current state rather than assuming zeros.
        set info1 [$r2 client info]
        set re1 [get_field_in_client_info $info1 "read-events"]
        set plsum1 [get_field_in_client_info $info1 "avg-pipeline-len-sum"]
        set plcnt1 [get_field_in_client_info $info1 "avg-pipeline-len-cnt"]

        # Send 3 sequential (non-pipelined) commands
        $r2 ping
        $r2 ping
        $r2 ping

        set info2 [$r2 client info]
        set re2 [get_field_in_client_info $info2 "read-events"]
        set plsum2 [get_field_in_client_info $info2 "avg-pipeline-len-sum"]
        set plcnt2 [get_field_in_client_info $info2 "avg-pipeline-len-cnt"]

        # read-events should have increased (3 PINGs + the CLIENT INFO itself)
        assert_morethan_equal $re2 [expr {$re1 + 4}]

        # For sequential commands each batch has exactly 1 command,
        # so delta of sum should equal delta of cnt (average pipeline length = 1.0)
        set delta_sum [expr {$plsum2 - $plsum1}]
        set delta_cnt [expr {$plcnt2 - $plcnt1}]
        assert_morethan $delta_sum 0
        assert_equal $delta_sum $delta_cnt

        $r2 close
    }

    test {CLIENT INFO pipeline-length stats for pipelined commands} {
        set rd [redis_deferring_client]
        $rd client id
        set rd_id [$rd read]

        # Capture baseline from CLIENT LIST
        set info_list [r client list]
        set plsum1 [get_field_in_client_list $rd_id $info_list "avg-pipeline-len-sum"]
        set plcnt1 [get_field_in_client_list $rd_id $info_list "avg-pipeline-len-cnt"]

        # Send 5 pipelined commands without reading replies
        for {set i 0} {$i < 5} {incr i} {
            $rd ping
        }

        # Read all 5 replies to ensure they have been processed
        for {set i 0} {$i < 5} {incr i} {
            $rd read
        }

        set info_list [r client list]
        set plsum2 [get_field_in_client_list $rd_id $info_list "avg-pipeline-len-sum"]
        set plcnt2 [get_field_in_client_list $rd_id $info_list "avg-pipeline-len-cnt"]

        # All 5 commands must have been counted in the sum
        set delta_sum [expr {$plsum2 - $plsum1}]
        set delta_cnt [expr {$plcnt2 - $plcnt1}]
        assert_equal $delta_sum 5
        assert_morethan $delta_cnt 0
        assert_morethan_equal $delta_sum $delta_cnt

        $rd close
    }

    test {CLIENT KILL with illegal arguments} {
        assert_error "ERR wrong number of arguments for 'client|kill' command" {r client kill}
        assert_error "ERR syntax error*" {r client kill id 10 wrong_arg}

        assert_error "ERR *greater than 0*" {r client kill id str}
        assert_error "ERR *greater than 0*" {r client kill id -1}
        assert_error "ERR *greater than 0*" {r client kill id 0}

        assert_error "ERR Unknown client type*" {r client kill type wrong_type}

        assert_error "ERR No such user*" {r client kill user wrong_user}

        assert_error "ERR syntax error*" {r client kill skipme yes_or_no}

        assert_error "ERR *not an integer or out of range*" {r client kill maxage str}
        assert_error "ERR *not an integer or out of range*" {r client kill maxage 9999999999999999999}
        assert_error "ERR *greater than 0*" {r client kill maxage -1}
    }

    test {CLIENT KILL maxAGE will kill old clients} {
        # This test is very likely to do a false positive if the execute time
        # takes longer than the max age, so give it a few more chances. Go with
        # 3 retries of increasing sleep_time, i.e. start with 2s, then go 4s, 8s.
        set sleep_time 2
        for {set i 0} {$i < 3} {incr i} {
            set rd1 [redis_deferring_client]
            r debug sleep $sleep_time
            set rd2 [redis_deferring_client]
            r acl setuser dummy on nopass +ping
            $rd1 auth dummy ""
            $rd1 read
            $rd2 auth dummy ""
            $rd2 read

            # Should kill rd1 but not rd2
            set max_age [expr $sleep_time / 2]
            set res [r client kill user dummy maxage $max_age]
            if {$res == 1} {
                break
            } else {
                # Clean up and try again next time
                set sleep_time [expr $sleep_time * 2]
                $rd1 close
                $rd2 close
            }

        } ;# for

        if {$::verbose} { puts "CLIENT KILL maxAGE will kill old clients test attempts: $i" }
        assert_equal $res 1

        # rd2 should still be connected
        $rd2 ping
        assert_equal "PONG" [$rd2 read]

        $rd1 close
        $rd2 close
    } {0} {"needs:debug"}

    test {CLIENT KILL SKIPME YES/NO will kill all clients} {
        # Kill all clients except `me`
        set rd1 [redis_deferring_client]
        set rd2 [redis_deferring_client]
        set connected_clients [s connected_clients]
        assert {$connected_clients >= 3}
        set res [r client kill skipme yes]
        assert {$res == $connected_clients - 1}
        wait_for_condition 1000 10 {
            [s connected_clients] eq 1
        } else {
            fail "Can't kill all clients except the current one"
        }

        # Kill all clients, including `me`
        set rd3 [redis_deferring_client]
        set rd4 [redis_deferring_client]
        set connected_clients [s connected_clients]
        assert {$connected_clients == 3}
        set res [r client kill skipme no]
        assert_equal $res $connected_clients

        # After killing `me`, the first ping will throw an error
        assert_error "*I/O error*" {r ping}
        assert_equal "PONG" [r ping]

        $rd1 close
        $rd2 close
        $rd3 close
        $rd4 close
    }

    test {CLIENT command unhappy path coverage} {
        assert_error "ERR*wrong number of arguments*" {r client caching}
        assert_error "ERR*when the client is in tracking mode*" {r client caching maybe}
        assert_error "ERR*syntax*" {r client no-evict wrongInput}
        assert_error "ERR*syntax*" {r client reply wrongInput}
        assert_error "ERR*syntax*" {r client tracking wrongInput}
        assert_error "ERR*syntax*" {r client tracking on wrongInput}
        assert_error "ERR*when the client is in tracking mode*" {r client caching off}
        assert_error "ERR*when the client is in tracking mode*" {r client caching on}

        r CLIENT TRACKING ON optout
        assert_error "ERR*syntax*" {r client caching on}

        r CLIENT TRACKING off optout
        assert_error "ERR*when the client is in tracking mode*" {r client caching on}

        assert_error "ERR*No such*" {r client kill 000.123.321.567:0000}
        assert_error "ERR*No such*" {r client kill 127.0.0.1:}

        assert_error "ERR*timeout is not an integer*" {r client pause abc}
        assert_error "ERR timeout is negative" {r client pause -1}
    }

    test "CLIENT KILL close the client connection during bgsave" {
        # Start a slow bgsave, trigger an active fork.
        r flushall
        r set k v
        r config set rdb-key-save-delay 10000000
        r bgsave
        wait_for_condition 1000 10 {
            [s rdb_bgsave_in_progress] eq 1
        } else {
            fail "bgsave did not start in time"
        }

        # Kill (close) the connection
        r client kill skipme no

        # In the past, client connections needed to wait for bgsave
        # to end before actually closing, now they are closed immediately.
        assert_error "*I/O error*" {r ping} ;# get the error very quickly
        assert_equal "PONG" [r ping]

        # Make sure the bgsave is still in progress
        assert_equal [s rdb_bgsave_in_progress] 1

        # Stop the child before we proceed to the next test
        r config set rdb-key-save-delay 0
        r flushall
        wait_for_condition 1000 10 {
            [s rdb_bgsave_in_progress] eq 0
        } else {
            fail "bgsave did not stop in time"
        }
    } {} {needs:save}

    test "CLIENT REPLY OFF/ON: disable all commands reply" {
        set rd [redis_deferring_client]

        # These replies were silenced.
        $rd client reply off
        $rd ping pong
        $rd ping pong2

        $rd client reply on
        assert_equal {OK} [$rd read]
        $rd ping pong3
        assert_equal {pong3} [$rd read]

        $rd close
    }

    test "CLIENT REPLY SKIP: skip the next command reply" {
        set rd [redis_deferring_client]

        # The first pong reply was silenced.
        $rd client reply skip
        $rd ping pong

        $rd ping pong2
        assert_equal {pong2} [$rd read]

        $rd close
    }

    test "CLIENT REPLY ON: unset SKIP flag" {
        set rd [redis_deferring_client]

        $rd client reply skip
        $rd client reply on
        assert_equal {OK} [$rd read] ;# OK from CLIENT REPLY ON command

        $rd ping
        assert_equal {PONG} [$rd read]

        $rd close
    }

    test {MONITOR can log executed commands} {
        set rd [redis_deferring_client]
        $rd monitor
        assert_match {*OK*} [$rd read]
        r set foo bar
        r get foo
        set res [list [$rd read] [$rd read]]
        $rd close
        set _ $res
    } {*"set" "foo"*"get" "foo"*}

    test {MONITOR can log commands issued by the scripting engine} {
        set rd [redis_deferring_client]
        $rd monitor
        $rd read ;# Discard the OK
        r eval {redis.call('set',KEYS[1],ARGV[1])} 1 foo bar
        assert_match {*eval*} [$rd read]
        assert_match {*lua*"set"*"foo"*"bar"*} [$rd read]
        $rd close
    }

    test {MONITOR can log commands issued by functions} {
        r function load replace {#!lua name=test
            redis.register_function('test', function() return redis.call('set', 'foo', 'bar') end)
        }
        set rd [redis_deferring_client]
        $rd monitor
        $rd read ;# Discard the OK
        r fcall test 0
        assert_match {*fcall*test*} [$rd read]
        assert_match {*lua*"set"*"foo"*"bar"*} [$rd read]
        $rd close
    }

    test {MONITOR supports redacting command arguments} {
        set rd [redis_deferring_client]
        $rd monitor
        $rd read ; # Discard the OK

        r migrate [srv 0 host] [srv 0 port] key 9 5000
        r migrate [srv 0 host] [srv 0 port] key 9 5000 AUTH user
        r migrate [srv 0 host] [srv 0 port] key 9 5000 AUTH2 user password
        catch {r auth not-real} _
        catch {r auth not-real not-a-password} _
        
        assert_match {*"key"*"9"*"5000"*} [$rd read]
        assert_match {*"key"*"9"*"5000"*"(redacted)"*} [$rd read]
        assert_match {*"key"*"9"*"5000"*"(redacted)"*"(redacted)"*} [$rd read]
        assert_match {*"auth"*"(redacted)"*} [$rd read]
        assert_match {*"auth"*"(redacted)"*"(redacted)"*} [$rd read]

        foreach resp {3 2} {
            if {[lsearch $::denytags "resp3"] >= 0} {
                if {$resp == 3} {continue}
            } elseif {$::force_resp3} {
                if {$resp == 2} {continue}
            }
            catch {r hello $resp AUTH not-real not-a-password} _
            assert_match "*\"hello\"*\"$resp\"*\"AUTH\"*\"(redacted)\"*\"(redacted)\"*" [$rd read]
        }
        $rd close
    } {0} {needs:repl}

    test {MONITOR correctly handles multi-exec cases} {
        set rd [redis_deferring_client]
        $rd monitor
        $rd read ; # Discard the OK

        # Make sure multi-exec statements are ordered
        # correctly
        r multi
        r set foo bar
        r exec
        assert_match {*"multi"*} [$rd read]
        assert_match {*"set"*"foo"*"bar"*} [$rd read]
        assert_match {*"exec"*} [$rd read]

        # Make sure we close multi statements on errors
        r multi
        catch {r syntax error} _
        catch {r exec} _

        assert_match {*"multi"*} [$rd read]
        assert_match {*"exec"*} [$rd read]

        $rd close
    }
    
    test {MONITOR log blocked command only once} {
        
        # need to reconnect in order to reset the clients state
        reconnect
        
        set rd [redis_deferring_client]
        set bc [redis_deferring_client]
        r del mylist
        
        $rd monitor
        $rd read ; # Discard the OK
        
        $bc blpop mylist 0
        # make sure the blpop arrives first
        $bc flush
        after 100
        wait_for_blocked_clients_count 1
        r lpush mylist 1
        wait_for_blocked_clients_count 0
        r lpush mylist 2
        
        # we expect to see the blpop on the monitor first
        assert_match {*"blpop"*"mylist"*"0"*} [$rd read]
        
        # we scan out all the info commands on the monitor
        set monitor_output [$rd read]
        while { [string match {*"info"*} $monitor_output] } {
            set monitor_output [$rd read]
        }
        
        # we expect to locate the lpush right when the client was unblocked
        assert_match {*"lpush"*"mylist"*"1"*} $monitor_output
        
        # we scan out all the info commands
        set monitor_output [$rd read]
        while { [string match {*"info"*} $monitor_output] } {
            set monitor_output [$rd read]
        }
        
        # we expect to see the next lpush and not duplicate blpop command
        assert_match {*"lpush"*"mylist"*"2"*} $monitor_output
        
        $rd close
        $bc close
    }

    test {CLIENT GETNAME should return NIL if name is not assigned} {
        r client getname
    } {}

    test {CLIENT GETNAME check if name set correctly} {
        r client setname testName
        r client getName
    } {testName}

    test {CLIENT LIST shows empty fields for unassigned names} {
        r client list
    } {*name= *}

    test {CLIENT SETNAME does not accept spaces} {
        catch {r client setname "foo bar"} e
        set e
    } {ERR*}

    test {CLIENT SETNAME can assign a name to this connection} {
        assert_equal [r client setname myname] {OK}
        r client list
    } {*name=myname*}

    test {CLIENT SETNAME can change the name of an existing connection} {
        assert_equal [r client setname someothername] {OK}
        r client list
    } {*name=someothername*}

    test {After CLIENT SETNAME, connection can still be closed} {
        set rd [redis_deferring_client]
        $rd client setname foobar
        assert_equal [$rd read] "OK"
        assert_match {*foobar*} [r client list]
        $rd close
        # Now the client should no longer be listed
        wait_for_condition 50 100 {
            [string match {*foobar*} [r client list]] == 0
        } else {
            fail "Client still listed in CLIENT LIST after SETNAME."
        }
    }

    test {CLIENT SETINFO can set a library name to this connection} {
        r CLIENT SETINFO lib-name redis.py
        r CLIENT SETINFO lib-ver 1.2.3
        r client info
    } {*lib-name=redis.py lib-ver=1.2.3*}

    test {CLIENT SETINFO invalid args} {
        assert_error {*wrong number of arguments*} {r CLIENT SETINFO lib-name}
        assert_error {*cannot contain spaces*} {r CLIENT SETINFO lib-name "redis py"}
        assert_error {*newlines*} {r CLIENT SETINFO lib-name "redis.py\n"}
        assert_error {*Unrecognized*} {r CLIENT SETINFO badger hamster}
        # test that all of these didn't affect the previously set values
        r client info
    } {*lib-name=redis.py lib-ver=1.2.3*}

    test {RESET does NOT clean library name} {
        r reset
        r client info
    } {*lib-name=redis.py*} {needs:reset}

    test {CLIENT SETINFO can clear library name} {
        r CLIENT SETINFO lib-name ""
        r client info
    } {*lib-name= *}

    test {CONFIG save params special case handled properly} {
        # No "save" keyword - defaults should apply
        start_server {config "minimal.conf"} {
            assert_match [r config get save] {save {3600 1 300 100 60 10000}}
        }

        # First "save" keyword overrides hard coded defaults
        start_server {config "minimal.conf" overrides {save {100 100}}} {
            # Defaults
            assert_match [r config get save] {save {100 100}}
        }

        # First "save" keyword appends default from config file
        start_server {config "default.conf" overrides {save {900 1}} args {--save 100 100}} {
            assert_match [r config get save] {save {900 1 100 100}}
        }

        # Empty "save" keyword resets all
        start_server {config "default.conf" overrides {save {900 1}} args {--save {}}} {
            assert_match [r config get save] {save {}}
        }
    } {} {external:skip}

    test {CONFIG save rules accumulate after nested includes} {
        set leaf_file [file normalize [tmpfile save-leaf.conf]]
        set fd [open $leaf_file w]
        puts $fd {save 100 1}
        close $fd
        set include_file [file normalize [tmpfile save-include.conf]]
        set fd [open $include_file w]
        puts $fd "include \"$leaf_file\""
        puts $fd {save 200 2}
        close $fd

        start_server [list config minimal.conf config_lines [list save {50 0} include "\"$include_file\"" save {300 3} save {400 4}]] {
            assert_equal {50 0 100 1 200 2 300 3 400 4} [lindex [r config get save] 1]

            # Leaving the outermost load must restore runtime replacement semantics.
            r config set save {500 5 600 6}
            assert_equal {500 5 600 6} [lindex [r config get save] 1]
            r config set save ""
            assert_equal {} [lindex [r config get save] 1]
        }
    } {} {external:skip}

    if {[s arch_bits] == 64} {
        test {CONFIG REWRITE preserves narrowed included save counts after parent rules} {
            set include_file [file normalize [tmpfile save-narrowed.conf]]
            set fd [open $include_file w]
            puts $fd {save 100 2147483648}
            close $fd
            start_server [list config minimal.conf overrides {bind 127.0.0.1} config_lines [list include "\"$include_file\"" save {200 2}]] {
                set expected {100 -2147483648 200 2}
                assert_equal $expected [lindex [r config get save] 1]
                assert_error {*timeout*} {r config set save {300 3} timeout -1}
                assert_equal $expected [lindex [r config get save] 1]

                set sockfd [socket -server {apply {{chan addr port} {close $chan}}} -myaddr 127.0.0.1 0]
                set used_port [lindex [fconfigure $sockfd -sockname] 2]
                assert_error {*Unable to listen on this port*} {r config set save {300 3} port $used_port}
                close $sockfd
                assert_equal $expected [lindex [r config get save] 1]
                assert_equal PONG [r ping]
                r config rewrite
                assert_no_match {*save 100 -2147483648*} [read_file [srv 0 config_file]]
                restart_server 0 true false
                assert_equal $expected [lindex [r config get save] 1]
            }
        } {} {external:skip}
    }

    test {CONFIG sanity} {
        # Do CONFIG GET, CONFIG SET and then CONFIG GET again
        # Skip immutable configs, one with no get, and other complicated configs
        set skip_configs {
            config-rewrite-source-aware
            rdbchecksum
            daemonize
            tcp-backlog
            always-show-logo
            syslog-enabled
            cluster-enabled
            disable-thp
            aclfile
            unixsocket
            pidfile
            syslog-ident
            appendfilename
            appenddirname
            backupdirname
            preload-file
            supervised
            syslog-facility
            databases
            io-threads
            logfile
            unixsocketperm
            replicaof
            slaveof
            requirepass
            server-cpulist
            bio-cpulist
            aof-rewrite-cpulist
            bgsave-cpulist
            server_cpulist
            bio_cpulist
            aof_rewrite_cpulist
            bgsave_cpulist
            set-proc-title
            cluster-config-file
            cluster-port
            oom-score-adj
            oom-score-adj-values
            enable-protected-configs
            enable-debug-command
            enable-module-command
            dbfilename
            logfile
            dir
            socket-mark-id
            req-res-logfile
            client-default-resp
            vset-force-single-threaded-execution
            repl-compression
            io-threads-client-types
        }

        if {!$::tls} {
            append skip_configs {
                tls-prefer-server-ciphers
                tls-session-cache-timeout
                tls-session-cache-size
                tls-session-caching
                tls-cert-file
                tls-key-file
                tls-client-cert-file
                tls-client-key-file
                tls-dh-params-file
                tls-ca-cert-file
                tls-ca-cert-dir
                tls-protocols
                tls-ciphers
                tls-ciphersuites
                tls-groups
                tls-port
            }
        }

        set configs {}
        foreach {k v} [r config get *] {
            if {[lsearch $skip_configs $k] != -1} {
                continue
            }
            dict set configs $k $v
            # try to set the config to the same value it already has
            r config set $k $v
        }

        set newconfigs {}
        foreach {k v} [r config get *] {
            if {[lsearch $skip_configs $k] != -1} {
                continue
            }
            dict set newconfigs $k $v
        }

        dict for {k v} $configs {
            set vv [dict get $newconfigs $k]
            if {$v != $vv} {
                fail "config $k mismatch, expecting $v but got $vv"
            }

        }
    }

    # Do a force-all config rewrite and make sure we're able to parse
    # it.
    test {CONFIG REWRITE sanity} {
        # Capture state of config before
        set configs {}
        foreach {k v} [r config get *] {
            dict set configs $k $v
        }

        # Rewrite entire configuration, restart and confirm the
        # server is able to parse it and start.
        assert_equal [r debug config-rewrite-force-all] "OK"
        restart_server 0 true false
        wait_done_loading r

        # Verify no changes were introduced
        dict for {k v} $configs {
            assert_equal $v [lindex [r config get $k] 1]
        }
    } {} {external:skip}

    test {CONFIG REWRITE handles save and shutdown properly} {
        r config set save "3600 1 300 100 60 10000"
        r config set shutdown-on-sigterm "nosave now"
        r config set shutdown-on-sigint "save"
        r config rewrite
        restart_server 0 true false
        assert_equal [r config get save] {save {3600 1 300 100 60 10000}}
        assert_equal [r config get shutdown-on-sigterm] {shutdown-on-sigterm {nosave now}}
        assert_equal [r config get shutdown-on-sigint] {shutdown-on-sigint save}

        r config set save ""
        r config set shutdown-on-sigterm "default"
        r config rewrite
        restart_server 0 true false
        assert_equal [r config get save] {save {}}
        assert_equal [r config get shutdown-on-sigterm] {shutdown-on-sigterm default}

        start_server {config "minimal.conf"} {
            assert_equal [r config get save] {save {3600 1 300 100 60 10000}}
            r config set save ""
            r config rewrite
            restart_server 0 true false
            assert_equal [r config get save] {save {}}
        }
    } {} {external:skip}

    test {CONFIG SET save clamps values above target bounds} {
        set orig_save [lindex [r config get save] 1]

        # Valid boundaries up to INT_MAX
        assert_equal [r config set save "60 0"] "OK"
        assert_equal [r config get save] {save {60 0}}
        assert_equal [r config set save "60 2147483647"] "OK"
        assert_equal [r config get save] {save {60 2147483647}}

        # Values above INT_MAX or overflowing strtoll clamp to INT_MAX instead of truncating negative
        foreach overflow_changes {
            "60 2147483648"
            "60 4294967297"
            "60 99999999999999999999999999"
        } {
            assert_equal [r config set save $overflow_changes] "OK"
            assert_equal [r config get save] {save {60 2147483647}}
        }

        # Overflowing seconds clamps to LONG_MAX
        set long_max [expr {[s arch_bits] == 32 ? 2147483647 : 9223372036854775807}]
        assert_equal [r config set save "99999999999999999999999999 1"] "OK"
        assert_equal [r config get save] [list save [list $long_max 1]]

        # Invalid negative or zero-second values must be rejected and preserve previous config
        assert_equal [r config set save "60 100"] "OK"
        foreach bad_val {
            "60 -1"
            "0 1"
            "60 -99999999999999999999999999"
            "-99999999999999999999999999 1"
        } {
            assert_error {*Invalid save parameters*} {r config set save $bad_val}
            assert_equal [r config get save] {save {60 100}}
        }

        assert_equal [r config set save $orig_save] "OK"
    }

    test {CONFIG REWRITE preserves clamped save parameters} {
        set orig_save [lindex [r config get save] 1]
        assert_equal [r config set save "60 2147483648"] "OK"
        assert_equal [r config rewrite] "OK"
        restart_server 0 true false
        assert_equal [r config get save] {save {60 2147483647}}
        assert_equal [r config set save $orig_save] "OK"
        assert_equal [r config rewrite] "OK"
    } {} {external:skip}
    
    test {CONFIG SET with multiple args} {
        set some_configs {maxmemory 10000001 repl-backlog-size 10000002 save {3000 5} backup-sealed-ttl 10000003}

        # Backup
        set backups {}
        foreach c [dict keys $some_configs] {
            lappend backups $c [lindex [r config get $c] 1]
        }

        # multi config set and verify
        assert_equal [eval "r config set $some_configs"] "OK"
        dict for {c val} $some_configs {
            assert_equal [lindex [r config get $c] 1] $val
        }

        # Restore backup
        assert_equal [eval "r config set $backups"] "OK"
    }

    test {CONFIG SET rollback on set error} {
        # This test passes an invalid percent value to maxmemory-clients which should cause an
        # input verification failure during the "set" phase before trying to apply the 
        # configuration. We want to make sure the correct failure happens and everything
        # is rolled back.
        # backup maxmemory config
        set mm_backup [lindex [r config get maxmemory] 1]
        set mmc_backup [lindex [r config get maxmemory-clients] 1]
        set qbl_backup [lindex [r config get client-query-buffer-limit] 1]
        # Set some value to maxmemory
        assert_equal [r config set maxmemory 10000002] "OK"
        # Set another value to maxmeory together with another invalid config
        assert_error "ERR CONFIG SET failed (possibly related to argument 'maxmemory-clients') - percentage argument must be less or equal to 100" {
            r config set maxmemory 10000001 maxmemory-clients 200% client-query-buffer-limit invalid
        }
        # Validate we rolled back to original values
        assert_equal [lindex [r config get maxmemory] 1] 10000002
        assert_equal [lindex [r config get maxmemory-clients] 1] $mmc_backup
        assert_equal [lindex [r config get client-query-buffer-limit] 1] $qbl_backup
        # Make sure we revert back to the previous maxmemory
        assert_equal [r config set maxmemory $mm_backup] "OK"
    }

    test {CONFIG SET rollback on apply error} {
        # This test tries to configure a used port number in redis. This is expected
        # to pass the `CONFIG SET` validity checking implementation but fail on 
        # actual "apply" of the setting. This will validate that after an "apply"
        # failure we rollback to the previous values.
        proc dummy_accept {chan addr port} {}

        set some_configs {maxmemory 10000001 port 0 client-query-buffer-limit 10m}

        # On Linux we also set the oom score adj which has an apply function. This is
        # used to verify that even successful applies are rolled back if some other
        # config's apply fails.
        set oom_adj_avail [expr {!$::external && [exec uname] == "Linux"}]
        if {$oom_adj_avail} {
            proc get_oom_score_adj {} {
                set pid [srv 0 pid]
                set fd [open "/proc/$pid/oom_score_adj" "r"]
                set val [gets $fd]
                close $fd
                return $val
            }
            set some_configs [linsert $some_configs 0 oom-score-adj yes oom-score-adj-values {1 1 1}]
            set read_oom_adj [get_oom_score_adj]
        }

        # Backup
        set backups {}
        foreach c [dict keys $some_configs] {
            lappend backups $c [lindex [r config get $c] 1]
        }

        set used_port [find_available_port $::baseport $::portcount]
        dict set some_configs port $used_port

        # Run a dummy server on used_port so we know we can't configure redis to 
        # use it. It's ok for this to fail because that means used_port is invalid 
        # anyway
        catch {set sockfd [socket -server dummy_accept -myaddr 127.0.0.1 $used_port]} e
        if {$::verbose} { puts "dummy_accept: $e" }

        # Try to listen on the used port, pass some more configs to make sure the
        # returned failure message is for the first bad config and everything is rolled back.
        assert_error "ERR CONFIG SET failed (possibly related to argument 'port') - Unable to listen on this port*" {
            eval "r config set $some_configs"
        }

        # Make sure we reverted back to previous configs
        dict for {conf val} $backups {
            assert_equal [lindex [r config get $conf] 1] $val
        }

        if {$oom_adj_avail} {
            assert_equal [get_oom_score_adj] $read_oom_adj
        }

        # Make sure we can still communicate with the server (on the original port)
        set r1 [redis_client]
        assert_equal [$r1 ping] "PONG"
        $r1 close
        close $sockfd
    }

    test {CONFIG SET duplicate configs} {
        assert_error "ERR *duplicate*" {r config set maxmemory 10000001 maxmemory 10000002}
        assert_error "ERR *duplicate*" {r config set busy-reply-threshold 100 lua-time-limit 200}
    }

    test {CONFIG SET set immutable} {
        assert_error "ERR *immutable*" {r config set daemonize yes}
    }

    test {CONFIG GET hidden configs} {
        set hidden_config "key-load-delay"

        # When we use a pattern we shouldn't get the hidden config
        assert {![dict exists [r config get *] $hidden_config]}

        # When we explicitly request the hidden config we should get it
        assert {[dict exists [r config get $hidden_config] "$hidden_config"]}
    }

    test {CONFIG GET multiple args} {
        set res [r config get maxmemory maxmemory* bind *of backup*]
        
        # Verify there are no duplicates in the result
        assert_equal [expr [llength [dict keys $res]]*2] [llength $res]
        
        # Verify we got both name and alias in result
        assert {[dict exists $res slaveof] && [dict exists $res replicaof]}  

        # Verify pattern found multiple maxmemory* configs
        assert {[dict exists $res maxmemory] && [dict exists $res maxmemory-samples] && [dict exists $res maxmemory-clients]}  

        # Verify pattern found backup configs
        assert {[dict exists $res backupdirname] && [dict exists $res backup-sealed-ttl]}

        # Verify we also got the explicit config
        assert {[dict exists $res bind]}  
    }

    test {redis-server command line arguments - error cases} {
        # Take '--invalid' as the option.
        catch {exec src/redis-server --invalid} err
        assert_match {*Bad directive or wrong number of arguments*} $err

        catch {exec src/redis-server --port} err
        assert_match {*'port'*wrong number of arguments*} $err

        catch {exec src/redis-server --port 6380 --loglevel} err
        assert_match {*'loglevel'*wrong number of arguments*} $err

        # Take `6379` and `6380` as the port option value.
        catch {exec src/redis-server --port 6379 6380} err
        assert_match {*'port "6379" "6380"'*wrong number of arguments*} $err

        # Take `--loglevel` and `verbose` as the port option value.
        catch {exec src/redis-server --port --loglevel verbose} err
        assert_match {*'port "--loglevel" "verbose"'*wrong number of arguments*} $err

        # Take `--bla` as the port option value.
        catch {exec src/redis-server --port --bla --loglevel verbose} err
        assert_match {*'port "--bla"'*argument couldn't be parsed into an integer*} $err

        # Take `--bla` as the loglevel option value.
        catch {exec src/redis-server --logfile --my--log--file --loglevel --bla} err
        assert_match {*'loglevel "--bla"'*argument(s) must be one of the following*} $err

        # Using MULTI_ARG's own check, empty option value
        catch {exec src/redis-server --shutdown-on-sigint} err
        assert_match {*'shutdown-on-sigint'*argument(s) must be one of the following*} $err
        catch {exec src/redis-server --shutdown-on-sigint "now force" --shutdown-on-sigterm} err
        assert_match {*'shutdown-on-sigterm'*argument(s) must be one of the following*} $err

        # Something like `redis-server --some-config --config-value1 --config-value2 --loglevel debug` would break,
        # because if you want to pass a value to a config starting with `--`, it can only be a single value.
        catch {exec src/redis-server --replicaof 127.0.0.1 abc} err
        assert_match {*'replicaof "127.0.0.1" "abc"'*Invalid master port*} $err
        catch {exec src/redis-server --replicaof --127.0.0.1 abc} err
        assert_match {*'replicaof "--127.0.0.1" "abc"'*Invalid master port*} $err
        catch {exec src/redis-server --replicaof --127.0.0.1 --abc} err
        assert_match {*'replicaof "--127.0.0.1"'*wrong number of arguments*} $err
    } {} {external:skip}

    test {redis-server command line arguments - allow passing option name and option value in the same arg} {
        start_server {config "default.conf" args {"--maxmemory 700mb" "--maxmemory-policy volatile-lru"}} {
            assert_match [r config get maxmemory] {maxmemory 734003200}
            assert_match [r config get maxmemory-policy] {maxmemory-policy volatile-lru}
        }
    } {} {external:skip}

    test {redis-server command line arguments - wrong usage that we support anyway} {
        start_server {config "default.conf" args {loglevel verbose "--maxmemory '700mb'" "--maxmemory-policy 'volatile-lru'"}} {
            assert_match [r config get loglevel] {loglevel verbose}
            assert_match [r config get maxmemory] {maxmemory 734003200}
            assert_match [r config get maxmemory-policy] {maxmemory-policy volatile-lru}
        }
    } {} {external:skip}

    test {redis-server command line arguments - allow option value to use the `--` prefix} {
        start_server {config "default.conf" args {--proc-title-template --my--title--template --loglevel verbose}} {
            assert_match [r config get proc-title-template] {proc-title-template --my--title--template}
            assert_match [r config get loglevel] {loglevel verbose}
        }
    } {} {external:skip}

    test {redis-server command line arguments - option name and option value in the same arg and `--` prefix} {
        start_server {config "default.conf" args {"--proc-title-template --my--title--template" "--loglevel verbose"}} {
            assert_match [r config get proc-title-template] {proc-title-template --my--title--template}
            assert_match [r config get loglevel] {loglevel verbose}
        }
    } {} {external:skip}

    test {redis-server command line arguments - save with empty input} {
        start_server {config "default.conf" args {--save --loglevel verbose}} {
            assert_match [r config get save] {save {}}
            assert_match [r config get loglevel] {loglevel verbose}
        }

        start_server {config "default.conf" args {--loglevel verbose --save}} {
            assert_match [r config get save] {save {}}
            assert_match [r config get loglevel] {loglevel verbose}
        }

        start_server {config "default.conf" args {--save {} --loglevel verbose}} {
            assert_match [r config get save] {save {}}
            assert_match [r config get loglevel] {loglevel verbose}
        }

        start_server {config "default.conf" args {--loglevel verbose --save {}}} {
            assert_match [r config get save] {save {}}
            assert_match [r config get loglevel] {loglevel verbose}
        }

        start_server {config "default.conf" args {--proc-title-template --save --save {} --loglevel verbose}} {
            assert_match [r config get proc-title-template] {proc-title-template --save}
            assert_match [r config get save] {save {}}
            assert_match [r config get loglevel] {loglevel verbose}
        }

    } {} {external:skip}

    test {redis-server command line arguments - take one bulk string with spaces for MULTI_ARG configs parsing} {
        start_server {config "default.conf" args {--shutdown-on-sigint nosave force now --shutdown-on-sigterm "nosave force"}} {
            assert_match [r config get shutdown-on-sigint] {shutdown-on-sigint {nosave now force}}
            assert_match [r config get shutdown-on-sigterm] {shutdown-on-sigterm {nosave force}}
        }
    } {} {external:skip}

    # Config file at this point is at a weird state, and includes all
    # known keywords. Might be a good idea to avoid adding tests here.
}

start_server {tags {"introspection external:skip"} overrides {enable-protected-configs {no} enable-debug-command {no}}} {
    test {cannot modify protected configuration - no} {
        assert_error "ERR *protected*" {r config set dir somedir}
        assert_error "ERR *DEBUG command not allowed*" {r DEBUG HELP}
    } {} {needs:debug}
}

start_server {config "minimal.conf" tags {"introspection external:skip"} overrides {protected-mode {no} enable-protected-configs {local} enable-debug-command {local}}} {
    test {cannot modify protected configuration - local} {
        # verify that for local connection it doesn't error
        r config set dbfilename somename
        r DEBUG HELP

        # Get a non-loopback address of this instance for this test.
        set myaddr [get_nonloopback_addr]
        if {$myaddr != "" && ![string match {127.*} $myaddr]} {
            # Non-loopback client should fail
            set r2 [get_nonloopback_client]
            assert_error "ERR *protected*" {$r2 config set dir somedir}
            assert_error "ERR *DEBUG command not allowed*" {$r2 DEBUG HELP}
        }
    } {} {needs:debug}
}

test {config during loading} {
    start_server [list overrides [list key-load-delay 50 loading-process-events-interval-bytes 1024 rdbcompression no save "900 1"]] {
        # create a big rdb that will take long to load. it is important
        # for keys to be big since the server processes events only once in 2mb.
        # 100mb of rdb, 100k keys will load in more than 5 seconds
        r debug populate 100000 key 1000

        restart_server 0 false false

        # make sure it's still loading
        assert_equal [s loading] 1

        # verify some configs are allowed during loading
        r config set loglevel debug
        assert_equal [lindex [r config get loglevel] 1] debug

        # verify some configs are forbidden during loading
        assert_error {LOADING*} {r config set dir asdf}

        # make sure it's still loading
        assert_equal [s loading] 1

        # no need to keep waiting for loading to complete
        exec kill [srv 0 pid]
    }
} {} {external:skip}

test {CONFIG REWRITE handles rename-command properly} {
    start_server {tags {"introspection"} overrides {rename-command {flushdb badger}}} {
        assert_error {ERR unknown command*} {r flushdb}

        r config rewrite
        restart_server 0 true false

        assert_error {ERR unknown command*} {r flushdb}
    }
} {} {external:skip}

test {CONFIG REWRITE handles alias config properly} {
    start_server {tags {"introspection"} overrides {hash-max-listpack-entries 20 hash-max-ziplist-entries 21}} {
        assert_equal [r config get hash-max-listpack-entries] {hash-max-listpack-entries 21}
        assert_equal [r config get hash-max-ziplist-entries] {hash-max-ziplist-entries 21}
        r config set hash-max-listpack-entries 100

        r config rewrite
        restart_server 0 true false

        assert_equal [r config get hash-max-listpack-entries] {hash-max-listpack-entries 100}
    }
    # test the order doesn't matter
    start_server {tags {"introspection"} overrides {hash-max-ziplist-entries 20 hash-max-listpack-entries 21}} {
        assert_equal [r config get hash-max-listpack-entries] {hash-max-listpack-entries 21}
        assert_equal [r config get hash-max-ziplist-entries] {hash-max-ziplist-entries 21}
        r config set hash-max-listpack-entries 100

        r config rewrite
        restart_server 0 true false

        assert_equal [r config get hash-max-listpack-entries] {hash-max-listpack-entries 100}
    }
} {} {external:skip}

test {CONFIG REWRITE preserves legacy behavior by default} {
    set include_file [file normalize [tmpfile config-rewrite-legacy-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory 64mb}
    close $fd

    start_server [list tags {external:skip} config_lines [list include "\"$include_file\""] args {--timeout 13}] {
        assert_equal no [lindex [r config get config-rewrite-source-aware] 1]
        assert_error {ERR *immutable config*} {r config set config-rewrite-source-aware yes}

        # Legacy rewrite still persists CLI values and copies unchanged include
        # values into the main file.
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 1 [regexp -line {^timeout 13$} $contents]
        assert_equal 1 [regexp -line {^maxmemory 64mb$} $contents]

        # The disabled mode must not depend on rereading included files.
        file delete $include_file
        assert_equal OK [r config rewrite]
    }
} {} {external:skip}

test {CONFIG REWRITE preserves legacy inline ACL serialization by default} {
    set include_file [file normalize [tmpfile config-rewrite-legacy-users.conf]]
    set fd [open $include_file w]
    puts $fd {user include-user on nopass ~* +@all}
    close $fd

    start_server [list tags {external:skip} config_lines [list include "\"$include_file\""] \
        args {--user cli-user on nopass ~* +@all}] {
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 1 [regexp -line {^user include-user } $contents]
        assert_equal 1 [regexp -line {^user cli-user } $contents]
    }
} {} {external:skip}

test {CONFIG REWRITE compares main-file values and preserves equivalent syntax} {
    # A changed MAIN value is persisted, while an unchanged value keeps its
    # original file spelling.
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list maxmemory "\"64mb\""]] {
        set config_file [srv 0 config_file]
        r config rewrite
        set contents [read_file $config_file]
        assert_equal 1 [regexp -line {^maxmemory "64mb"$} $contents]

        r config set maxmemory 128mb
        r config rewrite
        set contents [read_file $config_file]
        assert_equal 1 [regexp -line {^maxmemory 128mb$} $contents]
        # A -> B -> A still needs a rewrite, even though the final value
        # equals the startup value.
        r config set maxmemory 64mb
        r config rewrite
        set contents [read_file $config_file]
        assert_equal 1 [regexp -line {^maxmemory 64mb$} $contents]
        r config set maxmemory 128mb
        r config rewrite

        # Equivalent file syntax compares equal and keeps its spelling.
        set contents [read_file $config_file]
        set fd [open $config_file w]
        puts -nonewline $fd [string map {{maxmemory 128mb} {maxmemory 131072kb}} $contents]
        close $fd
        r config rewrite
        set contents [read_file $config_file]
        assert_equal 1 [regexp -line {^maxmemory 131072kb$} $contents]
        restart_server 0 true false
        assert_equal 134217728 [lindex [r config get maxmemory] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE does not persist CLI values, including after CONFIG SET} {
    # CLI remains the startup override, even after CONFIG SET changes memory.
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list maxmemory 64mb] args {--maxmemory 128mb}] {
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        # CLI overrides remain on the startup command and are not persisted.
        assert_equal 1 [regexp -line {^maxmemory 64mb$} $contents]
        # A failed update must not disturb the CLI source either.
        assert_error {*} {r config set maxmemory 256mb maxmemory-policy invalid}
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 1 [regexp -line {^maxmemory 64mb$} $contents]
        r config set maxmemory 256mb
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 1 [regexp -line {^maxmemory 64mb$} $contents]
        restart_server 0 true false
        assert_equal 67108864 [lindex [r config get maxmemory] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE skips unchanged include values and persists changed values after include} {
    # An unchanged include value is not copied; a changed value is written
    # after the include so it wins on restart.
    set include_file [file normalize [tmpfile config-rewrite-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory 64mb}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        # maxmemory is not changed during running
        set config_file [srv 0 config_file]
        r config rewrite
        set contents [read_file $config_file]
        assert_equal 0 [regexp -line {^maxmemory } $contents]

        r config set maxmemory 128mb
        r config rewrite
        set contents [read_file $config_file]
        assert_equal 1 [regexp -line {^maxmemory 128mb$} $contents]
        assert {[string last "include \"$include_file\"" $contents] < [string last {maxmemory 128mb} $contents]}
        restart_server 0 true false
        assert_equal 134217728 [lindex [r config get maxmemory] 1]
        set include_contents [read_file $include_file]
        assert_equal "maxmemory 64mb\n" $include_contents
    }
} {} {external:skip}

test {CONFIG REWRITE rereads include values from disk} {
    # The comparison baseline is the file's current value at rewrite time.
    set include_file [file normalize [tmpfile config-rewrite-reread-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory 64mb}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        r config set maxmemory 128mb
        # change the maxmemory in include file
        set fd [open $include_file w]
        puts $fd {maxmemory 128mb}
        close $fd
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        # The effective value on disk now matches memory, so don't copy it.
        assert_equal 0 [regexp -line {^maxmemory } $contents]
    }
} {} {external:skip}

test {CONFIG REWRITE treats the load directory as literal for wildcard includes} {
    set root_dir [file normalize [tmpdir config-rewrite-glob-dir]]
    set include_dir [file join $root_dir {redis[1]*?}]
    set other_dir [file join $root_dir redis1-other]
    foreach {dir value} [list $include_dir 64mb $other_dir 128mb] {
        file mkdir $dir
        set fd [open [file join $dir extra.conf] w]
        puts $fd "maxmemory $value"
        close $fd
    }

    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} \
        config_lines [list dir "\"$include_dir\"" include {extra*.conf}]] {
        # Only the include argument supplies wildcards. The directory name
        # must not redirect the baseline lookup to redis1-other.
        assert_equal 67108864 [lindex [r config get maxmemory] 1]
        r config rewrite
        assert_equal 0 [regexp -line {^maxmemory } [read_file [srv 0 config_file]]]

        # An actual wildcard include may have no matches, just as at startup.
        file delete [file join $include_dir extra.conf]
        assert_equal OK [r config rewrite]
    }
} {} {external:skip}

test {CONFIG REWRITE recreates a missing main config file} {
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list maxmemory 64mb]] {
        set config_file [srv 0 config_file]
        r config set maxmemory 128mb
        file delete $config_file

        r config rewrite
        assert {[file exists $config_file]}
        set contents [read_file $config_file]
        assert_equal 1 [regexp -line {^maxmemory 128mb$} $contents]

        restart_server 0 true false
        assert_equal 134217728 [lindex [r config get maxmemory] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE skips CLI includes and following CLI options} {
    set include_file [file normalize [tmpfile config-rewrite-cli-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory 64mb}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list maxmemory 32mb timeout 0] \
        args [list --maxmemory 128mb --include $include_file --timeout 13]] {
        # The included file applies at its position in the CLI stream; the
        # later timeout argument remains a CLI override.
        assert_equal 67108864 [lindex [r config get maxmemory] 1]
        assert_equal 13 [lindex [r config get timeout] 1]
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        # Both the CLI include and options after it are CLI-controlled; keep
        # the main file's original values instead of copying either source.
        assert_equal 1 [regexp -line {^maxmemory 32mb$} $contents]
        assert_equal 1 [regexp -line {^timeout 0$} $contents]
        assert_equal 0 [regexp -line {^maxmemory 64mb$} $contents]
        assert_equal 0 [regexp -line {^timeout 13$} $contents]

        # Runtime changes to CLI-controlled values remain in memory, but are
        # not written to the main file because the startup arguments win again.
        r config set maxmemory 96mb
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 1 [regexp -line {^maxmemory 32mb$} $contents]
        assert_equal 0 [regexp -line {^maxmemory 96mb$} $contents]
        assert_equal 100663296 [lindex [r config get maxmemory] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE skips config values supplied directly through stdin} {
    set stdin_file [file normalize [tmpfile config-rewrite-stdin-direct.conf]]
    set fd [open $stdin_file w]
    puts $fd {maxmemory 64mb}
    close $fd

    set port [find_available_port $::baseport $::portcount]
    set dir [tmpdir config-rewrite-stdin-direct]
    set config_file [file normalize [tmpfile config-rewrite-stdin-direct-main.conf]]
    set fd [open $config_file w]
    # No trailing newline: stdin starts immediately after this file's bytes.
    puts -nonewline $fd "bind 127.0.0.1\ndir $dir"
    close $fd
    set log_file [file normalize [tmpfile config-rewrite-stdin-direct-server.log]]

    set client ""
    set test_error [catch {
        exec src/redis-server $config_file --config-rewrite-source-aware yes --port $port --daemonize yes --logfile $log_file - < $stdin_file
        wait_for_condition 100 50 {
            [count_message_lines $log_file "Ready to accept"] > 0
        } else {
            fail "Server did not start; log: $log_file"
        }
        set client [redis 127.0.0.1 $port 0 0]
        # maxmemory config from stdin_file
        assert_equal 67108864 [lindex [$client config get maxmemory] 1]

        $client config rewrite
        set contents [read_file $config_file]
        # A stdin-only option must not be introduced into the main file.
        assert_equal 0 [regexp -line {^maxmemory } $contents]
    } test_error]
    catch {$client shutdown nosave}
    catch {$client close}
    if {$test_error} {
        error $test_error
    }
} {} {external:skip}

test {CONFIG REWRITE skips include values supplied through stdin} {
    set include_file [file normalize [tmpfile config-rewrite-stdin-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory 64mb}
    close $fd

    set stdin_file [file normalize [tmpfile config-rewrite-stdin.conf]]
    set fd [open $stdin_file w]
    puts $fd "include \"$include_file\""
    close $fd

    set port [find_available_port $::baseport $::portcount]
    set dir [tmpdir config-rewrite-stdin]
    set config_file [file normalize [tmpfile config-rewrite-stdin-main.conf]]
    set fd [open $config_file w]
    puts $fd "bind 127.0.0.1\ndir $dir\nmaxmemory 32mb"
    close $fd
    set log_file [file normalize [tmpfile config-rewrite-stdin-server.log]]

    set client ""
    set test_error [catch {
        exec src/redis-server $config_file --config-rewrite-source-aware yes --port $port --daemonize yes --logfile $log_file - < $stdin_file
        wait_for_condition 100 50 {
            [count_message_lines $log_file "Ready to accept"] > 0
        } else {
            fail "Server did not start; log: $log_file"
        }
        set client [redis 127.0.0.1 $port 0 0]
        # maxmemory config from stdin include file
        assert_equal 67108864 [lindex [$client config get maxmemory] 1]

        # The stdin include overrides the main file at startup, but rewrite
        # must not copy that CLI-supplied value into the main file.
        $client config rewrite
        set contents [read_file $config_file]
        assert_equal 1 [regexp -line {^maxmemory 32mb$} $contents]
        assert_equal 0 [regexp -line {^maxmemory 64mb$} $contents]
    } test_error]
    catch {$client shutdown nosave}
    catch {$client close}
    if {$test_error} {
        error $test_error
    }
} {} {external:skip}

test {CONFIG REWRITE persists a default value overriding an include} {
    # Persisting the default is necessary to override the non-default include.
    set include_file [file normalize [tmpfile config-rewrite-default-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory 64mb}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        r config set maxmemory 0
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 1 [regexp -line {^maxmemory 0$} $contents]
        restart_server 0 true false
        # On 32-bit builds, startup replaces maxmemory 0 with a 3 GB safety limit.
        set expected_maxmemory [expr {[s arch_bits] == 32 ? 3072 * 1024 * 1024 : 0}]
        assert_equal $expected_maxmemory [lindex [r config get maxmemory] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE persists default and empty values overriding includes} {
    # A callback must emit an explicit override when removing an included
    # value would otherwise let it take effect again on restart.
    set include_file [file normalize [tmpfile config-rewrite-empty-include.conf]]
    set fd [open $include_file w]
    puts $fd {bind 127.0.0.1}
    puts $fd {replicaof 127.0.0.1 1}
    puts $fd {replica-announce-ip 127.0.0.2}
    puts $fd {masterauth include-secret}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        # Reset these values to their defaults/empty state, then persist them
        # after the include so its original values cannot win on restart.
        r config set bind {* -::*}
        r replicaof no one
        r config set replica-announce-ip {}
        r config set masterauth {}
        r config rewrite

        set contents [read_file [srv 0 config_file]]
        assert {[string last "include \"$include_file\"" $contents] < [string last {bind * -::*} $contents]}
        assert {[string last "include \"$include_file\"" $contents] < [string last {replicaof no one} $contents]}
        assert {[string last "include \"$include_file\"" $contents] < [string last {replica-announce-ip ""} $contents]}
        assert {[string last "include \"$include_file\"" $contents] < [string last {masterauth ""} $contents]}

        # After restart, these values must reflect the overrides in the main
        # config, not the original values from the included file.
        restart_server 0 true false
        assert_equal {* -::*} [lindex [r config get bind] 1]
        assert_equal {} [lindex [r config get replicaof] 1]
        assert_equal {} [lindex [r config get replica-announce-ip] 1]
        assert_equal {} [lindex [r config get masterauth] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE compares aliased config values from includes} {
    # `slaveof` is an alias for `replicaof`; an unchanged included value must
    # not be mistaken for a missing file value and copied into the main file.
    set include_file [file normalize [tmpfile config-rewrite-alias-include.conf]]
    set fd [open $include_file w]
    puts $fd {slaveof 127.0.0.1 1}
    close $fd

    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 0 [regexp -line {^(replicaof|slaveof) } $contents]

        # Promotion clears the effective value; persist an explicit override
        # after the include so its legacy alias cannot make Redis a replica again.
        r replicaof no one
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert {[string last "include \"$include_file\"" $contents] < [string last {replicaof no one} $contents]}
        restart_server 0 true false
        assert_equal {} [lindex [r config get replicaof] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE preserves a main value shadowed by an unchanged include} {
    # The include still wins at startup, so preserve the distinct MAIN value
    # without copying the unchanged effective value into the main file.
    set include_file [file normalize [tmpfile config-rewrite-shadow-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory 64mb}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list maxmemory 32mb include "\"$include_file\""]] {
        assert_equal 67108864 [lindex [r config get maxmemory] 1]
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 1 [regexp -line {^maxmemory 32mb$} $contents]
        assert_equal 1 [regexp -all -line {^maxmemory } $contents]
    }
} {} {external:skip}

test {CONFIG REWRITE appends a changed main value after an earlier include} {
    # The include and later MAIN directive both set 64mb; the harness also
    # writes an earlier MAIN value of 32mb before them.
    set include_file [file normalize [tmpfile config-rewrite-main-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory 64mb}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes maxmemory 32mb} \
        config_lines [list include "\"$include_file\"" maxmemory 64mb]] {
        assert_equal 67108864 [lindex [r config get maxmemory] 1]
        r config set maxmemory 96mb
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        # The changed value must follow the include so it wins on restart.
        assert_equal 1 [regexp -all -line {^maxmemory } $contents]
        assert {[string last "include \"$include_file\"" $contents] < [string last {maxmemory 96mb} $contents]}
        # Verify the rewritten ordering survives a fresh config load.
        restart_server 0 true false
        assert_equal 100663296 [lindex [r config get maxmemory] 1] ;# 96mb
    }
} {} {external:skip}

test {CONFIG REWRITE keeps CLI provenance for an aliased config} {
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes hash-max-listpack-entries 16} \
        args {--hash-max-ziplist-entries 32}] {
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_match {*hash-max-listpack-entries 16*} $contents
        r config set hash-max-ziplist-entries 32
        r config rewrite
        restart_server 0 true false
        assert_equal 16 [lindex [r config get hash-max-listpack-entries] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE does not persist runtime REPLICAOF changes over a CLI value} {
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list replicaof "127.0.0.1 1"] \
        args {--replicaof 127.0.0.1 2}] {
        # REPLICAOF changes live state directly, but the CLI source still
        # owns persistence for this option.
        r replicaof 127.0.0.1 3
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_match {*replicaof 127.0.0.1 1*} $contents

        r replicaof 127.0.0.1 2
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_match {*replicaof 127.0.0.1 1*} $contents
    }
} {} {external:skip}

test {CONFIG REWRITE compares boolean and string config values} {
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list hz 10 protected-mode yes replica-announce-ip 127.0.0.1]] {
        set config_file [srv 0 config_file]
        r config rewrite
        set contents [read_file $config_file]
        # Equivalent boolean spellings and unchanged strings are left alone.
        assert_equal 1 [regexp -line {^hz 10$} $contents]
        assert_equal 1 [regexp -line {^protected-mode yes$} $contents]
        assert_equal 1 [regexp -line {^replica-announce-ip 127\.0\.0\.1$} $contents]

        r config set hz 20
        r config set protected-mode no
        r config set replica-announce-ip 127.0.0.2
        r config rewrite
        restart_server 0 true false
        assert_equal 20 [lindex [r config get hz] 1]
        assert_equal no [lindex [r config get protected-mode] 1]
        assert_equal 127.0.0.2 [lindex [r config get replica-announce-ip] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE compares percentage configuration values} {
    set include_file [file normalize [tmpfile config-rewrite-percent-include.conf]]
    set fd [open $include_file w]
    puts $fd {maxmemory-clients 50%}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        set config_file [srv 0 config_file]
        # The file parser stores percentages as negative numbers internally,
        # while CONFIG GET exposes the normalized value with a percent sign.
        assert_equal {maxmemory-clients 50%} [r config get maxmemory-clients]
        r config rewrite
        set contents [read_file $config_file]
        assert_equal 0 [regexp -line {^maxmemory-clients } $contents]

        r config set maxmemory-clients 25%
        r config rewrite
        set contents [read_file $config_file]
        # The changed percentage is written after the include and survives restart.
        assert {[string last "include \"$include_file\"" $contents] < [string last {maxmemory-clients 25%} $contents]}
        restart_server 0 true false
        assert_equal {maxmemory-clients 25%} [r config get maxmemory-clients]
    }
} {} {external:skip}

test {CONFIG REWRITE compares octal configuration values} {
    set include_file [file normalize [tmpfile config-rewrite-octal-include.conf]]
    set fd [open $include_file w]
    puts $fd {unixsocketperm 0700}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        set config_file [srv 0 config_file]
        # 0700 is parsed as octal and normalized to the getter's value, 700.
        assert_equal {unixsocketperm 700} [r config get unixsocketperm]
        r config rewrite
        set contents [read_file $config_file]
        # The unchanged include value should not be copied into main.conf.
        assert_equal 0 [regexp -line {^unixsocketperm } $contents]
    }
} {} {external:skip}

test {CONFIG REWRITE compares special configuration values} {
    # Exercise special parsers with unchanged include values, then change the
    # mutable options and verify rewrite preserves their effective values.
    set include_file [file normalize [tmpfile config-rewrite-special-include.conf]]
    set fd [open $include_file w]
    puts $fd {save 900 1}
    puts $fd {notify-keyspace-events gK}
    puts $fd {bind 127.0.0.1}
    puts $fd {replicaof 127.0.0.1 1}
    puts $fd {client-output-buffer-limit normal 100kb 50kb 60}
    puts $fd {latency-tracking-info-percentiles 50 99 99.9}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        set config_file [srv 0 config_file]
        set initial_contents [read_file $config_file]
        set initial_dir_line [regexp -line -inline {^dir .*$} $initial_contents]
        r config rewrite
        set contents [read_file $config_file]
        # The test config already contains save, notify, bind, and dir lines.
        # Equal include values must not add duplicates, and the relative dir
        # spelling must remain untouched when it resolves to the live value.
        assert_equal 1 [regexp -all -line {^save } $contents]
        assert_equal 1 [regexp -all -line {^notify-keyspace-events } $contents]
        assert_equal 1 [regexp -all -line {^bind } $contents]
        assert_equal $initial_dir_line [regexp -line -inline {^dir .*$} $contents]
        assert_equal 0 [regexp -line {^replicaof } $contents]
        assert_equal {127.0.0.1 1} [lindex [r config get replicaof] 1]
        assert_equal 0 [regexp -line {^client-output-buffer-limit } $contents]
        assert_equal 0 [regexp -line {^latency-tracking-info-percentiles } $contents]

        r config set save {120 1}
        r config set notify-keyspace-events Ex
        r config set client-output-buffer-limit {normal 200kb 100kb 70}
        r config set latency-tracking-info-percentiles {60 90 99.9}
        set expected_notify [lindex [r config get notify-keyspace-events] 1]
        set expected_obuf [lindex [r config get client-output-buffer-limit] 1]
        set expected_percentiles [lindex [r config get latency-tracking-info-percentiles] 1]
        r config rewrite
        set contents [read_file $config_file]
        # save is cumulative, so an empty directive clears include rules before
        # the changed rule is appended. Other special values are also appended
        # after include to take precedence over it.
        assert {[string last "include \"$include_file\"" $contents] < [string last {save ""} $contents]}
        assert {[string last "include \"$include_file\"" $contents] < [string last {save 120 1} $contents]}
        assert {[string last "include \"$include_file\"" $contents] < [string last {notify-keyspace-events } $contents]}
        assert {[string last "include \"$include_file\"" $contents] < [string last {client-output-buffer-limit } $contents]}
        assert {[string last "include \"$include_file\"" $contents] < [string last {latency-tracking-info-percentiles } $contents]}

        restart_server 0 true false
        assert_equal {save {120 1}} [r config get save]
        assert_equal $expected_notify [lindex [r config get notify-keyspace-events] 1]
        assert_equal $expected_obuf [lindex [r config get client-output-buffer-limit] 1]
        assert_equal $expected_percentiles [lindex [r config get latency-tracking-info-percentiles] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE compares quoted multi-argument enum values from includes} {
    set include_file [file normalize [tmpfile config-rewrite-enum-include.conf]]
    set fd [open $include_file w]
    puts $fd {cluster-slot-stats-enabled "cpu mem"}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        # The enum combines multiple names into one bitflag value.
        assert_equal {cluster-slot-stats-enabled {cpu mem}} [r config get cluster-slot-stats-enabled]

        r config rewrite
        set contents [read_file [srv 0 config_file]]
        # An unchanged quoted enum from an include should not be copied.
        assert_equal 0 [regexp -line {^cluster-slot-stats-enabled } $contents]
    }
} {} {external:skip}

test {CONFIG REWRITE compares aggregated save rules from includes} {
    set include_file [file normalize [tmpfile config-rewrite-aggregates.conf]]
    set fd [open $include_file w]
    # Startup accepts each multi-argument save rule in one quoted argument.
    puts $fd {save "100 1"}
    puts $fd {save "200 2"}
    close $fd
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
        # Multiple save directives contribute to one aggregate getter value.
        assert_equal {100 1 200 2} [lindex [r config get save] 1]

        r config rewrite
        set contents [read_file [srv 0 config_file]]
        # Unchanged save rules from include should stay in that file.
        assert_equal {} [regexp -all -inline -line {^save (100 1|200 2)$} $contents]

        r config set save {300 1}
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        # save needs an explicit clear before its replacement rule.
        assert_match {*save ""*} $contents
        assert_match {*save 300 1*} $contents

        restart_server 0 true false
        assert_equal {300 1} [lindex [r config get save] 1]
    }
} {} {external:skip}

test {CONFIG REWRITE preserves save overrides after included number spellings} {
    set leaf_file [file normalize [tmpfile save-spellings.conf]]
    set wrapper_file [file normalize [tmpfile save-spellings-wrapper.conf]]
    set fd [open $wrapper_file w]
    puts $fd "include \"$leaf_file\""
    close $fd
    foreach spelling {{+100 1} {0100 1} {100 +1} {100 -0} {" 100" 1}} {
        set fd [open $leaf_file w]
        puts $fd "save $spelling"
        close $fd
        foreach include_file [list $leaf_file $wrapper_file] {
            foreach {suffix target} {{} {} {200 2} {200 2}} {
                start_server [list tags {external:skip} config minimal.conf overrides {config-rewrite-source-aware yes} \
                    config_lines [list include "\"$include_file\"" save $suffix]] {
                    r config set save $target
                    r config rewrite
                    assert_equal $target [lindex [r config get save] 1]
                    restart_server 0 true false
                    assert_equal $target [lindex [r config get save] 1]
                    assert_equal "save $spelling\n" [read_file $leaf_file]
                }
            }
        }
    }
} {} {external:skip}

test {CONFIG REWRITE keeps included save rules stable in default mode} {
    set include_file [file normalize [tmpfile config-save-default.conf]]
    set fd [open $include_file w]
    puts $fd {save 3600 1}
    close $fd
    foreach saves {{} {{300 100}} {{300 100} {60 10000}}} {
        set config_lines [list include "\"$include_file\""]
        foreach rule $saves {
            lappend config_lines save $rule
        }
        start_server [list tags {external:skip} config minimal.conf config_lines $config_lines] {
            assert_equal no [lindex [r config get config-rewrite-source-aware] 1]
            set expected [concat {3600 1} {*}$saves]
            assert_equal $expected [lindex [r config get save] 1]
            for {set cycle 0} {$cycle < 2} {incr cycle} {
                r config rewrite
                assert_equal $expected [lindex [r config get save] 1]
                restart_server 0 true false
                assert_equal $expected [lindex [r config get save] 1]
                assert_equal "save 3600 1\n" [read_file $include_file]
            }
        }
    }
} {} {external:skip}

test {CONFIG REWRITE keeps replayed CLI save rules stable in default mode} {
    set include_file [file normalize [tmpfile config-save-cli-include.conf]]
    set fd [open $include_file w]
    puts $fd {save 100 1}
    close $fd
    set config_file [file normalize [tmpfile config-save-cli-main.conf]]
    set fd [open $config_file w]
    puts $fd "include \"$include_file\""
    close $fd
    set port [find_available_port $::baseport $::portcount]
    set dir [file normalize [tmpdir config-save-cli]]
    set log_file [file normalize [tmpfile config-save-cli-server.log]]

    set client ""
    set test_failed [catch {
        # Replay the same launch arguments: restart_server does not retain them.
        set expected {100 1 200 2}
        for {set cycle 0} {$cycle < 4} {incr cycle} {
            exec src/redis-server $config_file --port $port --dir $dir --daemonize yes --logfile $log_file --save "200 2"
            wait_for_condition 100 50 {
                [count_message_lines $log_file "Ready to accept"] > $cycle
            } else {
                fail "Server did not start; log: $log_file"
            }
            set client [redis 127.0.0.1 $port 0 0]
            assert_equal no [lindex [$client config get config-rewrite-source-aware] 1]
            assert_equal $expected [lindex [$client config get save] 1]
            if {$cycle == 1} {
                $client config set save {300 3 400 4}
                set expected {300 3 400 4 200 2}
            } elseif {$cycle == 2} {
                $client config set save ""
                set expected {200 2}
            }
            if {$cycle == 0} {
                assert_error {*Invalid save parameters*} {$client config set save {0 1}}
                assert_error {*timeout*} {$client config set save {600 6} timeout -1}
                assert_equal $expected [lindex [$client config get save] 1]
            }
            if {$cycle < 3} {
                set live [lindex [$client config get save] 1]
                $client config rewrite
                assert_equal $live [lindex [$client config get save] 1]
                assert_equal 0 [regexp -line {^save 200 2$} [read_file $config_file]]
                assert_equal "save 100 1\n" [read_file $include_file]
            }
            catch {$client shutdown nosave}
            $client close
            set client ""
            wait_for_condition 100 50 {
                [count_message_lines $log_file "Redis is now ready to exit"] > $cycle
            } else {
                fail "Server did not stop; log: $log_file"
            }
        }
    } test_error]
    catch {$client shutdown nosave}
    catch {$client close}
    if {$test_failed} {
        error $test_error
    }
} {} {external:skip}

test {CONFIG REWRITE preserves runtime save clears after zero-pair directives} {
    set include_file [file normalize [tmpfile config-save-zero-pairs.conf]]
    set fd [open $include_file w]
    puts $fd {save 100 1}
    close $fd
    foreach save_args {{} {" "}} {
        start_server [list tags {external:skip} config minimal.conf overrides {config-rewrite-source-aware yes} \
            config_lines [list include "\"$include_file\"" save {200 2} save $save_args]] {
            r config set save ""
            r config rewrite
            restart_server 0 true false
            assert_equal {} [lindex [r config get save] 1]
        }
    }
} {} {external:skip}

if {[string tolower [exec uname -s]] eq {linux}} {
    test {CONFIG REWRITE compares oom-score-adj-values} {
        set include_file [file normalize [tmpfile config-rewrite-oom-include.conf]]
        set fd [open $include_file w]
        # This MULTI_ARG_CONFIG form is also split by startup loading.
        puts $fd {oom-score-adj-values "0 200 800"}
        close $fd
        start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list include "\"$include_file\""]] {
            set config_file [srv 0 config_file]
            # An unchanged value from the include should not be copied to main.conf.
            r config rewrite
            set contents [read_file $config_file]
            assert_equal 0 [regexp -line {^oom-score-adj-values } $contents]

            r config set oom-score-adj-values {10 20 30}
            r config rewrite
            set contents [read_file $config_file]
            # Put the changed value after the include so it takes precedence.
            assert {[string last "include \"$include_file\"" $contents] < [string last {oom-score-adj-values 10 20 30} $contents]}
            restart_server 0 true false
            assert_equal {oom-score-adj-values {10 20 30}} [r config get oom-score-adj-values]
        }
    } {} {external:skip}
}

test {CONFIG REWRITE does not copy CLI or included ACL users into the main file} {
    # Keep users owned by their startup source out of main.conf.
    set include_file [file normalize [tmpfile config-rewrite-users-include.conf]]
    set fd [open $include_file w]
    puts $fd {user include-user on nopass ~* +@all}
    close $fd

    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} \
        config_lines [list include "\"$include_file\"" user {main-user on nopass ~* +@all}] \
        args {--user cli-user on nopass ~* +@all}] {
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        # include-user and cli-user should not exist in main.conf
        assert_equal 1 [regexp -line {^user main-user } $contents]
        assert_equal 0 [regexp -line {^user include-user } $contents]
        assert_equal 0 [regexp -line {^user cli-user } $contents]
    }
} {} {external:skip}

test {CONFIG REWRITE persists runtime ACL users when no ACL file is configured} {
    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list user {main-user on nopass ~* +@all}]] {
        r ACL SETUSER runtime-user on nopass ~* +@all
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal 1 [regexp -line {^user main-user } $contents]
        assert_equal 1 [regexp -line {^user runtime-user } $contents]

        restart_server 0 true false
        assert {[r ACL GETUSER runtime-user] ne {}}
    }
} {} {external:skip}

test {CONFIG REWRITE leaves ACL file users and file contents unchanged} {
    # Keep file-managed users separate from the main Redis configuration.
    set acl_file [file normalize [tmpfile config-rewrite-users.acl]]
    set fd [open $acl_file w]
    puts $fd {user default on nopass ~* +@all}
    puts $fd {user file-user on nopass ~* +@all}
    close $fd
    set initial_acl_contents [read_file $acl_file]

    start_server [list tags {external:skip} overrides {config-rewrite-source-aware yes} config_lines [list aclfile "\"$acl_file\""]] {
        # Runtime ACL changes are not serialized by CONFIG REWRITE when users
        # are managed through a separate ACL file.
        r ACL SETUSER runtime-user on nopass ~* +@all
        r config rewrite
        set contents [read_file [srv 0 config_file]]
        assert_equal $acl_file [lindex [r config get aclfile] 1]
        assert {[string first $acl_file $contents] >= 0}
        assert_equal 0 [regexp -line {^user } $contents]
        assert {[r ACL GETUSER runtime-user] ne {}}
        # acl file is not changed
        set rewritten_acl_contents [read_file $acl_file]
        assert_equal $initial_acl_contents $rewritten_acl_contents

        # CONFIG REWRITE does not save runtime ACL changes; the ACL file remains
        # authoritative after restart unless ACL SAVE is called explicitly.
        restart_server 0 true false
        assert {[r ACL GETUSER file-user] ne {}}
        assert_equal {} [r ACL GETUSER runtime-user]
    }
} {} {external:skip}

test {IO threads client number} {
    start_server {overrides {io-threads 2} tags {external:skip}} {
        set iothread_clients [get_io_thread_clients 1]
        assert_equal $iothread_clients [s connected_clients]
        assert_equal [get_io_thread_clients 0] 0

        r script debug yes ; # Transfer to main thread
        assert_equal [get_io_thread_clients 0] 1
        assert_equal [get_io_thread_clients 1] [expr $iothread_clients - 1]

        set iothread_clients [get_io_thread_clients 1]
        set rd1 [redis_deferring_client]
        set rd2 [redis_deferring_client]
        assert_equal [get_io_thread_clients 1] [expr $iothread_clients + 2]
        $rd1 close
        $rd2 close
        wait_for_condition 1000 10 {
            [get_io_thread_clients 1] eq $iothread_clients
        } else {
            fail "Fail to close clients of io thread 1"
        }
        assert_equal [get_io_thread_clients 0] 1

        r script debug no ; # Transfer to io thread
        assert_equal [get_io_thread_clients 0] 0
        assert_equal [get_io_thread_clients 1] [expr $iothread_clients + 1]
    }
}

test {Clients are evenly distributed among io threads} {
    start_server {overrides {io-threads 4} tags {external:skip}} {
        # There might be a client used for health checks (to detect if the server is up)
        # that has not been freed timely. This can lead to an inaccurate count of
        # connectedclients processed by IO threads.
        wait_for_condition 1000 10 {
            [s connected_clients] eq 1
        } else {
            fail "Fail to wait for connected_clients to be 1"
        }
        global rdclients
        for {set i 1} {$i < 9} {incr i} {
            set rdclients($i) [redis_deferring_client]
        }
        for {set i 1} {$i <= 3} {incr i} {
            assert_equal [get_io_thread_clients $i] 3
        }

        $rdclients(3) close
        $rdclients(4) close
        wait_for_condition 1000 10 {
            [get_io_thread_clients 1] eq 2 &&
            [get_io_thread_clients 2] eq 2 &&
            [get_io_thread_clients 3] eq 3
        } else {
            fail "Fail to close clients"
        }

        set  $rdclients(3) [redis_deferring_client]
        set  $rdclients(4) [redis_deferring_client]
        for {set i 1} {$i <= 3} {incr i} {
            assert_equal [get_io_thread_clients $i] 3
        }
    }
}

# Test insecure configuration warnings
start_server {tags {introspection external:skip} overrides {protected-mode no bind "*"} wait_ready false} {
    test {Warning shown when no auth and binding all interfaces} {
        wait_for_log_messages 0 {"*WARNING: Redis does not require authentication and is not protected by network restrictions*"} 0 10 100
    }
}

start_server {tags {introspection external:skip} overrides {protected-mode no bind "127.0.0.1"}} {
    test {Warning shown for configured interface when binding specific address} {
        wait_for_log_messages 0 {"*WARNING: Redis does not require authentication*configured network interface*"} 0 10 100
    }
}

start_server {tags {introspection external:skip} overrides {protected-mode yes}} {
    test {Warning shown for local clients when protected mode is on} {
        wait_for_log_messages 0 {"*WARNING: Redis does not require authentication*local client*"} 0 10 100
    }
}

start_server {tags {introspection external:skip} overrides {requirepass secret}} {
    test {No warning shown when password is set} {
        # Check that the warning does NOT appear
        set loglines [exec cat [srv 0 stdout]]
        assert_equal 0 [string match "*WARNING: Redis does not require authentication*" $loglines]
    }
}

start_server {tags {introspection external:skip}} {
    test {CONFIG SET of TLS options must not crash the server} {
        # These `config set` commands used to crash a non-TLS build (see #15404)
        catch {r config set tls-port 6380}
        catch {r config set tls-replication yes}
        catch {r config set tls-cluster yes}
        assert_equal {PONG} [r ping]
    }
}
