# Test that control characters are rejected where appropriate, and that
# string values are safely quoted when persisted to disk.
#
# Config injection is prevented by sentinelSdscatConfigArg(), which escapes
# values containing special characters at persistence time. Fields like
# notification-script, rename-command, master name, and announce-ip also
# reject control characters at input time as an additional safeguard.

source "../tests/includes/init-tests.tcl"

# Helper: read the sentinel config file for a given sentinel id.
proc read_sentinel_config {id} {
    set configfile [file join "sentinel_${id}" "sentinel.conf"]
    set fp [open $configfile r]
    set content [read $fp]
    close $fp
    return $content
}

# Helper: count how many lines in the config match a pattern.
proc count_config_lines {content pattern} {
    set count 0
    foreach line [split $content "\n"] {
        if {[string match $pattern $line]} {
            incr count
        }
    }
    return $count
}

# Helper: restart a (already stopped) sentinel and wait until it responds to PING.
proc start_sentinel_and_wait {sid} {
    restart_instance sentinel $sid
    wait_for_condition 200 50 {
        [catch {S $sid PING}] == 0
    } else {
        fail "Sentinel $sid did not restart in time"
    }
}

# Helper: kill sentinel, restart it, and wait until it responds to PING.
proc restart_sentinel_and_wait {sid} {
    kill_instance sentinel $sid
    start_sentinel_and_wait $sid
}

# Helper: assert that the sentinel config file contains the expected substring.
proc assert_config_contains {sid expected} {
    set content [read_sentinel_config $sid]
    assert {[string first $expected $content] >= 0}
}

# Helper: append lines to a sentinel's config file (sentinel must be stopped).
proc append_to_sentinel_config {sid lines} {
    set configfile [file join "sentinel_${sid}" "sentinel.conf"]
    set fp [open $configfile a]
    foreach line $lines {
        puts $fp $line
    }
    close $fp
}

# Helper: create an executable script with spaces in its path.
# Returns the full path. Caller should "file delete -force" the directory.
proc create_script_with_spaces {sid} {
    set script_dir [file join [pwd] "sentinel_${sid}" "script dir"]
    file mkdir $script_dir
    set script_path [file join $script_dir "my script.sh"]
    set fp [open $script_path w]
    puts $fp "#!/bin/sh"
    close $fp
    file attributes $script_path -permissions 0755
    return $script_path
}

# --------------------------------------------------------------------------
# Section 1: Control character rejection in SENTINEL SET
# --------------------------------------------------------------------------

test "SENTINEL SET notification-script rejects control characters" {
    assert_error "*must not contain control characters*" {
        S 0 SENTINEL SET mymaster notification-script "/tmp/ok\n/tmp/evil.sh"
    }
}

test "SENTINEL SET client-reconfig-script rejects control characters" {
    assert_error "*must not contain control characters*" {
        S 0 SENTINEL SET mymaster client-reconfig-script "/tmp/ok\n/tmp/evil.sh"
    }
}

test "SENTINEL SET rename-command rejects control characters" {
    assert_error "*must not contain control characters*" {
        S 0 SENTINEL SET mymaster rename-command "CONFIG\nEVIL" "NEWCONFIG"
    }
    assert_error "*must not contain control characters*" {
        S 0 SENTINEL SET mymaster rename-command "CONFIG" "NEW\nCONFIG"
    }
}

# --------------------------------------------------------------------------
# Section 2: Control character rejection in SENTINEL MONITOR
# --------------------------------------------------------------------------

test "SENTINEL MONITOR rejects master name with control characters" {
    set port [get_instance_attrib redis 0 port]
    assert_error "*must not contain control characters*" {
        S 0 SENTINEL MONITOR "bad\nmaster" 127.0.0.1 $port 2
    }
    assert_error "*must not contain control characters*" {
        S 0 SENTINEL MONITOR "bad\rmaster" 127.0.0.1 $port 2
    }
}

# --------------------------------------------------------------------------
# Section 3: Control character rejection in SENTINEL CONFIG SET
# --------------------------------------------------------------------------

test "SENTINEL CONFIG SET announce-ip rejects control characters" {
    catch {S 0 SENTINEL CONFIG SET announce-ip "1.2.3.4\nevil-directive"} e
    assert_match "*must not contain control characters*" $e
}

# --------------------------------------------------------------------------
# Section 4: Config injection attempt does not pollute config file
# --------------------------------------------------------------------------

