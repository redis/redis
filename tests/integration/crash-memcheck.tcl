tags {"external:skip needs:debug tsan:skip"} {

if {[get_system_name] eq {linux} && !$::valgrind} {
    foreach io_threads {1 2} {
        start_server [list overrides [list crash-memcheck-enabled yes io-threads $io_threads]] {
            test "Crash report fast memory test passes (io-threads=$io_threads)" {
                catch {r debug segfault}

                wait_for_log_messages 0 {"*REDIS BUG REPORT END*"} 0 300 100

                if {[count_log_message 0 "Fast memory test PASSED"] == 0} {
                    puts [exec cat [srv 0 stdout]]
                    fail "Expected 'Fast memory test PASSED' in crash report"
                }
            }
        }
    }
}

}
