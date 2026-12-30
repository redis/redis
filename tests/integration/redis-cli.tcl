source tests/support/cli.tcl

if {$::singledb} {
    set ::dbnum 0
} else {
    set ::dbnum 9
}

file delete ./.rediscli_history_test
set ::env(REDISCLI_HISTFILE) ".rediscli_history_test"

start_server {tags {"cli"}} {
    proc open_cli {{opts ""} {infile ""}} {
        if { $opts == "" } {
            set opts "-n $::dbnum"
        }
        set ::env(TERM) dumb
        set cmdline [rediscli [srv host] [srv port] $opts]
        if {$infile ne ""} {
            set cmdline "$cmdline < $infile"
            set mode "r"
        } else {
            set mode "r+"
        }
        set fd [open "|$cmdline" $mode]
        fconfigure $fd -buffering none
        fconfigure $fd -blocking false
        fconfigure $fd -translation binary
        set _ $fd
    }

    proc close_cli {fd} {
        close $fd
    }

    proc read_cli {fd} {
        set ret [read $fd]
        while {[string length $ret] == 0} {
            after 10
            set ret [read $fd]
        }

        # We may have a short read, try to read some more.
        set empty_reads 0
        while {$empty_reads < 5} {
            set buf [read $fd]
            if {[string length $buf] == 0} {
                after 10
                incr empty_reads
            } else {
                append ret $buf
                set empty_reads 0
            }
        }
        return $ret
    }

    proc write_cli {fd buf} {
        puts $fd $buf
        flush $fd
    }

    # Helpers to run tests in interactive mode

    proc format_output {output} {
        set _ [string trimright $output "\n"]
    }

    proc run_command {fd cmd} {
        write_cli $fd $cmd
        set _ [format_output [read_cli $fd]]
    }

    proc read_cli_until {fd regex {timeout_ms 5000}} {
        set ret ""
        set deadline [expr {[clock milliseconds] + $timeout_ms}]

        while {[clock milliseconds] < $deadline} {
            set buf [read $fd]
            if {[string length $buf] == 0} {
                after 10
                continue
            }

            append ret $buf
            if {[regexp $regex $ret]} {
                return $ret
            }
        }

        fail "Timed out waiting for pattern '$regex' in redis-cli output: $ret"
    }

    proc run_command_until {fd cmd regex {timeout_ms 5000}} {
        write_cli $fd $cmd
        read_cli_until $fd $regex $timeout_ms
    }

    proc test_interactive_cli_with_prompt {name code} {
        set ::env(FAKETTY_WITH_PROMPT) 1
        test_interactive_cli $name $code
        unset ::env(FAKETTY_WITH_PROMPT)
    }

    proc test_interactive_cli {name code} {
        set ::env(FAKETTY) 1
        set fd [open_cli]
        test "Interactive CLI: $name" $code
        close_cli $fd
        unset ::env(FAKETTY)
    }

    proc test_interactive_nontty_cli {name code} {
        set fd [open_cli]
        test "Interactive non-TTY CLI: $name" $code
        close_cli $fd
    }

    # Helpers to run tests where stdout is not a tty
    proc write_tmpfile {contents} {
        set tmp [tmpfile "cli"]
        set tmpfd [open $tmp "w"]
        puts -nonewline $tmpfd $contents
        close $tmpfd
        set _ $tmp
    }

    proc _run_cli {host port db opts args} {
        set cmd [rediscli $host $port [list -n $db {*}$args]]
        foreach {key value} $opts {
            if {$key eq "pipe"} {
                set cmd "sh -c \"$value | $cmd\""
            }
            if {$key eq "path"} {
                set cmd "$cmd < $value"
            }
        }

        set fd [open "|$cmd" "r"]
        fconfigure $fd -buffering none
        fconfigure $fd -translation binary
        set resp [read $fd 1048576]
        close $fd
        set _ [format_output $resp]
    }

    proc run_cli {args} {
        _run_cli [srv host] [srv port] $::dbnum {} {*}$args
    }

    # Run redis-cli, let it sample for run_ms, send it SIGINT, and return its
    # stdout up to EOF (used to exercise the Ctrl-C whole-run summary). The
    # child is redis-cli directly (no sh -c wrapper) so the signal reaches it.
    # stdout is drained while waiting so the pipe buffer can never fill and
    # deadlock the child, and the full run_ms elapses so samples are recorded.
    # If errvar is given, stderr is captured to that variable in the caller.
    proc run_cli_sigint {run_ms args} {
        set errvar {}
        if {[lindex $args 0] eq "-errvar"} {
            set errvar [lindex $args 1]
            set args [lrange $args 2 end]
        }
        set redir ""
        if {$errvar ne ""} {
            upvar 1 $errvar errout
            set errfile [tmpfile "cli_err"]
            set redir " 2>$errfile"
        }
        set cmd [rediscli [srv host] [srv port] [list -n $::dbnum {*}$args]]
        set fd [open "|$cmd$redir" "r"]
        fconfigure $fd -translation binary -blocking 0
        set p [lindex [pid $fd] 0]
        set buf ""; set waited 0
        while {$waited < $run_ms} {
            after 50; incr waited 50
            append buf [read $fd]
        }
        exec kill -INT $p
        fconfigure $fd -blocking 1
        append buf [read $fd]
        catch {close $fd}
        if {$errvar ne ""} {
            set efd [open $errfile r]; set errout [read $efd]; close $efd
            file delete $errfile
        }
        return [format_output $buf]
    }

    proc run_cli_with_input_pipe {mode cmd args} {
        if {$mode == "x" } {
            _run_cli [srv host] [srv port] $::dbnum [list pipe $cmd] -x {*}$args
        } elseif {$mode == "X"} {
            _run_cli [srv host] [srv port] $::dbnum [list pipe $cmd] -X tag {*}$args
        }
    }

    proc run_cli_with_input_file {mode path args} {
        if {$mode == "x" } {
            _run_cli [srv host] [srv port] $::dbnum [list path $path] -x {*}$args
        } elseif {$mode == "X"} {
            _run_cli [srv host] [srv port] $::dbnum [list path $path] -X tag {*}$args
        }
    }

    proc run_cli_host_port_db {host port db args} {
        _run_cli $host $port $db {} {*}$args
    }

    proc test_nontty_cli {name code} {
        test "Non-interactive non-TTY CLI: $name" $code
    }

    # Helpers to run tests where stdout is a tty (fake it)
    proc test_tty_cli {name code} {
        set ::env(FAKETTY) 1
        test "Non-interactive TTY CLI: $name" $code
        unset ::env(FAKETTY)
    }

    test_interactive_cli_with_prompt "should find first search result" {
        run_command $fd "keys one\x0D"
        run_command $fd "keys two\x0D"

        puts $fd "\x12" ;# CTRL+R
        read_cli $fd

        puts -nonewline $fd "ey"
        read_cli_until $fd {\(reverse-i-search\): \x1B\[0mk\x1B\[1mey\x1B\[0ms two}
    }

    test_interactive_cli_with_prompt "should find and use the first search result" {
        set now [clock seconds]
        run_command $fd "SET blah \"myvalue\"\x0D"
        run_command $fd "GET blah\x0D"

        puts $fd "\x12" ;# CTRL+R
        read_cli $fd

        puts -nonewline $fd "ET b"
        read_cli_until $fd {\(reverse-i-search\): \x1B\[0mG\x1B\[1mET b\x1B\[0mlah}

        puts $fd "\x0D" ;# ENTER
        read_cli_until $fd {.*"myvalue"\n}
    }

    test_interactive_cli_with_prompt "should be ok if there is no result" {
        puts $fd "\x12" ;# CTRL+R

        set now [clock seconds]
        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        run_command_until $fd "keys \"$now\"\x0D" {.*(empty array).*}
    }

    test_interactive_cli_with_prompt "upon submitting search, (reverse-i-search) prompt should go away" {
        puts $fd "\x12" ;# CTRL+R

        set now [clock seconds]
        read_cli_until $fd {\(reverse-i-search\):}

        run_command_until $fd "keys \"$now\"\x0D" {127\.0\.0\.1:[0-9]*(\[[0-9]])?>}
    }

    test_interactive_cli_with_prompt "should find second search result if user presses ctrl+r again" {
        run_command $fd "keys one\x0D"
        run_command $fd "keys two\x0D"

        puts $fd "\x12" ;# CTRL+R
        read_cli $fd

        puts -nonewline $fd "ey"
        read_cli_until $fd {\(reverse-i-search\): \x1B\[0mk\x1B\[1mey\x1B\[0ms two}

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\): \x1B\[0mk\x1B\[1mey\x1B\[0ms one}
    }

    test_interactive_cli_with_prompt "should find second search result if user presses ctrl+s" {
        set unique [clock microseconds]
        run_command $fd "keys ${unique}-one\x0D"
        run_command $fd "keys ${unique}-two\x0D"

        puts $fd "\x13" ;# CTRL+S
        read_cli $fd

        puts -nonewline $fd $unique
        read_cli_until $fd [format {\(i-search\): \x1B\[0mkeys \x1B\[1m%s\x1B\[0m-one} $unique]

        puts $fd "\x13" ;# CTRL+S
        read_cli_until $fd [format {\(i-search\): \x1B\[0mkeys \x1B\[1m%s\x1B\[0m-two} $unique]
    }

    test_interactive_cli_with_prompt "should exit reverse search if user presses ctrl+g" {
        run_command $fd ""

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        puts $fd "\x07" ;# CTRL+G
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?>}
    }

    test_interactive_cli_with_prompt "should exit reverse search if user presses up arrow" {
        run_command $fd ""

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        puts $fd "\x1B\x5B\x41" ;# up arrow
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?>}
    }

    test_interactive_cli_with_prompt "should exit reverse search if user presses right arrow" {
        run_command $fd ""

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        puts $fd "\x1B\x5B\x42" ;# right arrow
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?>}
    }

    test_interactive_cli_with_prompt "should exit reverse search if user presses down arrow" {
        run_command $fd ""

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        puts $fd "\x1B\x5B\x43" ;# down arrow
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?>}
    }

    test_interactive_cli_with_prompt "should exit reverse search if user presses left arrow" {
        run_command $fd ""

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        puts $fd "\x1B\x5B\x44" ;# left arrow
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?>}
    }

    test_interactive_cli_with_prompt "should disable and persist line if user presses tab" {
        run_command $fd ""

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        puts -nonewline $fd "GET blah"
        read_cli $fd

        puts -nonewline $fd "\x09" ;# TAB
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?> GET blah}
    }

    test_interactive_cli_with_prompt "should disable and persist search result if user presses tab" {
        run_command $fd "GET one\x0D"

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        puts -nonewline $fd "one"
        read_cli $fd

        puts -nonewline $fd "\x09" ;# TAB
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?> GET one}
    }

    test_interactive_cli_with_prompt "should disable and persist line and move the cursor if user presses tab" {
        run_command $fd ""

        puts $fd "\x12" ;# CTRL+R
        read_cli_until $fd {\(reverse-i-search\):}

        puts -nonewline $fd "GET blah"
        read_cli $fd

        puts -nonewline $fd "\x09" ;# TAB
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?> GET blah}

        puts -nonewline $fd "suffix"
        read_cli_until $fd {127\.0\.0\.1:[0-9]*(\[[0-9]])?> GET blahsuffix}
    }

    test_interactive_cli "INFO response should be printed raw" {
        set lines [split [run_command $fd info] "\n"]
        foreach line $lines {
            # Info lines end in \r\n, so they now end in \r.
            if {![regexp {^\r$|^#|^[^#:]+:} $line]} {
                fail "Malformed info line: $line"
            }
        }
    }

    test_interactive_cli "Status reply" {
        assert_equal "OK" [run_command $fd "set key foo"]
    }

    test_interactive_cli "Integer reply" {
        assert_equal "(integer) 1" [run_command $fd "incr counter"]
    }

    test_interactive_cli "Bulk reply" {
        r set key foo
        assert_equal "\"foo\"" [run_command $fd "get key"]
    }

    test_interactive_cli "Multi-bulk reply" {
        r rpush list foo
        r rpush list bar
        assert_equal "1) \"foo\"\n2) \"bar\"" [run_command $fd "lrange list 0 -1"]
    }

    test_interactive_cli "Parsing quotes" {
        assert_equal "OK" [run_command $fd "set key \"bar\""]
        assert_equal "bar" [r get key]
        assert_equal "OK" [run_command $fd "set key \" bar \""]
        assert_equal " bar " [r get key]
        assert_equal "OK" [run_command $fd "set key \"\\\"bar\\\"\""]
        assert_equal "\"bar\"" [r get key]
        assert_equal "OK" [run_command $fd "set key \"\tbar\t\""]
        assert_equal "\tbar\t" [r get key]

        # invalid quotation
        assert_equal "Invalid argument(s)" [run_command $fd "get \"\"key"]
        assert_equal "Invalid argument(s)" [run_command $fd "get \"key\"x"]

        # quotes after the argument are weird, but should be allowed
        assert_equal "OK" [run_command $fd "set key\"\" bar"]
        assert_equal "bar" [r get key]
    }

    test_interactive_cli "Subscribed mode" {
        if {$::force_resp3} {
            run_command $fd "hello 3"
        }

        set reading "Reading messages... (press Ctrl-C to quit or any key to type command)\r"
        set erase "\033\[K"; # Erases the "Reading messages..." line.

        # Subscribe to some channels.
        set sub1 "1) \"subscribe\"\n2) \"ch1\"\n3) (integer) 1\n"
        set sub2 "1) \"subscribe\"\n2) \"ch2\"\n3) (integer) 2\n"
        set sub3 "1) \"subscribe\"\n2) \"ch3\"\n3) (integer) 3\n"
        assert_equal $sub1$sub2$sub3$reading \
            [run_command $fd "subscribe ch1 ch2 ch3"]

        # Receive pubsub message.
        r publish ch2 hello
        set message "1) \"message\"\n2) \"ch2\"\n3) \"hello\"\n"
        assert_equal $erase$message$reading [read_cli $fd]

        # Unsubscribe some.
        set unsub1 "1) \"unsubscribe\"\n2) \"ch1\"\n3) (integer) 2\n"
        set unsub2 "1) \"unsubscribe\"\n2) \"ch2\"\n3) (integer) 1\n"
        assert_equal $erase$unsub1$unsub2$reading \
            [run_command $fd "unsubscribe ch1 ch2"]

        run_command $fd "hello 2"

        # Command forbidden in subscribed mode (RESP2).
        set err "(error) ERR Can't execute 'get': only (P|S)SUBSCRIBE / (P|S)UNSUBSCRIBE / PING / QUIT / RESET are allowed in this context\n"
        assert_equal $erase$err$reading [run_command $fd "get k"]

        # Command allowed in subscribed mode.
        set pong "1) \"pong\"\n2) \"\"\n"
        assert_equal $erase$pong$reading [run_command $fd "ping"]

        # Reset exits subscribed mode.
        assert_equal ${erase}RESET [run_command $fd "reset"]
        assert_equal PONG [run_command $fd "ping"]

        # Check TTY output of push messages in RESP3 has ")" prefix (to be changed to ">" in the future).
        assert_match "1#*" [run_command $fd "hello 3"]
        set sub1 "1) \"subscribe\"\n2) \"ch1\"\n3) (integer) 1\n"
        assert_equal $sub1$reading \
            [run_command $fd "subscribe ch1"]
    }

    test_interactive_nontty_cli "Subscribed mode" {
        # Raw output and no "Reading messages..." info message.
        # Use RESP3 in this test case.
        assert_match {*proto 3*} [run_command $fd "hello 3"]

        # Subscribe to some channels.
        set sub1 "subscribe\nch1\n1"
        set sub2 "subscribe\nch2\n2"
        assert_equal $sub1\n$sub2 \
            [run_command $fd "subscribe ch1 ch2"]

        assert_equal OK [run_command $fd "client tracking on"]
        assert_equal OK [run_command $fd "set k 42"]
        assert_equal 42 [run_command $fd "get k"]

        # Interleaving invalidate and pubsub messages.
        r publish ch1 hello
        r del k
        r publish ch2 world
        set message1 "message\nch1\nhello"
        set invalidate "invalidate\nk"
        set message2 "message\nch2\nworld"
        assert_equal $message1\n$invalidate\n$message2\n [read_cli $fd]

        # Unsubscribe all.
        set unsub1 "unsubscribe\nch1\n1"
        set unsub2 "unsubscribe\nch2\n0"
        assert_equal $unsub1\n$unsub2 [run_command $fd "unsubscribe ch1 ch2"]
    }

    test_tty_cli "Status reply" {
        assert_equal "OK" [run_cli set key bar]
        assert_equal "bar" [r get key]
    }

    test_tty_cli "Integer reply" {
        r del counter
        assert_equal "(integer) 1" [run_cli incr counter]
    }

    test_tty_cli "Bulk reply" {
        r set key "tab\tnewline\n"
        assert_equal "\"tab\\tnewline\\n\"" [run_cli get key]
    }

    test_tty_cli "Multi-bulk reply" {
        r del list
        r rpush list foo
        r rpush list bar
        assert_equal "1) \"foo\"\n2) \"bar\"" [run_cli lrange list 0 -1]
    }

    test_tty_cli "Read last argument from pipe" {
        assert_equal "OK" [run_cli_with_input_pipe x "echo foo" set key]
        assert_equal "foo\n" [r get key]

        assert_equal "OK" [run_cli_with_input_pipe X "echo foo" set key2 tag]
        assert_equal "foo\n" [r get key2]
    }

    test_tty_cli "Read last argument from file" {
        set tmpfile [write_tmpfile "from file"]

        assert_equal "OK" [run_cli_with_input_file x $tmpfile set key]
        assert_equal "from file" [r get key]

        assert_equal "OK" [run_cli_with_input_file X $tmpfile set key2 tag]
        assert_equal "from file" [r get key2]

        file delete $tmpfile
    }

    test_tty_cli "Escape character in JSON mode" {
        # reverse solidus
        r hset solidus \/ \/
        assert_equal \/ \/ [run_cli hgetall solidus]
        set escaped_reverse_solidus \"\\"
        assert_equal $escaped_reverse_solidus $escaped_reverse_solidus [run_cli --json hgetall \/]
        # non printable (0xF0 in ISO-8859-1, not UTF-8(0xC3 0xB0))
        set eth "\u00f0\u0065"
        r hset eth test $eth
        assert_equal \"\\xf0e\" [run_cli hget eth test]
        assert_equal \"\u00f0e\" [run_cli --json hget eth test]
        assert_equal \"\\\\xf0e\" [run_cli --quoted-json hget eth test]
        # control characters
        r hset control test "Hello\x00\x01\x02\x03World"
        assert_equal \"Hello\\u0000\\u0001\\u0002\\u0003World" [run_cli --json hget control test]
        # non-string keys
        r hset numkey 1 One
        assert_equal \{\"1\":\"One\"\} [run_cli --json hgetall numkey]
        # non-string, non-printable keys
        r hset npkey "K\u0000\u0001ey" "V\u0000\u0001alue"
        assert_equal \{\"K\\u0000\\u0001ey\":\"V\\u0000\\u0001alue\"\} [run_cli --json hgetall npkey]
        assert_equal \{\"K\\\\x00\\\\x01ey\":\"V\\\\x00\\\\x01alue\"\} [run_cli --quoted-json hgetall npkey]
    }

    test_nontty_cli "Status reply" {
        assert_equal "OK" [run_cli set key bar]
        assert_equal "bar" [r get key]
    }

    test_nontty_cli "Integer reply" {
        r del counter
        assert_equal "1" [run_cli incr counter]
    }

    test_nontty_cli "Bulk reply" {
        r set key "tab\tnewline\n"
        assert_equal "tab\tnewline" [run_cli get key]
    }

    test_tty_cli "Big number reply" {
        assert_equal "(big number) 1234567999999999999999999999999999999" [run_cli -3 eval {return {big_number=ARGV[1]}} 0 1234567999999999999999999999999999999]
    }

    test_nontty_cli "Big number reply" {
        assert_equal "1234567999999999999999999999999999999" [run_cli -3 eval {return {big_number=ARGV[1]}} 0 1234567999999999999999999999999999999]
        assert_equal "1234567999999999999999999999999999999" [run_cli -3 --csv eval {return {big_number=ARGV[1]}} 0 1234567999999999999999999999999999999]
        assert_equal {"1234567999999999999999999999999999999"} [run_cli --json eval {return {big_number=ARGV[1]}} 0 1234567999999999999999999999999999999]
    }

    test_nontty_cli "Multi-bulk reply" {
        r del list
        r rpush list foo
        r rpush list bar
        assert_equal "foo\nbar" [run_cli lrange list 0 -1]
    }

if {!$::tls} { ;# fake_redis_node doesn't support TLS
    test_nontty_cli "ASK redirect test" {
        # Set up two fake Redis nodes.
        set tclsh [info nameofexecutable]
        set script "tests/helpers/fake_redis_node.tcl"
        set port1 [find_available_port $::baseport $::portcount]
        set port2 [find_available_port $::baseport $::portcount]
        set p1 [exec $tclsh $script $port1 \
                "SET foo bar" "-ASK 12182 127.0.0.1:$port2" &]
        set p2 [exec $tclsh $script $port2 \
                "ASKING" "+OK" \
                "SET foo bar" "+OK" &]
        # Make sure both fake nodes have started listening
        wait_for_condition 50 50 {
            [catch {close [socket "127.0.0.1" $port1]}] == 0 && \
            [catch {close [socket "127.0.0.1" $port2]}] == 0
        } else {
            fail "Failed to start fake Redis nodes"
        }
        # Run the cli
        assert_equal "OK" [run_cli_host_port_db "127.0.0.1" $port1 0 -c SET foo bar]
    }
}

    test_nontty_cli "Quoted input arguments" {
        r set "\x00\x00" "value"
        assert_equal "value" [run_cli --quoted-input get {"\x00\x00"}]
    }

    test_nontty_cli "No accidental unquoting of input arguments" {
        run_cli --quoted-input set {"\x41\x41"} quoted-val
        run_cli set {"\x41\x41"} unquoted-val
        assert_equal "quoted-val" [r get AA]
        assert_equal "unquoted-val" [r get {"\x41\x41"}]
    }

    test_nontty_cli "Invalid quoted input arguments" {
        catch {run_cli --quoted-input set {"Unterminated}} err
        assert_match {*exited abnormally*} $err

        # A single arg that unquotes to two arguments is also not expected
        catch {run_cli --quoted-input set {"arg1" "arg2"}} err
        assert_match {*exited abnormally*} $err
    }

    test_nontty_cli "Read last argument from pipe" {
        assert_equal "OK" [run_cli_with_input_pipe x "echo foo" set key]
        assert_equal "foo\n" [r get key]

        assert_equal "OK" [run_cli_with_input_pipe X "echo foo" set key2 tag]
        assert_equal "foo\n" [r get key2]
    }

    test_nontty_cli "Read last argument from file" {
        set tmpfile [write_tmpfile "from file"]

        assert_equal "OK" [run_cli_with_input_file x $tmpfile set key]
        assert_equal "from file" [r get key]

        assert_equal "OK" [run_cli_with_input_file X $tmpfile set key2 tag]
        assert_equal "from file" [r get key2]

        file delete $tmpfile
    }

    test_nontty_cli "Latency CSV default is legacy, percentiles opt-in" {
        # CSV defaults to the legacy bare "min,max,avg,count" (4 fields, no
        # header, no index) so existing --csv parsers are byte-unaffected. The
        # rich header/index/percentile format is opt-in.
        set out [run_cli --csv -i 1 --latency]
        set lines [split [string trim $out] "\n"]
        assert_equal 1 [llength $lines]
        set f [split [string trim [lindex $lines 0]] ","]
        assert_equal 4 [llength $f]
        assert {[string is double -strict [lindex $f 0]]}

        # "auto" opts in to the rich format: header + index + ceiling columns.
        set out [run_cli --csv -i 1 --latency --latency-percentiles auto]
        assert_equal {idx min max avg samples p99 p99.9 p99.99 p99.999} \
            [split [string trim [lindex [split [string trim $out] "\n"] 0]] ","]

        # An explicit list: header is exactly the requested set + idx.
        set out [run_cli --csv -i 1 --latency --latency-percentiles 50,99]
        set lines [split [string trim $out] "\n"]
        assert_equal {idx min max avg samples p50 p99} \
            [split [string trim [lindex $lines 0]] ","]
        set row [split [string trim [lindex $lines 1]] ","]
        assert_equal 7 [llength $row]
        assert_equal 0 [lindex $row 0]                 ;# first index is 0
        lassign $row idx min max avg count p50 p99
        foreach v [list $min $max $avg $p50 $p99] {
            assert {[string is double -strict $v]}
            assert {$v >= 0}
        }
        assert {$p50 <= $p99}

        # "none" is the legacy bare format too (explicit opt-out).
        set out [run_cli --csv -i 1 --latency --latency-percentiles none]
        assert_equal 4 [llength \
            [split [string trim [lindex [split [string trim $out] "\n"] 0]] ","]]
    }

    test_nontty_cli "Latency RAW mode stays byte-stable" {
        # --raw is machine-read; it must keep the legacy layout: no header, no
        # index, and no percentiles unless explicitly requested. Default is the
        # bare "min max avg count" (4 fields) on a single line.
        set out [run_cli --raw -i 1 --latency]
        set lines [split [string trim $out] "\n"]
        assert_equal 1 [llength $lines]
        set fields [split [string trim [lindex $lines 0]]]
        assert_equal 4 [llength $fields]
        assert {[string is double -strict [lindex $fields 0]]}

        # An explicit list appends percentile columns after count (still no
        # header, still no index): "min max avg count p50 p99" = 6 fields.
        set out [run_cli --raw -i 1 --latency --latency-percentiles 50,99]
        set fields [split [string trim [lindex [split [string trim $out] "\n"] 0]]]
        assert_equal 6 [llength $fields]
    }

    test_nontty_cli "Latency JSON default is legacy, percentiles opt-in" {
        # Default JSON is the legacy object (no idx, no type, no percentiles).
        set out [run_cli --json -i 1 --latency]
        assert_match {*"min":*"count":*} $out
        assert {[string first "idx" $out] == -1}
        assert {[string first "percentiles" $out] == -1}

        # "auto" opts in to a typed sample object with idx + percentiles.
        set out [run_cli --json -i 1 --latency --latency-percentiles auto]
        assert_match {*"type": "sample"*"idx":*"percentiles":*"99":*} $out

        # An explicit list echoes its labels verbatim ("99.9" stays "99.9").
        set out [run_cli --json -i 1 --latency --latency-percentiles 50,99.9]
        assert_match {*"percentiles":*"50":*"99.9":*} $out
    }

    test_nontty_cli "Latency auto percentiles gate on sample count" {
        # Sample long enough to clear the 100-sample floor for p99 but stay well
        # under the 1000 needed for p99.9. Assertions are keyed off the actual
        # sample count so they hold regardless of the machine's sampling rate.
        set out [run_cli --csv -i 3 --latency --latency-percentiles auto]
        set lines [split [string trim $out] "\n"]
        set hdr [split [string trim [lindex $lines 0]] ","]
        set row [split [string trim [lindex $lines 1]] ","]
        set samples [lindex $row 4]
        set p99 [lindex $row [lsearch $hdr p99]]
        set p999 [lindex $row [lsearch $hdr p99.9]]
        if {$samples > 100} {
            assert {[string is double -strict $p99]} ;# p99 populated once > 100
        } else {
            assert_equal {} $p99
        }
        assert_equal {} $p999                        ;# > 1000 unreachable here
    }

    test_nontty_cli "Latency Ctrl-C prints a whole-run summary" {
        # In --latency-history the loop runs until interrupted; SIGINT must emit
        # a cumulative summary over ALL samples (not just the last window). Use
        # JSON so the summary lands on stdout with a stable shape.
        # Sub-second interval so several window boundaries land inside the run
        # window regardless of process-startup latency (avoids a flaky race on
        # the range-object assertion below). Percentiles opt-in enables the
        # rich summary (legacy/default emits no summary).
        set out [run_cli_sigint 1500 --latency-history --json -i 0.2 \
                     --latency-percentiles auto]
        set lines [split [string trim $out] "\n"]
        # Exactly one summary object, and it is the last line emitted.
        set summaries [lsearch -all -inline $lines {*"type": "summary"*}]
        assert_equal 1 [llength $summaries]
        assert_match {*"type": "summary"*} [lindex $lines end]
        # A window boundary emits a typed range object (the interval elapsed).
        assert_match {*"type": "range"*} $out
        # Its count must be >= any per-window count (proves it is cumulative).
        regexp {"count": (\d+)} [lindex $summaries 0] -> sum_count
        set max_window 0
        foreach l $lines {
            if {[regexp {"type": "summary"} $l]} continue
            if {[regexp {"count": (\d+)} $l -> c] && $c > $max_window} {
                set max_window $c
            }
        }
        assert {$sum_count >= $max_window}
    }

    test_nontty_cli "Latency RAW Ctrl-C keeps stdout byte-clean, summary on stderr" {
        # With percentiles requested for --raw the whole-run summary must NOT
        # pollute stdout (machine-read); it is written to stderr instead, and
        # every stdout data line stays index/header-free ("min max avg count p99"
        # = 5 fields), never a "summary" line.
        set out [run_cli_sigint 1000 -errvar err --latency-history --raw -i 1 \
                     --latency-percentiles 99]
        assert {[string first "summary" $out] == -1}
        assert_match {*summary min:*} $err
        foreach l [split [string trim $out] "\n"] {
            if {[string match "*range*" $l]} continue      ;# legacy " -- range"
            assert_equal 5 [llength [split [string trim $l]]]
        }
    }

    test_nontty_cli "Latency STANDARD box renders a Unicode table" {
        # STANDARD output is reachable under FAKETTY; on a UTF-8 locale it draws
        # a box-drawing table with a header and, on Ctrl-C, a summary box.
        set ::env(FAKETTY) 1
        set ::env(LC_ALL) "C.UTF-8"
        set ok [catch {set out [run_cli_sigint 1000 --latency]} e]
        catch {unset ::env(LC_ALL)}
        catch {unset ::env(FAKETTY)}
        if {$ok} { error $e } ;# restore env even if the run threw
        assert_match "*\xe2\x94\x82*" $out          ;# vertical bar present
        assert_match "*\xe2\x94\x8c*" $out          ;# top-left corner present
        assert_match {*idx*min*max*avg*samples*} $out
        assert_match {*Summary (all samples):*} $out
    }

    test_nontty_cli "Latency STANDARD box falls back to ASCII under C locale" {
        # A non-UTF-8 locale must degrade to an ASCII box (no Unicode bytes).
        set ::env(FAKETTY) 1
        set ::env(LC_ALL) "C"
        set ok [catch {set out [run_cli_sigint 1000 --latency]} e]
        catch {unset ::env(LC_ALL)}
        catch {unset ::env(FAKETTY)}
        if {$ok} { error $e } ;# restore env even if the run threw
        assert {[string first "\xe2\x94" $out] == -1} ;# no Unicode box bytes
        assert_match {*+*-*+*} $out                   ;# ASCII corners/rules
        assert_match {*Summary (all samples):*} $out
    }

    test_nontty_cli "Latency tty 'none' restores the legacy single line" {
        # On a tty, --latency-percentiles none is a full escape hatch: the exact
        # historical "min: .. max: .. avg: .. (N samples)" line, no box, no idx,
        # and no Ctrl-C summary.
        set ::env(FAKETTY) 1
        set ok [catch {set out \
            [run_cli_sigint 1000 --latency --latency-percentiles none]} e]
        catch {unset ::env(FAKETTY)}
        if {$ok} { error $e }
        assert_match {*min:*max:*avg:*samples)*} $out
        assert {[string first "\xe2\x94" $out] == -1}  ;# no Unicode box
        assert {[string first "|" $out] == -1}         ;# no ASCII box either
        assert {[string first "Summary" $out] == -1}   ;# no summary (exact legacy)
    }

    test_nontty_cli "Latency mode rejects invalid percentiles" {
        # The argument is validated during option parsing, before any server
        # connection or the sampling loop, so each invocation exits immediately
        # with a nonzero status; exec folds the stderr message into $output.
        foreach bad {bogus nan inf -1 101} {
            set cmd [rediscli [srv host] [srv port] \
                [list --latency --latency-percentiles 50,$bad]]
            catch {exec {*}$cmd} output
            assert_match "*Invalid percentile*" $output
        }
    }

    test_nontty_cli "Test command-line hinting - latest server" {
        # cli will connect to the running server and will use COMMAND DOCS
        catch {run_cli --test_hint_file tests/assets/test_cli_hint_suite.txt} output
        assert_match "*SUCCESS*" $output
    }

    test_nontty_cli "Test command-line hinting - no server" {
        # cli will fail to connect to the server and will use the cached commands.c
        catch {run_cli -p 123 --test_hint_file tests/assets/test_cli_hint_suite.txt} output
        assert_match "*SUCCESS*" $output
    }

    test_nontty_cli "Test command-line hinting - old server" {
        # cli will connect to the server but will not use COMMAND DOCS,
        # and complete the missing info from the cached commands.c
        r ACL setuser clitest on nopass +@all -command|docs
        catch {run_cli --user clitest -a nopass --no-auth-warning --test_hint_file tests/assets/test_cli_hint_suite.txt} output
        assert_match "*SUCCESS*" $output
        r acl deluser clitest
    }

if {!$::tls} { ;# fake_redis_node doesn't support TLS
    # RESP2 encoders for building COMMAND DOCS reply fixtures. Tcl TCP
    # sockets default to {auto crlf} output translation, so LF-only
    # separators become \r\n on the wire — valid RESP — without binary
    # mode. The bulk encoder uses [string length] which counts characters;
    # this equals the byte count RESP requires only for ASCII text, so
    # bulk-string contents must not contain CR, LF, or multi-byte chars.
    proc cmddocs_bulk {s} {
        return "\$[string length $s]\n$s\n"
    }
    proc cmddocs_multiline_bulk {s} {
        # Tcl's auto-crlf translation adds one wire byte for every LF in the
        # payload, so include those bytes in the RESP bulk length.
        set len [expr {[string length $s] + [regexp -all {\n} $s]}]
        return "\$$len\n$s\n"
    }
    proc cmddocs_array {elements} {
        return "*[llength $elements]\n[join $elements {}]"
    }

    proc legacy_command_entry {name arity} {
        return [cmddocs_array [list \
            [cmddocs_bulk $name] ":$arity\n" [cmddocs_array {}] \
            ":0\n" ":0\n" ":0\n"]]
    }

    proc run_legacy_help_test {target entries expect_present} {
        set tclsh [info nameofexecutable]
        set script "tests/helpers/fake_redis_node.tcl"
        set port [find_available_port $::baseport $::portcount]
        set info [cmddocs_multiline_bulk "# Server\nredis_version:6.0.0\n"]
        set command_reply [cmddocs_array $entries]
        set traffic [list "COMMAND DOCS" "-ERR unknown subcommand" \
            "INFO SERVER" [string range $info 0 end-1] \
            "COMMAND" [string range $command_reply 0 end-1]]
        set traffic_file [write_tmpfile $traffic]
        set nodepid ""
        set test_err [catch {
            set nodepid [exec $tclsh $script $port --traffic-file $traffic_file &]
            wait_for_condition 50 50 {
                [catch {close [socket "127.0.0.1" $port]}] == 0
            } else {
                fail "Failed to start fake Redis node"
            }

            set cmd [rediscli "127.0.0.1" $port [list -2 -n 0 help $target]]
            set code [catch {exec {*}$cmd 2>@1} output]
            assert_equal 0 $code
            assert {[string length $output] < 4096}
            assert_equal $expect_present [string match "*$target*" $output]
        } test_msg test_opts]
        if {$nodepid ne ""} { catch {exec kill $nodepid} }
        if {[file exists $traffic_file]} { file delete $traffic_file }
        if {$test_err} {
            return -options $test_opts $test_msg
        }
    }

    # A valid command spec whose argument hint ("synarg123") cannot come
    # from the fallback command table, proving the CLI parsed server docs.
    proc cmddocs_syntest_spec {} {
        set argmap [cmddocs_array [list \
            [cmddocs_bulk name] [cmddocs_bulk synarg123] \
            [cmddocs_bulk type] [cmddocs_bulk string]]]
        return [cmddocs_array [list \
            [cmddocs_bulk summary] [cmddocs_bulk "synthetic test command"] \
            [cmddocs_bulk since]   [cmddocs_bulk "1.0.0"] \
            [cmddocs_bulk group]   [cmddocs_bulk generic] \
            [cmddocs_bulk arguments] [cmddocs_array [list $argmap]]]]
    }

    # Build a COMMAND DOCS reply for a given fixture. Each malformed
    # fixture places the defect before the SYNTEST sentinel where
    # structurally possible, so the sentinel proves that commands
    # following a malformed spec remain usable. The exception is oddlen,
    # where the dangling top-level element must be last.
    proc cmddocs_reply {mode} {
        set sentinel_entries [list \
            [cmddocs_bulk SYNTEST] [cmddocs_syntest_spec]]

        switch -- $mode {
            nested {
                # foo|bar claims nested "subcommands" with 64 entries.
                # cliCountCommands() reserves space for one level only,
                # so an unfixed client overflows during the fill pass.
                set grandchildren {}
                for {set i 0} {$i < 64} {incr i} {
                    lappend grandchildren [cmddocs_bulk "foo|bar|baz$i"]
                    lappend grandchildren [cmddocs_array {}]
                }
                set sub_spec [cmddocs_array [list \
                    [cmddocs_bulk subcommands] \
                    [cmddocs_array $grandchildren]]]
                set subs [cmddocs_array [list \
                    [cmddocs_bulk "foo|bar"] $sub_spec]]
                set cmd_spec [cmddocs_array [list \
                    [cmddocs_bulk subcommands] $subs]]
                return [cmddocs_array [list \
                    [cmddocs_bulk foo] $cmd_spec \
                    {*}$sentinel_entries]]
            }
            oddlen {
                # 5 elements (odd): foo pair, sentinel pair, then a
                # dangling element with no value — exercises the
                # i+1 < elements guard in the top-level loop.
                return [cmddocs_array [list \
                    [cmddocs_bulk foo] [cmddocs_array {}] \
                    {*}$sentinel_entries \
                    [cmddocs_bulk extra]]]
            }
            oddspec {
                # foo's spec map has 3 elements (odd); the dangling key
                # is "subcommands" — the only key cliCountCommands()
                # dereferences, so this makes the counting pass itself
                # read past the array.
                set cmd_spec [cmddocs_array [list \
                    [cmddocs_bulk summary] [cmddocs_bulk "a summary"] \
                    [cmddocs_bulk subcommands]]]
                return [cmddocs_array [list \
                    [cmddocs_bulk foo] $cmd_spec \
                    {*}$sentinel_entries]]
            }
            oddsubs {
                # "subcommands" map has 3 elements (odd): one complete
                # pair and a trailing name with no spec — exercises the
                # i+1 < elements guard inside the subcommands loop.
                set subs [cmddocs_array [list \
                    [cmddocs_bulk "foo|bar"] [cmddocs_array {}] \
                    [cmddocs_bulk "foo|extra"]]]
                set cmd_spec [cmddocs_array [list \
                    [cmddocs_bulk subcommands] $subs]]
                return [cmddocs_array [list \
                    [cmddocs_bulk foo] $cmd_spec \
                    {*}$sentinel_entries]]
            }
            oddargs {
                # Argument map has 3 elements (odd): "name" has a value
                # but "type" does not — exercises the i+1 < elements
                # guard in cliAddCommandDocArg().
                set argmap [cmddocs_array [list \
                    [cmddocs_bulk name] [cmddocs_bulk myarg] \
                    [cmddocs_bulk type]]]
                set cmd_spec [cmddocs_array [list \
                    [cmddocs_bulk arguments] \
                    [cmddocs_array [list $argmap]]]]
                return [cmddocs_array [list \
                    [cmddocs_bulk foo] $cmd_spec \
                    {*}$sentinel_entries]]
            }
            wellformed {
                set child_arg [cmddocs_array [list \
                    [cmddocs_bulk name] [cmddocs_bulk childval] \
                    [cmddocs_bulk type] [cmddocs_bulk string]]]
                set child_spec [cmddocs_array [list \
                    [cmddocs_bulk summary] [cmddocs_bulk "child command"] \
                    [cmddocs_bulk since]   [cmddocs_bulk "1.0.0"] \
                    [cmddocs_bulk group]   [cmddocs_bulk generic] \
                    [cmddocs_bulk arguments] \
                    [cmddocs_array [list $child_arg]]]]
                set parent_arg [cmddocs_array [list \
                    [cmddocs_bulk name] [cmddocs_bulk parentkey] \
                    [cmddocs_bulk type] [cmddocs_bulk key]]]
                set subs [cmddocs_array [list \
                    [cmddocs_bulk "SYNPARENT|CHILD"] $child_spec]]
                set parent_spec [cmddocs_array [list \
                    [cmddocs_bulk summary] [cmddocs_bulk "parent command"] \
                    [cmddocs_bulk since]   [cmddocs_bulk "1.0.0"] \
                    [cmddocs_bulk group]   [cmddocs_bulk generic] \
                    [cmddocs_bulk arguments] \
                    [cmddocs_array [list $parent_arg]] \
                    [cmddocs_bulk subcommands] $subs]]
                return [cmddocs_array [list \
                    [cmddocs_bulk SYNPARENT] $parent_spec]]
            }
            default {
                error "Unknown COMMAND DOCS fixture: $mode"
            }
        }
    }

    # Shared test runner: starts a fake node with a crafted COMMAND DOCS
    # reply, runs redis-cli against it, and checks for crashes, sanitizer
    # diagnostics, and the expected hint output. Cleanup is guaranteed
    # even when setup fails partway through.
    #
    # hints: Tcl list of hint-suite lines, each in {"input" "expected"}
    #        format.  Joined with newlines before writing to a temp file.
    proc run_cmddocs_test {mode hints} {
        set tclsh [info nameofexecutable]
        set script "tests/helpers/fake_redis_node.tcl"
        set port [find_available_port $::baseport $::portcount]

        # Strip trailing \n — puts adds one back, and the socket's
        # default CRLF translation restores \r\n on the wire.
        set reply [string range [cmddocs_reply $mode] 0 end-1]

        # Isolate authentication: save and clear REDISCLI_AUTH so an
        # inherited value does not inject an AUTH before COMMAND DOCS.
        set had_auth [info exists ::env(REDISCLI_AUTH)]
        if {$had_auth} {
            set saved_auth $::env(REDISCLI_AUTH)
            unset ::env(REDISCLI_AUTH)
        }

        set nodepid ""
        set suite ""
        set setup_err [catch {
            set nodepid [exec $tclsh $script $port \
                "COMMAND DOCS" $reply &]
            wait_for_condition 50 50 {
                [catch {close [socket "127.0.0.1" $port]}] == 0
            } else {
                error "Failed to start fake Redis node"
            }

            set hint_text [join $hints "\n"]
            set suite [write_tmpfile "$hint_text\n"]
            # -2: force RESP2.  -n 0: database 0.  Together these
            # ensure COMMAND DOCS is the only command on the wire.
            set cmd [rediscli "127.0.0.1" $port \
                [list -2 -n 0 --test_hint_file $suite]]
            set code [catch {exec {*}$cmd 2>@1} output opts]
        } setup_msg setup_opts]

        # Guaranteed cleanup regardless of errors above. Each step is
        # caught individually so a failure in one does not skip the rest.
        if {$nodepid ne ""} { catch {exec kill $nodepid} }
        if {$had_auth} { set ::env(REDISCLI_AUTH) $saved_auth }
        set cleanup_err [catch {
            if {$suite ne "" && [file exists $suite]} { file delete $suite }
        } cleanup_msg cleanup_opts]

        if {$setup_err} { return -options $setup_opts $setup_msg }

        # A fatal signal indicates a crash.
        if {$code != 0 &&
            [lindex [dict get $opts -errorcode] 0] eq "CHILDKILLED"} {
            fail "redis-cli crashed ($mode): $output"
        }
        # Match ASan/UBSan diagnostics in the output. These can occur
        # with or without a nonzero exit; checking both the output and
        # the exit status catches recoverable findings that exit zero.
        # LeakSanitizer uses a different title and is caught only by
        # the exit-status check below.
        if {[string match "*ERROR: AddressSanitizer*" $output] ||
            [string match "*runtime error:*" $output]} {
            fail "Sanitizer report ($mode): $output"
        }
        if {$code != 0} {
            fail "redis-cli exited with error ($mode): $output"
        }
        assert_match "*SUCCESS*" $output

        if {$cleanup_err} { return -options $cleanup_opts $cleanup_msg }
    }

    # Verify that redis-cli handles malformed COMMAND DOCS replies, including
    # excessive subcommand nesting and incomplete key/value pairs.
    # Each reply includes a SYNTEST command whose hint confirms that the CLI
    # used the supplied documentation instead of its built-in fallback table.
    foreach mode {nested oddlen oddspec oddsubs oddargs} {
        test "redis-cli survives malformed COMMAND DOCS reply ($mode)" {
            run_cmddocs_test $mode {{"SYNTEST " "synarg123"}}
        }
    }

    # Verify that ordinary first-level subcommands and arguments are
    # parsed correctly — the defensive guards must not break the normal
    # case.
    test "redis-cli parses well-formed COMMAND DOCS with subcommands" {
        run_cmddocs_test wellformed \
            {{"SYNPARENT " "parentkey"} {"SYNPARENT CHILD " "childval"}}
    }

    # cliSwitchProto() walks the HELLO 3 reply in key/value pairs; a
    # dangling "version" key must not make it read past the element array.
    test "redis-cli survives an odd-length HELLO 3 reply" {
        set tclsh [info nameofexecutable]
        set script "tests/helpers/fake_redis_node.tcl"
        set port [find_available_port $::baseport $::portcount]
        set hello [cmddocs_array [list \
            [cmddocs_bulk server] [cmddocs_bulk redis] \
            [cmddocs_bulk version]]]
        set pid [exec $tclsh $script $port \
            "HELLO 3" [string range $hello 0 end-1] "PING" "+PONG" &]
        wait_for_condition 50 50 {
            [catch {close [socket "127.0.0.1" $port]}] == 0
        } else {
            catch {exec kill $pid}
            fail "Failed to start fake Redis node"
        }
        catch {exec {*}[rediscli "127.0.0.1" $port {-3 -n 0 PING}] 2>@1} output
        catch {exec kill $pid}
        assert_equal "PONG" $output
    }

    test "redis-cli bounds hostile legacy help entries and arities" {
        # A small valid entry confirms the fake INFO and COMMAND replies are
        # parsed and the legacy integration path is actually reached.
        run_legacy_help_test SAFEENTRY [list [legacy_command_entry SAFEENTRY 2]] 1
        run_legacy_help_test EVILCMD [list \
            [legacy_command_entry EVILCMD 1000000] \
            [legacy_command_entry SAFEENTRY 2]] 0
        run_legacy_help_test EVILMIN [list \
            [legacy_command_entry EVILMIN -9223372036854775808] \
            [legacy_command_entry SAFEENTRY 2]] 0

        # Arity-1 entries with no key argument generate no params text. They
        # still exercise the dedupe and allocation work, so verify the scan
        # limit itself and not only the per-command arity bound.
        set many_entries [list [legacy_command_entry SAFEENTRY 2]]
        for {set i 0} {$i < 4096} {incr i} {
            lappend many_entries [legacy_command_entry "INJECTED$i" 1]
        }
        run_legacy_help_test INJECTED4094 $many_entries 1
        run_legacy_help_test INJECTED4095 $many_entries 0
    }
}

    proc test_redis_cli_rdb_dump {functions_only} {
        r flushdb
        r function flush

        if {!$::external} {
            set lines [count_log_lines 0]
        }
        set dir [lindex [r config get dir] 1]

        assert_equal "OK" [r debug populate 100000 key 1000]
        assert_equal "lib1" [r function load "#!lua name=lib1\nredis.register_function('func1', function() return 123 end)"]
        if {$functions_only} {
            set args "--functions-rdb $dir/cli.rdb"
        } else {
            set args "--rdb $dir/cli.rdb"
        }
        catch {run_cli {*}$args} output
        assert_match {*Transfer finished with success*} $output

        # If server enabled diskless sync, it should transfer the RDB by RDB channel
        # since server will automatically apply this optimization for rdb-only.
        if {[r config get repl-diskless-sync] == "yes" && !$::external} {
            verify_log_message 0 "*replicas sockets (rdb-channel)*" $lines
        }

        file delete "$dir/dump.rdb"
        file rename "$dir/cli.rdb" "$dir/dump.rdb"

        assert_equal "OK" [r set should-not-exist 1]
        assert_equal "should_not_exist_func" [r function load "#!lua name=should_not_exist_func\nredis.register_function('should_not_exist_func', function() return 456 end)"]
        assert_equal "OK" [r debug reload nosave]
        assert_equal {} [r get should-not-exist]
        assert_equal {{library_name lib1 engine LUA functions {{name func1 description {} flags {}}}}} [r function list]
        if {$functions_only} {
            assert_equal 0 [r dbsize]
        } else {
            assert_equal 100000 [r dbsize]
        }
    }

    foreach {functions_only} {no yes} {

    test "Dumping an RDB - functions only: $functions_only" {
        # Disk-based master
        assert_match "OK" [r config set repl-diskless-sync no]
        test_redis_cli_rdb_dump $functions_only

        # Disk-less master
        assert_match "OK" [r config set repl-diskless-sync yes]
        assert_match "OK" [r config set repl-diskless-sync-delay 0]
        test_redis_cli_rdb_dump $functions_only
    } {} {needs:repl needs:debug}

    } ;# foreach functions_only

    test "Scan mode" {
        r flushdb
        populate 1000 key: 1

        # basic use
        assert_equal 1000 [llength [split [run_cli --scan]]]

        # pattern
        assert_equal {key:2} [run_cli --scan --pattern "*:2"]

        # pattern matching with a quoted string
        assert_equal {key:2} [run_cli --scan --quoted-pattern {"*:\x32"}]
    }

    proc test_redis_cli_repl {} {
        set fd [open_cli "--replica"]
        wait_for_condition 500 100 {
            [string match {*slave0:*state=online*} [r info]]
        } else {
            fail "redis-cli --replica did not connect"
        }

        for {set i 0} {$i < 100} {incr i} {
           r set test-key test-value-$i
        }

        wait_for_condition 500 100 {
            [string match {*test-value-99*} [read_cli $fd]]
        } else {
            fail "redis-cli --replica didn't read commands"
        }

        fconfigure $fd -blocking true
        r client kill type slave
        catch { close_cli $fd } err
        assert_match {*Server closed the connection*} $err
    }

    test "Connecting as a replica" {
        # Disk-based master
        assert_match "OK" [r config set repl-diskless-sync no]
        test_redis_cli_repl

        # Disk-less master
        assert_match "OK" [r config set repl-diskless-sync yes]
        assert_match "OK" [r config set repl-diskless-sync-delay 0]
        test_redis_cli_repl
    } {} {needs:repl}

    test "Piping raw protocol" {
        set cmds [tmpfile "cli_cmds"]
        set cmds_fd [open $cmds "w"]

        set cmds_count 2101

        if {!$::singledb} {
            puts $cmds_fd [formatCommand select 9]
            incr cmds_count
        }
        puts $cmds_fd [formatCommand del test-counter]

        for {set i 0} {$i < 1000} {incr i} {
            puts $cmds_fd [formatCommand incr test-counter]
            puts $cmds_fd [formatCommand set large-key [string repeat "x" 20000]]
        }

        for {set i 0} {$i < 100} {incr i} {
            puts $cmds_fd [formatCommand set very-large-key [string repeat "x" 512000]]
        }
        close $cmds_fd

        set cli_fd [open_cli "--pipe" $cmds]
        fconfigure $cli_fd -blocking true
        set output [read_cli $cli_fd]

        assert_equal {1000} [r get test-counter]
        assert_match "*All data transferred*errors: 0*replies: ${cmds_count}*" $output

        file delete $cmds
    }

    test "Options -X with illegal argument" {
        assert_error "*-x and -X are mutually exclusive*" {run_cli -x -X tag}

        assert_error "*Unrecognized option or bad number*" {run_cli -X}

        assert_error "*tag not match*" {run_cli_with_input_pipe X "echo foo" set key wrong_tag}
    }

    test "DUMP RESTORE with -x option" {
        set cmdline [rediscli [srv host] [srv port]]

        exec {*}$cmdline DEL set new_set
        exec {*}$cmdline SADD set 1 2 3 4 5 6
        assert_equal 6 [exec {*}$cmdline SCARD set]

        assert_equal "OK" [exec {*}$cmdline -D "" --raw DUMP set | \
                                {*}$cmdline -x RESTORE new_set 0]

        assert_equal 6 [exec {*}$cmdline SCARD new_set]
        assert_equal "1\n2\n3\n4\n5\n6" [exec {*}$cmdline SMEMBERS new_set]
    }

    test "DUMP RESTORE with -X option" {
        set cmdline [rediscli [srv host] [srv port]]

        exec {*}$cmdline DEL zset new_zset
        exec {*}$cmdline ZADD zset 1 a 2 b 3 c
        assert_equal 3 [exec {*}$cmdline ZCARD zset]

        assert_equal "OK" [exec {*}$cmdline -D "" --raw DUMP zset | \
                                {*}$cmdline -X dump_tag RESTORE new_zset 0 dump_tag REPLACE]

        assert_equal 3 [exec {*}$cmdline ZCARD new_zset]
        assert_equal "a\n1\nb\n2\nc\n3" [exec {*}$cmdline ZRANGE new_zset 0 -1 WITHSCORES]
    }

    test "Send eval command by using --eval option" {
        set tmpfile [write_tmpfile {return ARGV[1]}]
        set cmdline [rediscli [srv host] [srv port]]
        assert_equal "foo" [exec {*}$cmdline --eval $tmpfile , foo]
    }
}

start_server {tags {"cli external:skip"}} {
    test_interactive_cli_with_prompt "db_num showed in redis-cli after reconnected" {
        run_command_until $fd "select 0\x0D" {OK.*127\.0\.0\.1:[0-9]*>}
        run_command_until $fd "set a zoo-0\x0D" {OK.*127\.0\.0\.1:[0-9]*>}
        run_command_until $fd "select 6\x0D" {OK.*127\.0\.0\.1:[0-9]*\[6\]>}
        run_command_until $fd "set a zoo-6\x0D" {OK.*127\.0\.0\.1:[0-9]*\[6\]>}
        r save

        # kill server and restart
        exec kill [s process_id]
        wait_for_log_messages 0 {"*Redis is now ready to exit*"} 0 1000 10
        catch {[run_command $fd "ping\x0D"]} err
        restart_server 0 true false 0

        # redis-cli should show '[6]' after reconnected and return 'zoo-6'
        write_cli $fd "GET a\x0D"
        after 100
        set regex {not connected> GET a.*"zoo-6".*127\.0\.0\.1:[0-9]*\[6\]>}
        read_cli_until $fd $regex
    }
}

start_server {tags {"cli external:skip"}} {
    test "key size analysis does not alter key LRU metadata" {
        foreach mode {--bigkeys --memkeys --keystats} {
            r set key value
            after 1100
            set idle_before [r object idletime key]

            set cmd [rediscli [srv host] [srv port] [list -n $::dbnum $mode]]
            exec {*}$cmd

            assert_morethan_equal [r object idletime key] $idle_before
        }
        r del key
    }

    test "key analysis modes do not alter key LFU metadata" {
        r config set maxmemory-policy allkeys-lfu
        r config set lfu-log-factor 0
        # Keep OBJECT FREQ stable across minute boundaries.
        r config set lfu-decay-time 0

        foreach mode {--bigkeys --memkeys --keystats --hotkeys} {
            r set key value
            set freq_before [r object freq key]

            set cmd [rediscli [srv host] [srv port] [list -n $::dbnum $mode]]
            exec {*}$cmd

            assert_equal [r object freq key] $freq_before
        }

        r del key
        r config set maxmemory-policy noeviction
        r config set lfu-log-factor 10
        r config set lfu-decay-time 1
    }

    test "key size analysis continues when CLIENT NO-TOUCH is unavailable" {
        r acl setuser keystats-user on >password ~* +@all -client
        r set key value

        set cmd [rediscli [srv host] [srv port] \
            [list -n $::dbnum --user keystats-user -a password --no-auth-warning --keystats]]
        assert_equal 0 [catch {exec {*}$cmd 2>@1} result]
        assert_match "*Scanning the entire keyspace*" $result

        r del key
        r acl deluser keystats-user
    }
}

start_server {tags {"cli external:skip"}} {
    test_interactive_cli_with_prompt "RESP3 upgrade persists across a forced reconnect" {
        run_command_until $fd "HELLO 3\x0D" {127\.0\.0\.1:[0-9]*(\[[0-9]+\])?>}
        run_command_until $fd "CLIENT INFO\x0D" {resp=3}

        # kill server and restart to force redis-cli's forced-reconnect path
        exec kill [s process_id]
        wait_for_log_messages 0 {"*Redis is now ready to exit*"} 0 1000 10
        catch {[run_command $fd "ping\x0D"]}
        restart_server 0 true false 0

        # without retyping HELLO, the reconnect should have re-negotiated RESP3
        write_cli $fd "CLIENT INFO\x0D"
        after 100
        read_cli_until $fd {resp=3}
    }
}

if {!$::force_resp3} {
start_server {tags {"cli external:skip"}} {
    test_interactive_cli_with_prompt "explicit HELLO 2 downgrade is not silently reverted by a later reconnect" {
        run_command_until $fd "HELLO 3\x0D" {127\.0\.0\.1:[0-9]*(\[[0-9]+\])?>}
        run_command_until $fd "HELLO 2\x0D" {127\.0\.0\.1:[0-9]*(\[[0-9]+\])?>}
        run_command_until $fd "CLIENT INFO\x0D" {resp=2}

        exec kill [s process_id]
        wait_for_log_messages 0 {"*Redis is now ready to exit*"} 0 1000 10
        catch {[run_command $fd "ping\x0D"]}
        restart_server 0 true false 0

        # must stay on RESP2 -- the explicit downgrade must not be re-promoted
        write_cli $fd "CLIENT INFO\x0D"
        after 100
        read_cli_until $fd {resp=2}
    }
}
}

start_server {tags {"cli external:skip"}} {
    # Capture terminal output without a shell redrawing its prompt. For interrupted
    # scans, wait for a live refresh (TTY) or an actual SCAN (non-TTY) before SIGINT.
    proc keystats_output {options {tty 0} {interrupt 0}} {
        set cmd [rediscli [srv host] [srv port] [list -n $::dbnum --keystats {*}$options]]
        if {$tty} {
            set cmd [linsert $cmd 0 env FAKETTY=1]
        }
        if {$interrupt} {
            r config resetstat
        }
        set fd [open "|$cmd" r]
        fconfigure $fd -blocking false -translation binary
        set cli_pid [pid $fd]
        set status [catch {
            set result ""
            if {$interrupt} {
                if {$tty} {
                    set result [read_cli_until $fd {\x1b\[[0-9]+A\r} 10000]
                } else {
                    wait_for_condition 1000 10 {
                        [string match "*cmdstat_scan:*" [r info commandstats]]
                    } else {
                        fail "redis-cli did not start scanning"
                    }
                }
                exec kill -SIGINT {*}$cli_pid
            }
            set deadline [expr {[clock milliseconds] + 10000}]
            while {![eof $fd]} {
                append result [read $fd]
                if {[clock milliseconds] >= $deadline} {
                    fail "redis-cli did not exit: $result"
                }
                after 10
            }
        } err opts]
        if {$status} {
            catch {exec kill -TERM {*}$cli_pid}
        }
        fconfigure $fd -blocking true
        set close_status [catch {close $fd} close_err]
        if {$status} {return -options $opts $err}
        if {$close_status} {error $close_err}
        return [string trimright $result "\n"]
    }

    test "keystats exits before scanning an empty database" {
        assert_equal 0 [r dbsize]
        foreach options {{} {--pattern missing:*} {--cursor 1 --pattern missing:*}} {
            r config resetstat
            assert_equal "The database is empty." [keystats_output $options]
            assert_no_match "*cmdstat_scan:*" [r info commandstats]
        }
    }

    test "keystats reports when no keys match the pattern" {
        r set key value
        r config resetstat
        set cmd [rediscli [srv host] [srv port] [list -n $::dbnum --keystats --pattern missing:*]]
        set result [exec {*}$cmd]
        assert_match "*Scanning the entire keyspace*" $result
        assert_match "*No keys matched the specified pattern.*" $result
        assert_no_match "*Keys size:*" $result
        assert_equal -1 [string first "\x1b" $result]
        assert_match "*cmdstat_scan:*" [r info commandstats]
        r del key
    }

    test "keystats reports when no keys match the pattern after a cursor" {
        r debug populate 100
        set cursor [lindex [r scan 0 count 1] 0]
        assert {$cursor != 0}
        set result [keystats_output [list --cursor $cursor --pattern missing:*]]
        assert_match "*No keys matched the specified pattern in the scanned portion of the keyspace.*" $result
        assert_no_match "*Keys size:*" $result
        assert_equal -1 [string first "\x1b" $result]
        r flushdb
    }

    test "keystats still reports statistics when a pattern matches" {
        r set matching:key value
        set result [keystats_output {--pattern matching:*}]
        assert_match "*Keys sampled: 1*" $result
        assert_match "*Keys size:*" $result
        assert_match "*StdDeviation:*" $result
        assert_no_match "*No keys matched*" $result
        assert_equal -1 [string first "\x1b" $result]
        r del matching:key
    }

    foreach interrupt {0 1} {
        foreach resumed {0 1} {
            test "keystats clears live no-match statistics (interrupted: $interrupt, resumed: $resumed)" {
                # redis-cli redraws the live report once 300 ms have passed, and
                # -i 0.1 makes it sleep 100 ms every 100 SCAN calls. SCAN COUNT 1
                # returns a whole dict bucket per call, so the number of calls
                # follows the number of buckets, not keys. 3000 keys give 512
                # buckets with both 7-slot (64-bit) and 12-slot (32-bit) buckets,
                # so the scan sleeps 500 ms and a live refresh always happens.
                r debug populate 3000
                set cursor 0
                if {$resumed} {
                    set cursor [lindex [r scan 0 count 1] 0]
                    assert {$cursor != 0}
                }
                set result [keystats_output [list --cursor $cursor --pattern missing:* --count 1 -i 0.1] 1 $interrupt]

                # The cursor must return above the live report, then the entire
                # remaining report must be erased before the shorter final message.
                assert {[regexp {Keys sampled: 0.*\x1b\[[0-9]+A\r.*\x1b\[0J\x1b\[2K\r(No keys matched|Scan interrupted: no keys matched)} $result]}
                set final [string range $result [string last "\x1b\[0J" $result] end]
                assert_no_match "*Keys sampled:*" $final
                assert_no_match "*Keys size:*" $final
                assert_no_match "*--- Top*" $final
                if {$interrupt} {
                    assert_match "*Scan interrupted: no keys matched the specified pattern in the scanned portion.*" $final
                    assert_equal 1 [regexp -all {interrupted} $final]
                    assert {[regexp {\x1b\[2K\rUse 'redis-cli --keystats --cursor ([0-9]+)' to restart from the last cursor\.$} $final -> restart_cursor]}
                    assert {$restart_cursor != 0}
                } elseif {$resumed} {
                    assert_match "*No keys matched the specified pattern in the scanned portion of the keyspace.*" $final
                    assert_no_match "*Scan interrupted*" $final
                } else {
                    assert_match "*No keys matched the specified pattern.*" $final
                    assert_no_match "*Scan interrupted*" $final
                }
                r flushdb
            }
        }
    }

    test "keystats reports interrupted no-match scans without terminal escapes" {
        r debug populate 2000
        set result [keystats_output {--pattern missing:* --count 1 -i 0.1} 0 1]
        assert_match "*Scan interrupted: no keys matched the specified pattern in the scanned portion.\nUse 'redis-cli --keystats --cursor *" $result
        assert_equal 1 [regexp -all {interrupted} $result]
        assert_no_match "*Keys size:*" $result
        assert_equal -1 [string first "\x1b" $result]
        assert {[regexp {Use 'redis-cli --keystats --cursor ([0-9]+)' to restart from the last cursor\.$} $result -> cursor]}
        assert {$cursor != 0}
        r flushdb
    }

    foreach options {{} {--pattern *}} {
        test "keystats interruption with sampled keys still reports statistics (options: $options)" {
            r debug populate 2000
            set result [keystats_output [list {*}$options --count 1 -i 0.1] 0 1]
            assert {[regexp {Keys sampled: [1-9][0-9]*} $result]}
            assert_match "*Keys size:*" $result
            assert_match "*Scan interrupted.\nUse 'redis-cli --keystats --cursor *" $result
            assert_equal 1 [regexp -all {interrupted} $result]
            assert {[regexp {Use 'redis-cli --keystats --cursor ([0-9]+)' to restart from the last cursor\.$} $result -> cursor]}
            assert {$cursor != 0}
            assert {![regexp -nocase {no keys matched} $result]}
            assert_equal -1 [string first "\x1b" $result]
            r flushdb
        }
    }
}

start_server {tags {"cli" "bitmap" "bitmap-roaring" "external:skip"}} {
    test "bigkeys reports native bitmap cardinality" {
        r config set bitmap-default-roaring yes
        r setbit bitmap:small 0 1
        r setbit bitmap:small 64 1
        for {set bit 0} {$bit < 5} {incr bit} {
            r setbit bitmap:large $bit 1
        }
        r config set bitmap-default-roaring no
        assert_equal bitmap-roaring [r object encoding bitmap:small]
        assert_equal bitmap-roaring [r object encoding bitmap:large]

        set cmd [rediscli [srv host] [srv port] [list -n $::dbnum --bigkeys]]
        assert_equal 0 [catch {exec {*}$cmd 2>@1} result]
        assert_match {*Biggest bitmap found "bitmap:large" has 5 set bits*} $result
        assert_match {*2 bitmaps with 7 set bits*avg size 3.50*} $result
        assert_no_match {*bitmaps with 0 ?*} $result
    }

    test "keystats reports native bitmap cardinality" {
        r config set bitmap-default-roaring yes
        r setbit bitmap:small 0 1
        r setbit bitmap:small 64 1
        for {set bit 0} {$bit < 5} {incr bit} {
            r setbit bitmap:large $bit 1
        }
        r config set bitmap-default-roaring no
        assert_equal bitmap-roaring [r object encoding bitmap:small]
        assert_equal bitmap-roaring [r object encoding bitmap:large]

        set cmd [rediscli [srv host] [srv port] [list -n $::dbnum --keystats]]
        assert_equal 0 [catch {exec {*}$cmd 2>@1} result]
        assert_match {*"bitmap:large" has 5 set bits*} $result
        assert_match {*bitmap*7 set bits*3.50*} $result
    }

    test "bigkeys and keystats report a zero-cardinality native bitmap" {
        r flushdb
        r config set bitmap-default-roaring yes
        r setbit bitmap:zero 0 0
        r config set bitmap-default-roaring no
        assert_equal bitmap-roaring [r object encoding bitmap:zero]
        assert_equal 0 [r bitcount bitmap:zero]

        set cmd [rediscli [srv host] [srv port] [list -n $::dbnum --bigkeys]]
        assert_equal 0 [catch {exec {*}$cmd 2>@1} result]
        assert_match {*Biggest bitmap found "bitmap:zero" has 0 set bits*} $result
        assert_match {*1 bitmaps with 0 set bits*avg size 0.00*} $result

        set cmd [rediscli [srv host] [srv port] [list -n $::dbnum --keystats]]
        assert_equal 0 [catch {exec {*}$cmd 2>@1} result]
        assert_match {*bitmap*"bitmap:zero" has 0 set bits*} $result
    }
}

start_server {tags {"cli external:skip"}} {
    test "bigkeys reports a zero-size key as the biggest key of its type" {
        # type->biggest starts at 0, so a strict '<' comparison never fires when
        # every sampled key of a type has size 0, leaving biggest_key unset even
        # though the key was counted.
        r set foo ""
        set cmd [rediscli [srv host] [srv port] [list -n $::dbnum --bigkeys]]
        set result [exec {*}$cmd]
        assert_match {*Biggest string found "foo" has 0 bytes*} $result
    }
}

start_server {tags {"cli external:skip"}} {
    # Regression for the parseRedisUri() bug where "redis://:password@host"
    # produced an empty ACL username and the server replied WRONGPASS.
    r config set requirepass "uri-no-username-pass"
    set host [srv host]
    set port [srv port]
    if {$::tls} {
        set scheme "rediss"
    } else {
        set scheme "redis"
    }
    set tls_args [rediscli_tls_config "tests"]

    test "redis-cli -u with empty username falls back to legacy AUTH" {
        set cmd [list src/redis-cli --no-auth-warning {*}$tls_args \
            -u "$scheme://:uri-no-username-pass@$host:$port" PING]
        assert_equal "PONG" [exec {*}$cmd]
    }

    test "redis-cli -u with explicit username uses ACL AUTH" {
        set cmd [list src/redis-cli --no-auth-warning {*}$tls_args \
            -u "$scheme://default:uri-no-username-pass@$host:$port" PING]
        assert_equal "PONG" [exec {*}$cmd]
    }

    test "redis-cli -u after -a overrides auth without leaking" {
        # -a sets connInfo->auth first, then -u must free the previous
        # value before assigning the URI-provided one.
        set cmd [list src/redis-cli --no-auth-warning {*}$tls_args \
            -a wrong-pass \
            -u "$scheme://default:uri-no-username-pass@$host:$port" PING]
        assert_equal "PONG" [exec {*}$cmd]
    }

    test "redis-cli -u after --user overrides user without leaking" {
        set cmd [list src/redis-cli --no-auth-warning {*}$tls_args \
            --user wronguser \
            -u "$scheme://default:uri-no-username-pass@$host:$port" PING]
        assert_equal "PONG" [exec {*}$cmd]
    }

    test "redis-cli -u with explicit empty username clears stale --user" {
        # A previously set --user must be cleared (not left stale) when
        # the URI explicitly empties the username component, otherwise
        # cliAuth() would send ACL AUTH with the stale username instead
        # of the intended legacy single-argument AUTH.
        set cmd [list src/redis-cli --no-auth-warning {*}$tls_args \
            --user wronguser \
            -u "$scheme://:uri-no-username-pass@$host:$port" PING]
        assert_equal "PONG" [exec {*}$cmd]
    }

    test "redis-cli -u with empty userinfo overrides previously set -a" {
        # "redis://@host" has empty userinfo. Since later parameters
        # override earlier ones, the URI clears the password supplied via
        # -a, so cliAuth() sends no AUTH and the password-protected server
        # rejects the command with NOAUTH.
        set cmd [list src/redis-cli --no-auth-warning {*}$tls_args \
            -a uri-no-username-pass \
            -u "$scheme://@$host:$port" PING]
        catch {exec {*}$cmd 2>@1} e
        assert_match "*NOAUTH*" $e
    }

    r config set requirepass ""
}

start_server {tags {"cli external:skip"}} {
    # Regression for empty userinfo URIs: "redis://@host" and
    # "redis://user:@host" should leave connInfo->auth unset so that
    # cliAuth() skips AUTH entirely instead of sending an empty password.
    set host [srv host]
    set port [srv port]
    if {$::tls} {
        set scheme "rediss"
    } else {
        set scheme "redis"
    }
    set tls_args [rediscli_tls_config "tests"]

    test "redis-cli -u with empty userinfo skips AUTH" {
        set cmd [list src/redis-cli {*}$tls_args \
            -u "$scheme://@$host:$port" PING]
        assert_equal "PONG" [exec {*}$cmd]
    }

    test "redis-cli -u with empty password skips AUTH" {
        set cmd [list src/redis-cli {*}$tls_args \
            -u "$scheme://default:@$host:$port" PING]
        assert_equal "PONG" [exec {*}$cmd]
    }
}

if {$::tls} {
    start_server {tags {"cli tls external:skip"}} {
        set host [srv host]
        set port [srv port]
        set tls_args [rediscli_tls_config "tests"]

        test "redis-cli --tls-groups with an unknown group fails clearly" {
            catch {exec src/redis-cli {*}$tls_args -h $host -p $port --tls-groups bogus-group PING} err
            assert_match {*Error while configuring TLS groups*} $err
        }

        # Hybrid post-quantum groups need OpenSSL 3.5+ on both ends; the
        # server and redis-cli share the same build here.
        if {[tls_hybrid_supported]} {
            test "redis-cli negotiates a hybrid post-quantum group, shown by CLIENT INFO" {
                set info [exec src/redis-cli {*}$tls_args -h $host -p $port --tls-groups X25519MLKEM768 CLIENT INFO]
                assert_match {*tls-group=X25519MLKEM768*} $info
            }

            test "redis-cli with classical groups only is refused by a strict server" {
                r config set tls-groups X25519MLKEM768 tls-groups-mode strict
                catch {exec src/redis-cli {*}$tls_args -h $host -p $port --tls-groups X25519 PING} err
                assert_match {*handshake failure*} $err
                # OpenSSL 3.5+ offers the hybrid group by default, so a plain
                # redis-cli of the same build still connects.
                assert_equal PONG [exec src/redis-cli {*}$tls_args -h $host -p $port PING]
                r config set tls-groups-mode permissive tls-groups ""
            }
        }
    }
}

file delete ./.rediscli_history_test