test "Newline injection in auth-pass does not pollute config file" {
    # Auth-pass accepts control characters, but sentinelSdscatConfigArg
    # escapes them at persistence time, preventing config injection.
    S 0 SENTINEL SET mymaster auth-pass "x\nsentinel notification-script mymaster /tmp/evil.sh"
    S 0 SENTINEL FLUSHCONFIG
    set content [read_sentinel_config 0]
    assert {[count_config_lines $content "sentinel notification-script mymaster /tmp/evil.sh"] == 0}
    assert_config_contains 0 {sentinel auth-pass mymaster "x\nsentinel notification-script mymaster /tmp/evil.sh"}
    S 0 SENTINEL SET mymaster auth-pass ""
}

test "Newline injection in auth-user does not pollute config file" {
    S 0 SENTINEL SET mymaster auth-user "x\nsentinel notification-script mymaster /tmp/evil.sh"
    S 0 SENTINEL FLUSHCONFIG
    set content [read_sentinel_config 0]
    assert {[count_config_lines $content "sentinel notification-script mymaster /tmp/evil.sh"] == 0}
    assert_config_contains 0 {sentinel auth-user mymaster "x\nsentinel notification-script mymaster /tmp/evil.sh"}
    S 0 SENTINEL SET mymaster auth-user ""
}

test "Newline injection in sentinel-pass does not pollute config file" {
    S 0 SENTINEL CONFIG SET sentinel-pass "x\nsentinel notification-script mymaster /tmp/evil.sh"
    S 0 SENTINEL FLUSHCONFIG
    set content [read_sentinel_config 0]
    assert {[count_config_lines $content "sentinel notification-script mymaster /tmp/evil.sh"] == 0}
    assert_config_contains 0 {sentinel sentinel-pass "x\nsentinel notification-script mymaster /tmp/evil.sh"}
    S 0 SENTINEL CONFIG SET sentinel-pass ""
}

test "Newline injection in sentinel-user does not pollute config file" {
    S 0 SENTINEL CONFIG SET sentinel-user "x\nsentinel notification-script mymaster /tmp/evil.sh"
    S 0 SENTINEL FLUSHCONFIG
    set content [read_sentinel_config 0]
    assert {[count_config_lines $content "sentinel notification-script mymaster /tmp/evil.sh"] == 0}
    assert_config_contains 0 {sentinel sentinel-user "x\nsentinel notification-script mymaster /tmp/evil.sh"}
    S 0 SENTINEL CONFIG SET sentinel-user ""
}

# --------------------------------------------------------------------------
# Section 5: Values with special characters survive config round-trip
# --------------------------------------------------------------------------

test "auth-pass with special characters persists correctly through restart" {
    S 0 SENTINEL SET mymaster auth-pass {my "comp#$&^`'!,lex pass}
    set expected {sentinel auth-pass mymaster "my \"comp#$&^`'!,lex pass"}
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    restart_sentinel_and_wait 0
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    S 0 SENTINEL SET mymaster auth-pass ""
}

test "auth-pass with a single quote persists correctly through restart" {
    # A single quote is the only character of this password that needs the
    # quoting: the config parser opens a quoted string at it.
    S 0 SENTINEL SET mymaster auth-pass {pa'ss}
    set expected {sentinel auth-pass mymaster "pa'ss"}
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    restart_sentinel_and_wait 0
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    S 0 SENTINEL SET mymaster auth-pass ""
}

test "auth-user with spaces persists correctly through restart" {
    S 0 SENTINEL SET mymaster auth-user {user with spaces}
    set expected {sentinel auth-user mymaster "user with spaces"}
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    restart_sentinel_and_wait 0
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    S 0 SENTINEL SET mymaster auth-user ""
}

test "notification-script with spaces persists correctly through restart" {
    set script_path [create_script_with_spaces 0]
    S 0 SENTINEL SET mymaster notification-script $script_path
    S 0 SENTINEL FLUSHCONFIG
    set content [read_sentinel_config 0]
    # The path must be quoted since it contains spaces.
    assert {[string first "notification-script" $content] >= 0}
    restart_sentinel_and_wait 0
    set info [S 0 SENTINEL MASTER mymaster]
    set idx [lsearch $info "notification-script"]
    assert {$idx >= 0}
    assert_equal [lindex $info [expr {$idx+1}]] $script_path
    S 0 SENTINEL SET mymaster notification-script ""
    file delete -force [file dirname $script_path]
}

test "client-reconfig-script with spaces persists correctly through restart" {
    set script_path [create_script_with_spaces 0]
    S 0 SENTINEL SET mymaster client-reconfig-script $script_path
    S 0 SENTINEL FLUSHCONFIG
    set content [read_sentinel_config 0]
    # The path must be quoted since it contains spaces.
    assert {[string first "client-reconfig-script" $content] >= 0}
    restart_sentinel_and_wait 0
    set info [S 0 SENTINEL MASTER mymaster]
    set idx [lsearch $info "client-reconfig-script"]
    assert {$idx >= 0}
    assert_equal [lindex $info [expr {$idx+1}]] $script_path
    S 0 SENTINEL SET mymaster client-reconfig-script ""
    file delete -force [file dirname $script_path]
}

test "rename-command persists unquoted through restart" {
    S 0 SENTINEL SET mymaster rename-command CONFIG CONF_RENAMED
    set expected {sentinel rename-command mymaster CONFIG CONF_RENAMED}
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    restart_sentinel_and_wait 0
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    S 0 SENTINEL SET mymaster rename-command CONFIG CONFIG
}

# --------------------------------------------------------------------------
# Section 6: Backward compatibility -- old unquoted config format still loads
# --------------------------------------------------------------------------

test "Old unquoted config format for auth-pass and auth-user loads correctly" {
    kill_instance sentinel 0
    append_to_sentinel_config 0 {
        "sentinel auth-pass mymaster oldformatpass"
        "sentinel auth-user mymaster oldformatuser"
    }
    start_sentinel_and_wait 0
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 "sentinel auth-pass mymaster oldformatpass"
    assert_config_contains 0 "sentinel auth-user mymaster oldformatuser"
    S 0 SENTINEL SET mymaster auth-pass ""
    S 0 SENTINEL SET mymaster auth-user ""
}

test "Old unquoted config format for rename-command loads correctly" {
    kill_instance sentinel 0
    append_to_sentinel_config 0 {
        "sentinel rename-command mymaster CONFIG NEWCONFIGNAME"
    }
    start_sentinel_and_wait 0
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 "sentinel rename-command mymaster CONFIG NEWCONFIGNAME"
    S 0 SENTINEL SET mymaster rename-command CONFIG CONFIG
}

test "Old unquoted config format for sentinel-pass loads correctly" {
    kill_instance sentinel 0
    append_to_sentinel_config 0 {
        "sentinel sentinel-pass oldsentinelpass"
    }
    start_sentinel_and_wait 0
    set result [S 0 SENTINEL CONFIG GET sentinel-pass]
    assert_equal [lindex $result 1] "oldsentinelpass"
    S 0 SENTINEL CONFIG SET sentinel-pass ""
}

test "Old unquoted config format for sentinel-user loads correctly" {
    kill_instance sentinel 0
    append_to_sentinel_config 0 {
        "sentinel sentinel-user oldsentineluser"
    }
    start_sentinel_and_wait 0
    set result [S 0 SENTINEL CONFIG GET sentinel-user]
    assert_equal [lindex $result 1] "oldsentineluser"
    S 0 SENTINEL CONFIG SET sentinel-user ""
}

# --------------------------------------------------------------------------
# Section 7: Values with special characters survive config round-trip
# --------------------------------------------------------------------------

test "sentinel-pass with special characters persists correctly through restart" {
    set test_pass {sentinel pass word}
    S 0 SENTINEL CONFIG SET sentinel-pass $test_pass
    set expected {sentinel sentinel-pass "sentinel pass word"}
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    restart_sentinel_and_wait 0
    set result [S 0 SENTINEL CONFIG GET sentinel-pass]
    assert_equal [lindex $result 1] $test_pass
    S 0 SENTINEL CONFIG SET sentinel-pass ""
}

test "sentinel-user with special characters persists correctly through restart" {
    set test_user {sentinel user name}
    S 0 SENTINEL CONFIG SET sentinel-user $test_user
    set expected {sentinel sentinel-user "sentinel user name"}
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 $expected
    restart_sentinel_and_wait 0
    set result [S 0 SENTINEL CONFIG GET sentinel-user]
    assert_equal [lindex $result 1] $test_user
    S 0 SENTINEL CONFIG SET sentinel-user ""
}

# --------------------------------------------------------------------------
# Section 8: Run ID of a hello message
#
# Sentinel takes a hello message from any client that can publish to the hello
# channel of an instance it monitors, and saves the Sentinel announced there,
# with its address and run ID, to the config file.
# --------------------------------------------------------------------------

# Publish on the master a hello message of a Sentinel of mymaster that has the
# given address and run ID. Every Sentinel that monitors the master gets it.
proc publish_hello {master_id addr port runid} {
    set master_host [get_instance_attrib redis $master_id host]
    set master_port [get_instance_attrib redis $master_id port]
    R $master_id PUBLISH __sentinel__:hello \
        "$addr,$port,$runid,0,mymaster,$master_host,$master_port,0"
}

# Return what Sentinel 'sid' reports in 'field' for the Sentinel of mymaster it
# knows at 'port', or an empty string if it knows none there.
proc known_sentinel_field {sid port field} {
    foreach sentinel [S $sid SENTINEL SENTINELS mymaster] {
        if {[dict get $sentinel port] == $port} {
            return [dict get $sentinel $field]
        }
    }
    return {}
}

test "Hello message with a plain run ID is saved unquoted" {
    # Sentinel 0 was restarted by the tests above and may not be subscribed to
    # the master yet, so publish until it gets the message.
    set runid [string repeat a 40]
    wait_for_condition 200 50 {
        [publish_hello $master_id 127.0.0.1 25100 $runid] >= 0 &&
        [known_sentinel_field 0 25100 runid] eq $runid
    } else {
        fail "Sentinel 0 did not add the Sentinel of the hello message"
    }
    assert_config_contains 0 "sentinel known-sentinel mymaster 127.0.0.1 25100 $runid\n"
}

test "Hello message with a run ID that can't be a Sentinel ID is discarded" {
    set directive "sentinel announce-port 25100"
    set cases [list \
        25101 "[string repeat b 40]\nsentinel monitor injected 127.0.0.1 25100 1" \
        25102 "[string repeat b [expr {39 - [string length $directive]}]]\n$directive" \
        25103 [string repeat b 39]]
    foreach {port runid} $cases {
        publish_hello $master_id 127.0.0.1 $port $runid
    }
    # Sentinel 0 gets the messages in the order they were published, so once it
    # knows the Sentinel of this last one it is done with the others.
    set runid [string repeat c 40]
    publish_hello $master_id 127.0.0.1 25104 $runid
    wait_for_condition 200 50 {
        [known_sentinel_field 0 25104 runid] eq $runid
    } else {
        fail "Sentinel 0 did not add the Sentinel of the last hello message"
    }
    foreach {port runid} $cases {
        assert_equal {} [known_sentinel_field 0 $port runid]
    }
    set content [read_sentinel_config 0]
    assert_equal 0 [count_config_lines $content "sentinel monitor injected*"]
    assert_equal 0 [count_config_lines $content $directive]
}

test "Run ID of a hello message that needs quoting persists correctly through restart" {
    # 40 characters and none of them a control character, so the messages are
    # accepted, but the config file can't hold these run IDs as they are.
    set cases [list \
        25105 "'[string repeat d 39]" \
        25106 "\"[string repeat e 39]" \
        25107 "[string repeat f 20] [string repeat f 19]"]
    set expected {}
    foreach {port runid} $cases {
        publish_hello $master_id 127.0.0.1 $port $runid
        wait_for_condition 200 50 {
            [known_sentinel_field 0 $port runid] eq $runid
        } else {
            fail "Sentinel 0 did not add the Sentinel of the hello message"
        }
        set quoted [string map {\" \\\"} $runid]
        lappend expected "sentinel known-sentinel mymaster 127.0.0.1 $port \"$quoted\"\n"
    }
    foreach line $expected {
        assert_config_contains 0 $line
    }
    restart_sentinel_and_wait 0
    foreach {port runid} $cases {
        assert_equal $runid [known_sentinel_field 0 $port runid]
    }
    S 0 SENTINEL FLUSHCONFIG
    foreach line $expected {
        assert_config_contains 0 $line
    }
}

test "Own ID that needs quoting persists correctly through restart" {
    # The "myid" option takes any string of 40 characters, so an ID set by
    # hand can need quoting, and the Sentinel that owns it has to save it in
    # a form it can load again.
    set orig_id [S 0 SENTINEL MYID]
    set id "[string repeat g 18] '\"[string repeat g 19]"
    set line "sentinel myid \"[string repeat g 18] '\\\"[string repeat g 19]\""
    # The file now has two "myid" lines and the last one is the one in effect.
    kill_instance sentinel 0
    append_to_sentinel_config 0 [list $line]
    start_sentinel_and_wait 0
    # Round 1 runs on the ID loaded from the appended line, round 2 on the ID
    # loaded from the file Sentinel wrote, which has a single "myid" line.
    foreach round {1 2} {
        assert_equal $id [S 0 SENTINEL MYID]
        S 0 SENTINEL FLUSHCONFIG
        assert_config_contains 0 "$line\n"
        assert_equal 1 [count_config_lines [read_sentinel_config 0] "sentinel myid *"]
        if {$round == 1} {restart_sentinel_and_wait 0}
    }
    # Give Sentinel 0 its ID back. An ID that needs no quoting is saved as it is.
    kill_instance sentinel 0
    append_to_sentinel_config 0 [list "sentinel myid $orig_id"]
    start_sentinel_and_wait 0
    assert_equal $orig_id [S 0 SENTINEL MYID]
    S 0 SENTINEL FLUSHCONFIG
    assert_config_contains 0 "sentinel myid $orig_id\n"
}

# --------------------------------------------------------------------------
# Section 9: Addresses kept as hostnames
#
# With resolve-hostnames a Sentinel keeps the address of an instance as the
# hostname it was given, even one that does not resolve, and with
# announce-hostnames that is the address it saves. The names used here start
# with a dot: a name with an empty label is refused without a DNS query.
# --------------------------------------------------------------------------

test "Address of a hello message that needs quoting persists correctly through restart" {
    # The other Sentinels resolve no hostnames, so they discard these messages.
    S 0 SENTINEL CONFIG SET resolve-hostnames yes
    S 0 SENTINEL CONFIG SET announce-hostnames yes
    # Addresses that do not resolve are the same address when their ports are
    # equal, so each one has its own port.
    set cases [list \
        25108 ".hello-addr\nsentinel monitor injected 127.0.0.1 25100 1" \
            {".hello-addr\nsentinel monitor injected 127.0.0.1 25100 1"} \
        25109 ".hello'addr" {".hello'addr"} \
        25110 ".hello addr" {".hello addr"} \
        25113 {.hello"addr} {".hello\"addr"}]
    set expected {}
    foreach {port addr quoted} $cases {
        set runid [string repeat [expr {$port % 10}] 40]
        wait_for_condition 200 50 {
            [publish_hello $master_id $addr $port $runid] >= 0 &&
            [known_sentinel_field 0 $port ip] eq $addr
        } else {
            fail "Sentinel 0 did not add the Sentinel of the hello message"
        }
        lappend expected "sentinel known-sentinel mymaster $quoted $port $runid\n"
    }
    foreach line $expected {
        assert_config_contains 0 $line
    }
    assert_equal 0 [count_config_lines [read_sentinel_config 0] "sentinel monitor injected*"]
    restart_sentinel_and_wait 0
    foreach {port addr quoted} $cases {
        assert_equal $addr [known_sentinel_field 0 $port ip]
    }
    S 0 SENTINEL FLUSHCONFIG
    foreach line $expected {
        assert_config_contains 0 $line
    }
}

test "Master and replica addresses that need quoting persist correctly through restart" {
    S 0 SENTINEL CONFIG SET resolve-hostnames yes
    S 0 SENTINEL CONFIG SET announce-hostnames yes
    # SENTINEL MONITOR takes only an address that resolves, and a replica is
    # learned from the INFO of its master, so load both from the config file.
    kill_instance sentinel 0
    append_to_sentinel_config 0 {
        {sentinel monitor quoted-master ".master-addr\nnext-line" 25111 2}
        {sentinel known-replica quoted-master ".replica'addr" 25112}
    }
    start_sentinel_and_wait 0
    set expected [list \
        "sentinel monitor quoted-master \".master-addr\\nnext-line\" 25111 2\n" \
        "sentinel known-replica quoted-master \".replica'addr\" 25112\n"]
    # FLUSHCONFIG makes Sentinel write the file again from what it holds in
    # memory, so the lines checked are its own and not the ones appended above.
    # Round 1 runs on the values loaded from the appended lines, round 2 on
    # the values loaded from the file Sentinel wrote.
    foreach round {1 2} {
        S 0 SENTINEL FLUSHCONFIG
        foreach line $expected {
            assert_config_contains 0 $line
        }
        assert_equal ".master-addr\nnext-line" \
            [dict get [S 0 SENTINEL MASTER quoted-master] ip]
        assert_equal ".replica'addr" \
            [dict get [lindex [S 0 SENTINEL REPLICAS quoted-master] 0] ip]
        if {$round == 1} {restart_sentinel_and_wait 0}
    }
}

test "(post-cleanup) Forget the instances of the hello and address tests" {
    # Sentinel 0 can stop resolving hostnames only once it has no address left
    # that does not resolve.
    S 0 SENTINEL REMOVE quoted-master
    foreach_sentinel_id id {
        S $id SENTINEL RESET mymaster
    }
    S 0 SENTINEL CONFIG SET announce-hostnames no
    S 0 SENTINEL CONFIG SET resolve-hostnames no
    verify_sentinel_auto_discovery
}
