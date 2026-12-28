# Mint a CA-signed cert whose CN has an embedded NUL: CN = "<visible>\x00<suffix>".
# openssl's -subj parser can't emit a NUL, so we sign a cert with a 'Q' placeholder,
# flip it to 0x00 inside the tbsCertificate, then re-sign and reassemble the DER.
proc mint_nul_cn_cert {tlsdir outbase visible suffix} {
    set cacrt "$tlsdir/ca.crt"
    set cakey "$tlsdir/ca.key"
    set key   "$tlsdir/$outbase.key"
    set crt   "$tlsdir/$outbase.crt"
    set csr   "$tlsdir/$outbase.csr"
    set der   "$tlsdir/$outbase.der"
    set tbs   "$tlsdir/$outbase.tbs"
    set sig   "$tlsdir/$outbase.sig"

    proc _der_len {n} {
        if {$n < 0x80} { return [binary format c $n] }
        set bytes {}
        while {$n > 0} {
            set bytes [linsert $bytes 0 [expr {$n & 0xff}]]
            set n [expr {$n >> 8}]
        }
        return [binary format c [expr {0x80 | [llength $bytes]}]][binary format c* $bytes]
    }
    proc _read_bin {path} {
        set f [open $path rb]; set d [read $f]; close $f; return $d
    }
    proc _write_bin {path data} {
        set f [open $path wb]; puts -nonewline $f $data; close $f
    }

    exec openssl genrsa -out $key 2048 2>/dev/null
    exec -ignorestderr openssl req -new -key $key \
        -subj "/O=Redis Test/CN=${visible}Q${suffix}" -out $csr 2>/dev/null
    exec -ignorestderr openssl x509 -req -sha256 -CA $cacrt -CAkey $cakey \
        -CAcreateserial -days 365 -in $csr -outform DER -out $der 2>/dev/null

    set data [_read_bin $der]

    # Locate the 'Q' placeholder via its unique surrounding context.
    set marker "${visible}\x51${suffix}"
    set idx [string first $marker $data]
    if {$idx < 0} { error "placeholder marker not found in certificate DER" }
    set qpos [expr {$idx + [string length $visible]}]

    # tbsCertificate is the second ASN.1 element (depth 1) of the Certificate.
    set lines [split [exec openssl asn1parse -inform DER -in $der] "\n"]
    regexp {^\s*(\d+):d=\d+\s+hl=(\d+)\s+l=\s*(\d+)} [lindex $lines 1] -> tbs_off tbs_hl tbs_len
    set tbs_start $tbs_off
    set tbs_end   [expr {$tbs_off + $tbs_hl + $tbs_len}]

    # Patch placeholder -> NUL, then re-sign the modified tbsCertificate.
    set data [string replace $data $qpos $qpos [binary format c 0]]
    _write_bin $tbs [string range $data $tbs_start [expr {$tbs_end - 1}]]
    exec openssl dgst -sha256 -sign $cakey -out $sig $tbs

    set tbs_bytes [_read_bin $tbs]
    set sig_bytes [_read_bin $sig]
    set algid     [binary format H* "300d06092a864886f70d01010b0500"]
    set bitstr    "\x03[_der_len [expr {[string length $sig_bytes] + 1}]]\x00$sig_bytes"
    set body      "$tbs_bytes$algid$bitstr"
    set cert      "\x30[_der_len [string length $body]]$body"
    _write_bin $der $cert

    exec -ignorestderr openssl x509 -inform DER -in $der -out $crt 2>/dev/null
    return [list $crt $key]
}

start_server {tags {"tls"}} {
    if {$::tls} {
        package require tls

        proc tls_redis_cli {host port groups {command PING}} {
            set tlsdir [file join [pwd] tests tls]
            set cmd [list src/redis-cli \
                -h $host \
                -p $port \
                --tls \
                --cert [file join $tlsdir client.crt] \
                --key [file join $tlsdir client.key] \
                --cacert [file join $tlsdir ca.crt] \
                --tls-ciphers ECDHE-RSA-AES128-GCM-SHA256 \
                --tls-groups $groups \
                {*}$command]
            exec {*}$cmd 2>@1
        }

        # tls-group of CLIENT LIST / CLIENT INFO: the key exchange group of the
        # connection.
        proc client_tls_group {info} {
            if {![regexp {tls-group=(\S*)} $info -> group]} {
                fail "no tls-group field in client info: $info"
            }
            return $group
        }

        # OpenSSL 3.0 added the APIs the readout needs; an older OpenSSL
        # reports "unavailable" for every TLS connection, and the tests that
        # look at the group skip in favour of one that checks that value.
        proc tls_group_readout_available {} {
            expr {[client_tls_group [r CLIENT INFO]] ne "unavailable"}
        }

        test {TLS: Not accepting non-TLS connections on a TLS port} {
            set s [redis [srv 0 host] [srv 0 port]]
            catch {$s PING} e
            set e
        } {*I/O error*}

        test {TLS: a graceful client shutdown is not logged as a connection error} {
            # Regression test for #15745. Since #14721 redis-cli performs a
            # graceful SSL_shutdown (sends close_notify) on exit. On the server
            # that surfaces as SSL_ERROR_ZERO_RETURN with an empty OpenSSL error
            # queue, which used to be formatted into a meaningless
            # "Reading from client: error:00000000:lib(0)::reason(0)" log line.
            # A peer close_notify is a clean EOF and must be logged as such,
            # exactly like a plain socket read() returning 0.
            set tlsdir [file join [pwd] tests tls]
            set stdout [srv 0 stdout]
            set loglines [count_log_lines 0]

            assert_match {*PONG*} [exec src/redis-cli \
                -h [srv 0 host] -p [srv 0 port] --tls \
                --cert [file join $tlsdir client.crt] \
                --key [file join $tlsdir client.key] \
                --cacert [file join $tlsdir ca.crt] \
                PING 2>@1]

            # The disconnect must be handled through the clean-close path...
            wait_for_log_messages 0 {"*Client closed connection*"} $loglines 50 100

            # ...and never through the error path that formatted the empty
            # OpenSSL error queue.
            set newlog [exec tail -n +[expr {$loglines + 1}] < $stdout]
            assert_no_match {*error:00000000*} $newlog
            assert_no_match {*Reading from client*} $newlog
        }

        test {TLS: Verify tls-auth-clients behaves as expected} {
            set s [redis [srv 0 host] [srv 0 port]]
            ::tls::import [$s channel]
            catch {$s PING} e
            assert_match {*error*} $e

            r CONFIG SET tls-auth-clients no

            set s [redis [srv 0 host] [srv 0 port]]
            ::tls::import [$s channel]
            catch {$s PING} e
            assert_match {PONG} $e

            r CONFIG SET tls-auth-clients optional

            set s [redis [srv 0 host] [srv 0 port]]
            ::tls::import [$s channel]
            catch {$s PING} e
            assert_match {PONG} $e

            r CONFIG SET tls-auth-clients yes

            set s [redis [srv 0 host] [srv 0 port]]
            ::tls::import [$s channel]
            catch {$s PING} e
            assert_match {*error*} $e
        }

        test {TLS: Verify tls-protocols behaves as expected} {
            r CONFIG SET tls-protocols TLSv1.2

            set s [redis [srv 0 host] [srv 0 port] 0 1 {-tls1.2 0}]
            catch {$s PING} e
            assert_match {*I/O error*} $e

            set s [redis [srv 0 host] [srv 0 port] 0 1 {-tls1.2 1}]
            catch {$s PING} e
            assert_match {PONG} $e

            r CONFIG SET tls-protocols ""
        }

        test {TLS: Verify tls-ciphers behaves as expected} {
            r CONFIG SET tls-protocols TLSv1.2
            r CONFIG SET tls-ciphers "DEFAULT:-AES128-SHA256"

            set s [redis [srv 0 host] [srv 0 port] 0 1 {-cipher "-ALL:AES128-SHA256"}]
            catch {$s PING} e
            assert_match {*I/O error*} $e

            set s [redis [srv 0 host] [srv 0 port] 0 1 {-cipher "-ALL:AES256-SHA256"}]
            catch {$s PING} e
            assert_match {PONG} $e

            r CONFIG SET tls-ciphers "DEFAULT"

            set s [redis [srv 0 host] [srv 0 port] 0 1 {-cipher "-ALL:AES128-SHA256"}]
            catch {$s PING} e
            assert_match {PONG} $e

            r CONFIG SET tls-protocols ""
            r CONFIG SET tls-ciphers "DEFAULT"
        }

        test {TLS: Verify tls-groups validates group names} {
            assert_equal {OK} [r CONFIG SET tls-groups "prime256v1"]

            catch {r CONFIG SET tls-groups "invalid-group"} e
            assert_match {*Unable to update TLS configuration*} $e

            r CONFIG SET tls-groups ""
        }

        test {TLS: tls-groups logs the list OpenSSL refused} {
            # A removed name is checked too: a typo there is not a syntax problem.
            foreach list {"prime256v1:bogus-group" "prime256v1:-bogus-group"
                          "X25519:" ":X25519" "X25519::prime256v1"} {
                set loglines [count_log_lines 0]
                catch {r CONFIG SET tls-groups $list} e
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*Failed to configure TLS groups: $list*" $loglines
            }
            assert_equal {} [lindex [r CONFIG GET tls-groups] 1]
        }

        # Whether the linked OpenSSL understands the "?" (optional group)
        # prefix in a groups list. OpenSSL 3.3 added it; 3.0 rejects it.
        proc tls_optional_prefix_supported {} {
            set ok [expr {![catch {r CONFIG SET tls-groups "?prime256v1"}]}]
            r CONFIG SET tls-groups ""
            return $ok
        }

        # "?bogus" is refused by OpenSSL itself before 3.5 (3.0 to 3.2 refuse
        # the prefix, 3.3 and 3.4 the empty result); 3.5 accepts it, and so
        # does the server, as before tls-groups-mode existed, with a warning
        # that its ClientHello would offer no group.
        test {TLS: tls-groups keeps a list with no usable group and warns} {
            foreach list {"?bogus-group" "?bogus-a:?bogus-b"} {
                set loglines [count_log_lines 0]
                if {[tls_server_knows_hybrid]} {
                    assert_equal {OK} [r CONFIG SET tls-groups $list]
                    verify_log_message 0 "*tls-groups '$list' is accepted, but no group in the list can be offered*" $loglines
                    assert_equal $list [lindex [r CONFIG GET tls-groups] 1]
                    r CONFIG SET tls-groups ""
                } else {
                    catch {r CONFIG SET tls-groups $list} e
                    assert_match {*Unable to update TLS configuration*} $e
                    verify_log_message 0 "*Failed to configure TLS groups: $list*" $loglines
                }
            }
            assert_equal {} [lindex [r CONFIG GET tls-groups] 1]
        }

        # secp224r1 is a TLSv1.2-only curve (OpenSSL 4.0 does not know it at
        # all): with TLSv1.3 enabled the server could not offer it to a master
        # or cluster peer. OpenSSL 3.0 and later report this, and the list is
        # kept with a warning until only TLSv1.2 is enabled; older versions
        # accept it silently.
        test {TLS: tls-groups warns about a TLSv1.2-only group unless tls-protocols is TLSv1.2} {
            set loglines [count_log_lines 0]
            if {![catch {r CONFIG SET tls-groups secp224r1}]} {
                if {[tls_group_readout_available]} {
                    verify_log_message 0 "*tls-groups 'secp224r1' is accepted, but no group in the list can be offered*" $loglines
                }
                r CONFIG SET tls-groups ""
                r CONFIG SET tls-protocols TLSv1.2
                set warnings [count_log_message 0 "no group in the list can be offered"]
                assert_equal {OK} [r CONFIG SET tls-groups secp224r1]
                assert_equal $warnings [count_log_message 0 "no group in the list can be offered"]
                r CONFIG SET tls-groups ""
                r CONFIG SET tls-protocols ""
            } else {
                # An OpenSSL that no longer knows the curve refuses the list.
                verify_log_message 0 "*Failed to configure TLS groups: secp224r1*" $loglines
                assert_equal {} [lindex [r CONFIG GET tls-groups] 1]
            }
        }

        test {TLS: tls-groups with a group listed twice is accepted or explained} {
            # OpenSSL before 3.3 refuses a repeated group, also under two names;
            # later versions ignore the repeat.
            set loglines [count_log_lines 0]
            if {[catch {r CONFIG SET tls-groups "prime256v1:P-256"} e]} {
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*Failed to configure TLS groups: prime256v1:P-256*" $loglines
            } else {
                assert_equal {prime256v1:P-256} [lindex [r CONFIG GET tls-groups] 1]
            }
            r CONFIG SET tls-groups ""
        }

        if {[tls_optional_prefix_supported]} {
            test {TLS: tls-groups accepts an optional unknown name next to a known one} {
                assert_equal {OK} [r CONFIG SET tls-groups "?bogus-group:prime256v1"]
                assert_equal {OK} [r CONFIG SET tls-groups "prime256v1:?bogus-group"]
                r CONFIG SET tls-groups ""
            }
        } else {
            test {TLS: tls-groups explains an unsupported list syntax on old OpenSSL} {
                set loglines [count_log_lines 0]
                catch {r CONFIG SET tls-groups "?bogus-group:prime256v1"} e
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*Failed to configure TLS groups: ?bogus-group:prime256v1*" $loglines
                assert_equal {} [lindex [r CONFIG GET tls-groups] 1]
            }
        }

        # The DEFAULT keyword and the '-' removal prefix are OpenSSL 3.5 list
        # syntax, like '*' and '/'. The hybrid group probe below tells 3.5
        # apart from earlier versions.
        test {TLS: tls-groups DEFAULT and removal are accepted on OpenSSL 3.5 only} {
            set loglines [count_log_lines 0]
            if {[tls_server_knows_hybrid]} {
                assert_equal {OK} [r CONFIG SET tls-groups "DEFAULT"]
                assert_equal {OK} [r CONFIG SET tls-groups "DEFAULT:-prime256v1"]
                assert_equal {OK} [r CONFIG SET tls-groups "X25519:prime256v1:-prime256v1"]
                # OpenSSL accepts a list that removes every group it added, but
                # it cannot build a ClientHello from it, so the server warns.
                assert_equal {OK} [r CONFIG SET tls-groups "X25519:-X25519"]
                verify_log_message 0 "*tls-groups 'X25519:-X25519' is accepted, but no group in the list can be offered*" $loglines
                assert_equal {X25519:-X25519} [lindex [r CONFIG GET tls-groups] 1]
            } else {
                catch {r CONFIG SET tls-groups "DEFAULT:prime256v1"} e
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*Failed to configure TLS groups: DEFAULT:prime256v1*" $loglines
                catch {r CONFIG SET tls-groups "prime256v1:-prime256v1"} e
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*Failed to configure TLS groups: prime256v1:-prime256v1*" $loglines
            }
            r CONFIG SET tls-groups ""
        }

        test {TLS: tls-groups-mode defaults to permissive} {
            assert_equal {permissive} [lindex [r CONFIG GET tls-groups-mode] 1]
        }

        test {TLS: tls-groups-mode strict refuses an empty or non-hybrid tls-groups} {
            # Strict alone, with the empty default list, is refused.
            set loglines [count_log_lines 0]
            catch {r CONFIG SET tls-groups-mode strict} e
            assert_match {*Unable to update TLS configuration*} $e
            assert_equal {permissive} [lindex [r CONFIG GET tls-groups-mode] 1]
            verify_log_message 0 "*requires tls-groups to list*" $loglines

            # Each list is set together with strict in one call. A list OpenSSL
            # itself refuses (MLKEM768 and DEFAULT before 3.5, ':' everywhere)
            # never reaches the strict check; otherwise strict mode judges what
            # OpenSSL would offer with only TLSv1.3 enabled and refuses a
            # classical or pure ML-KEM group.
            foreach list {"prime256v1" "MLKEM768" "DEFAULT" ":" "P-256:X25519MLKEM768" "X25519MLKEM9999"} {
                set loglines [count_log_lines 0]
                catch {r CONFIG SET tls-groups $list tls-groups-mode strict} e
                assert_match {*Unable to update TLS configuration*} $e
                assert_equal {permissive} [lindex [r CONFIG GET tls-groups-mode] 1]
                assert_equal {} [lindex [r CONFIG GET tls-groups] 1]
                if {[catch {verify_log_message 0 "*tls-groups-mode strict refuses tls-groups '$list': *" $loglines}]} {
                    verify_log_message 0 "*Failed to configure TLS groups: $list*" $loglines
                }
            }
            # A classical group is named as OpenSSL 3.0 and later report it.
            set loglines [count_log_lines 0]
            catch {r CONFIG SET tls-groups prime256v1 tls-groups-mode strict} e
            verify_log_message 0 "*it offers *, which is not a hybrid post-quantum group*" $loglines
        }

        if {[tls_server_knows_hybrid]} {
            test {TLS: tls-groups-mode strict judges the groups OpenSSL offers, not the list syntax} {
                # Modifiers and DEFAULT are fine as long as only hybrid groups
                # are left to offer.
                foreach list {"?X25519MLKEM768" "*X25519MLKEM768" "X25519MLKEM768/SecP256r1MLKEM768"
                              "X25519MLKEM768:?bogus-group" "X25519MLKEM768:SecP256r1MLKEM768:-SecP256r1MLKEM768"} {
                    assert_equal {OK} [r CONFIG SET tls-groups $list tls-groups-mode strict]
                    assert_equal {strict} [lindex [r CONFIG GET tls-groups-mode] 1]
                    r CONFIG SET tls-groups-mode permissive
                    r CONFIG SET tls-groups ""
                }
                # A list that leaves nothing to offer is refused ...
                set loglines [count_log_lines 0]
                catch {r CONFIG SET tls-groups "X25519MLKEM768:-X25519MLKEM768" tls-groups-mode strict} e
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*no group in the list can be offered*" $loglines
                # ... and so is one whose DEFAULT expansion brings in classical groups.
                set loglines [count_log_lines 0]
                catch {r CONFIG SET tls-groups "DEFAULT" tls-groups-mode strict} e
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*tls-groups-mode strict refuses tls-groups 'DEFAULT': it offers *" $loglines
                assert_equal {permissive} [lindex [r CONFIG GET tls-groups-mode] 1]
                assert_equal {} [lindex [r CONFIG GET tls-groups] 1]
            }
        }

        test {TLS: tls-groups tolerates spaces around separators, as OpenSSL does} {
            assert_equal {OK} [r CONFIG SET tls-groups "X25519: prime256v1"]
            r CONFIG SET tls-groups ""
            set loglines [count_log_lines 0]
            catch {r CONFIG SET tls-groups "P-256 : X25519MLKEM768" tls-groups-mode strict} e
            assert_match {*Unable to update TLS configuration*} $e
            if {[tls_server_knows_hybrid]} {
                # The list is read with its spaces: strict names the classical group.
                verify_log_message 0 "*tls-groups-mode strict refuses tls-groups 'P-256 : X25519MLKEM768': it offers *" $loglines
                assert_equal {OK} [r CONFIG SET tls-groups "X25519MLKEM768: SecP256r1MLKEM768" tls-groups-mode strict]
                r CONFIG SET tls-groups-mode permissive
                r CONFIG SET tls-groups ""
            } else {
                # Before 3.5 OpenSSL refuses the hybrid name, spaces or not.
                verify_log_message 0 "*Failed to configure TLS groups: P-256 : X25519MLKEM768*" $loglines
            }
        }

        if {![tls_server_knows_hybrid]} {
            test {TLS: tls-groups-mode strict with a hybrid group this OpenSSL lacks is refused} {
                # A real hybrid group on an OpenSSL before 3.5: OpenSSL refuses
                # the list, as it would in permissive mode.
                set loglines [count_log_lines 0]
                catch {r CONFIG SET tls-groups X25519MLKEM768 tls-groups-mode strict} e
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*Failed to configure TLS groups: X25519MLKEM768*" $loglines
                assert_equal {permissive} [lindex [r CONFIG GET tls-groups-mode] 1]
            }
        }

        if {[tls_hybrid_supported]} {
            test {TLS: tls-groups-mode strict needs the list set first, or both in one call} {
                # Strict alone, with an empty list, is refused.
                catch {r CONFIG SET tls-groups-mode strict} e
                assert_match {*Unable to update TLS configuration*} $e
                # Both parameters in one call succeed in either order.
                assert_equal {OK} [r CONFIG SET tls-groups X25519MLKEM768 tls-groups-mode strict]
                assert_equal {strict} [lindex [r CONFIG GET tls-groups-mode] 1]
                r CONFIG SET tls-groups-mode permissive
                r CONFIG SET tls-groups ""
                assert_equal {OK} [r CONFIG SET tls-groups-mode strict tls-groups X25519MLKEM768]
                assert_equal {strict} [lindex [r CONFIG GET tls-groups-mode] 1]
                # Changing the list to a classical group under strict is refused
                # and the old list stays.
                catch {r CONFIG SET tls-groups prime256v1} e
                assert_match {*Unable to update TLS configuration*} $e
                assert_equal {X25519MLKEM768} [lindex [r CONFIG GET tls-groups] 1]
                r CONFIG SET tls-groups-mode permissive
                r CONFIG SET tls-groups ""
            }

            test {TLS: tls-groups-mode strict keeps existing connections and only accepts hybrid} {
                # The test client connected before strict mode; it stays usable.
                r CONFIG SET tls-groups X25519MLKEM768 tls-groups-mode strict
                assert_equal {PONG} [r PING]

                # A client offering only a classical group is refused ...
                assert_equal 1 [catch {tls_redis_cli [srv 0 host] [srv 0 port] X25519} e]
                assert_match {*handshake failure*} $e
                # ... and one offering the hybrid group connects.
                assert_match {*PONG*} [tls_redis_cli [srv 0 host] [srv 0 port] X25519MLKEM768]

                r CONFIG SET tls-groups-mode permissive
                r CONFIG SET tls-groups ""
            }

            test {TLS: tls-groups-mode strict refuses TLS 1.2 even when tls-protocols allows it} {
                r CONFIG SET tls-protocols "TLSv1.2 TLSv1.3"
                r CONFIG SET tls-groups X25519MLKEM768 tls-groups-mode strict
                # A TLS 1.2-only client gets a protocol version alert ...
                set out [openssl_s_client [srv 0 host] [srv 0 port] -tls1_2]
                assert_equal unsupported [openssl_s_client_result $out TLSv1.2]
                # ... while a default client (TLS 1.3) can connect.
                set s [redis [srv 0 host] [srv 0 port] 0 1]
                assert_equal {PONG} [$s PING]
                $s close

                r CONFIG SET tls-groups-mode permissive
                r CONFIG SET tls-groups ""
                r CONFIG SET tls-protocols ""
            }

            test {TLS: tls-groups-mode strict in a config file works in either directive order} {
                foreach overrides {
                    {tls-groups-mode strict tls-groups X25519MLKEM768}
                    {tls-groups X25519MLKEM768 tls-groups-mode strict}
                } {
                    start_server [list overrides $overrides] {
                        assert_equal {strict} [lindex [r CONFIG GET tls-groups-mode] 1]
                        assert_equal {X25519MLKEM768} [lindex [r CONFIG GET tls-groups] 1]
                    }
                }
            }
        }

        test {TLS: tls-groups-mode strict with a classical list refuses to start in either order} {
            # Checked when the TLS contexts are built, so TLS must be on:
            # tls-replication enables it without a port to listen on, and a
            # server that passed the check would exit for having none.
            set module_args {}
            if {$::tls_module} {
                set module_args [list --loadmodule [file join [pwd] src/redis-tls.so]]
            }
            set tls_args [list --tls-replication yes \
                --tls-cert-file [file join [pwd] tests/tls/server.crt] \
                --tls-key-file [file join [pwd] tests/tls/server.key] \
                --tls-ca-cert-file [file join [pwd] tests/tls/ca.crt]]
            foreach args {
                {--tls-groups-mode strict --tls-groups prime256v1}
                {--tls-groups prime256v1 --tls-groups-mode strict}
            } {
                assert_equal 1 [catch {exec src/redis-server --port 0 --save "" {*}$module_args {*}$tls_args {*}$args} err]
                assert_match {*tls-groups-mode strict refuses tls-groups 'prime256v1'*} $err
            }
        }

        test {TLS: tls-groups-mode strict is stored while TLS is off and checked when it is enabled} {
            # Like every tls-* option. Boot with TLS fully disabled and talk
            # over the plain port.
            set overrides [list tls-port 0 tls-replication no tls-cluster no \
                tls-groups-mode strict tls-groups prime256v1]
            start_server [list overrides $overrides wait_ready false] {
                wait_for_condition 50 100 {
                    [count_log_message 0 "Ready to accept"] > 0
                } else {
                    fail "Server did not start"
                }
                set rr [redis [srv 0 host] [srv 0 pport] 0 0]
                assert_equal {strict} [lindex [$rr CONFIG GET tls-groups-mode] 1]
                set port [find_available_port $::baseport $::portcount]
                catch {$rr CONFIG SET tls-port $port} e
                assert_match {*Unable to update TLS configuration*} $e
                verify_log_message 0 "*tls-groups-mode strict refuses tls-groups 'prime256v1'*" 0
                assert_equal {0} [lindex [$rr CONFIG GET tls-port] 1]
                # Restoring tls-port 0 has nothing to configure, so the
                # rollback does not fail the same way again.
                assert_equal 0 [count_log_message 0 "Failed applying restored CONFIG SET"]
                # Once the setting is fixed, TLS comes up.
                $rr CONFIG SET tls-groups-mode permissive
                assert_equal {OK} [$rr CONFIG SET tls-port $port]
                $rr close
            }
        }

        if {![tls_group_readout_available]} {
            test {TLS: tls-group is unavailable on an OpenSSL without the readout APIs} {
                assert_equal unavailable [client_tls_group [r CLIENT INFO]]
                assert_equal unavailable [client_tls_group [tls_redis_cli [srv 0 host] [srv 0 port] prime256v1 "CLIENT INFO"]]
                start_server {} {
                    set replica [srv 0 client]
                    $replica replicaof [srv -1 host] [srv -1 port]
                    wait_for_condition 50 100 {
                        [status $replica master_link_status] eq "up"
                    } else {
                        fail "replica did not connect"
                    }
                    assert_equal unavailable [status $replica master_link_tls_group]
                    $replica replicaof no one
                }
            }
        }

        if {[tls_group_readout_available]} {
        test {TLS: CLIENT INFO reports the key exchange group of the connection} {
            set group [client_tls_group [r CLIENT INFO]]
            # The test client negotiates a classical group; which one depends
            # on its own TLS library, so only the shape is checked here.
            assert {$group ne "" && $group ne "none" && $group ne "unavailable"}
        }

        test {TLS: tls-group names the group the client negotiated} {
            # OpenSSL 3.2 and later report TLS group names (secp256r1, x25519);
            # 3.0 and 3.1 have no name API, so the group's short name is used
            # instead (prime256v1, X25519).
            set host [srv 0 host]; set port [srv 0 port]
            set g [string tolower [client_tls_group [tls_redis_cli $host $port prime256v1 "CLIENT INFO"]]]
            assert {$g in {secp256r1 prime256v1}}
            set g [string tolower [client_tls_group [tls_redis_cli $host $port X25519 "CLIENT INFO"]]]
            assert_equal x25519 $g
        }

        # A TLSv1.2 static RSA cipher has no (EC)DHE key exchange. Skipped
        # where the client or the server no longer offers one.
        set rsa_client [list -tls1_2 -cipher AES256-GCM-SHA384 \
            -cert $::tlsdir/client.crt -key $::tlsdir/client.key]
        if {[openssl_s_client_result [openssl_s_client [srv 0 host] [srv 0 port] {*}$rsa_client] TLSv1.2] eq "ok"} {
            test {TLS: tls-group is none for a handshake without a key exchange group} {
                set h [openssl_s_client_open [srv 0 host] [srv 0 port] {*}$rsa_client]
                wait_for_condition 50 100 {
                    [string match {*tls-group=none*} [r CLIENT LIST]]
                } else {
                    openssl_s_client_close $h
                    fail "no client with tls-group=none in: [r CLIENT LIST]"
                }
                openssl_s_client_close $h
            }
        }

        test {TLS: tls-group reports the key exchange group of a resumed session} {
            set sess [file join [pwd] tests/tmp tls-group-resume.[pid].pem]
            # P-256 tells this client from the suite's own, which use X25519.
            set client [list -cert $::tlsdir/client.crt -key $::tlsdir/client.key -groups prime256v1]
            file delete $sess
            set out [openssl_s_client [srv 0 host] [srv 0 port] {*}$client -sess_out $sess]
            assert_match {*New, TLSv1*} $out
            set h [openssl_s_client_open [srv 0 host] [srv 0 port] {*}$client -sess_in $sess]
            wait_for_condition 50 100 {
                [regexp {tls-group=(secp256r1|prime256v1)} [r CLIENT LIST]]
            } else {
                openssl_s_client_close $h
                fail "no resumed P-256 client in: [r CLIENT LIST]"
            }
            set out [openssl_s_client_close $h]
            assert_match {*Reused, TLSv1*} $out
            file delete $sess
        }

        test {TLS: the log says which OpenSSL and groups the server runs with} {
            set loglines [count_log_lines 0]
            r CONFIG SET tls-groups X25519
            verify_log_message 0 "*TLS configured: *; tls-groups: X25519; tls-groups-mode: permissive*" $loglines
            r CONFIG SET tls-groups ""
            verify_log_message 0 "*tls-groups: (OpenSSL default)*" $loglines
        }

        test {TLS: INFO replication reports the key exchange group of the master link} {
            set master_host [srv 0 host]
            set master_port [srv 0 port]
            start_server {} {
                set replica [srv 0 client]
                $replica replicaof $master_host $master_port
                wait_for_condition 50 100 {
                    [status $replica master_link_status] eq "up"
                } else {
                    fail "replica did not connect"
                }
                set group [status $replica master_link_tls_group]
                assert {$group ne "" && $group ne "none" && $group ne "unavailable"}
                # The master sees the same group on its side of the link.
                assert_equal $group [client_tls_group [r -1 CLIENT LIST TYPE replica]]
                $replica replicaof no one
                # The field belongs to the replica section, gone with it.
                assert_no_match {*master_link_tls_group*} [$replica info replication]
            }
        }
        } ;# tls_group_readout_available

        if {[tls_hybrid_supported]} {
            test {TLS: tls-group shows the hybrid group negotiated under strict mode} {
                r CONFIG SET tls-groups X25519MLKEM768 tls-groups-mode strict
                set g [client_tls_group [tls_redis_cli [srv 0 host] [srv 0 port] X25519MLKEM768 "CLIENT INFO"]]
                assert_equal X25519MLKEM768 $g
                r CONFIG SET tls-groups-mode permissive tls-groups ""
            }

            test {TLS: strict mode accepts every hybrid group the linked OpenSSL knows} {
                # The three hybrid groups of OpenSSL 3.5. Each is accepted by
                # the strict rules and negotiated when the client asks for it.
                set host [srv 0 host]; set port [srv 0 port]
                set hybrids {X25519MLKEM768 SecP256r1MLKEM768 SecP384r1MLKEM1024}
                r CONFIG SET tls-groups [join $hybrids :] tls-groups-mode strict
                foreach g $hybrids {
                    assert_equal $g [client_tls_group [tls_redis_cli $host $port $g "CLIENT INFO"]]
                }
                # A pure ML-KEM group has no classical part and is not hybrid.
                catch {r CONFIG SET tls-groups MLKEM1024} e
                assert_match {*Unable to update TLS configuration*} $e
                assert_equal [join $hybrids :] [lindex [r CONFIG GET tls-groups] 1]
                r CONFIG SET tls-groups-mode permissive tls-groups ""
            }

            test {TLS: a session ticket from before strict mode cannot resume into it} {
                # A classical session, with its ticket saved, while permissive.
                set sess [file join [pwd] tests/tmp tls-strict-resume.[pid].pem]
                set client [list -cert $::tlsdir/client.crt -key $::tlsdir/client.key]
                file delete $sess
                set out [openssl_s_client [srv 0 host] [srv 0 port] {*}$client -groups X25519 -sess_out $sess]
                assert_match {*New, TLSv1.3*} $out
                assert {[file exists $sess]}

                r CONFIG SET tls-groups X25519MLKEM768 tls-groups-mode strict

                # The ticket does not resume a classical session: a client that
                # can only do classical key exchange fails outright ...
                set out [openssl_s_client [srv 0 host] [srv 0 port] {*}$client -groups X25519 -sess_in $sess]
                assert_no_match {*Reused, TLSv1*} $out
                assert_match {*alert*} $out
                # ... and one that can do hybrid gets a full hybrid handshake,
                # not a resumption of the classical one.
                set h [openssl_s_client_open [srv 0 host] [srv 0 port] {*}$client -groups X25519MLKEM768 -sess_in $sess]
                wait_for_condition 50 100 {
                    [string match {*tls-group=X25519MLKEM768*} [r CLIENT LIST]]
                } else {
                    openssl_s_client_close $h
                    fail "no client with a hybrid tls-group in: [r CLIENT LIST]"
                }
                set out [openssl_s_client_close $h]
                assert_match {*New, TLSv1.3*} $out

                file delete $sess
                r CONFIG SET tls-groups-mode permissive tls-groups ""
            }

            test {TLS: strict mode negotiates only a hybrid group both sides list} {
                set host [srv 0 host]; set port [srv 0 port]
                r CONFIG SET tls-groups X25519MLKEM768:SecP256r1MLKEM768 tls-groups-mode strict
                # A hybrid group outside the server's list is refused like a
                # classical one ...
                assert_equal 1 [catch {tls_redis_cli $host $port SecP384r1MLKEM1024} e]
                assert_match {*handshake failure*} $e
                # ... and any listed one is negotiated, even behind a classical group.
                assert_equal SecP256r1MLKEM768 [client_tls_group [tls_redis_cli $host $port SecP256r1MLKEM768 "CLIENT INFO"]]
                assert_equal SecP256r1MLKEM768 [client_tls_group [tls_redis_cli $host $port X25519:SecP256r1MLKEM768 "CLIENT INFO"]]
                r CONFIG SET tls-groups-mode permissive tls-groups ""
            }

            test {TLS: a session resumed under strict mode keeps a hybrid key exchange} {
                set sess [file join [pwd] tests/tmp tls-strict-reuse.[pid].pem]
                set client [list -cert $::tlsdir/client.crt -key $::tlsdir/client.key]
                file delete $sess
                r CONFIG SET tls-groups X25519MLKEM768:SecP256r1MLKEM768 tls-groups-mode strict

                set out [openssl_s_client [srv 0 host] [srv 0 port] {*}$client -groups X25519MLKEM768 -sess_out $sess]
                assert_match {*New, TLSv1.3*} $out
                assert {[file exists $sess]}

                # TLS 1.3 resumption runs a fresh key share, so the resumed
                # session uses a hybrid group too, whichever the client offers.
                set h [openssl_s_client_open [srv 0 host] [srv 0 port] {*}$client -groups SecP256r1MLKEM768 -sess_in $sess]
                wait_for_condition 50 100 {
                    [string match {*tls-group=SecP256r1MLKEM768*} [r CLIENT LIST]]
                } else {
                    openssl_s_client_close $h
                    fail "no resumed hybrid client in: [r CLIENT LIST]"
                }
                set out [openssl_s_client_close $h]
                assert_match {*Reused, TLSv1.3*} $out

                # The hybrid ticket does not let a classical-only client in.
                set out [openssl_s_client [srv 0 host] [srv 0 port] {*}$client -groups X25519 -sess_in $sess]
                assert_no_match {*Reused, TLSv1*} $out
                assert_match {*alert*} $out

                file delete $sess
                r CONFIG SET tls-groups-mode permissive tls-groups ""
            }
        }

        test {TLS: Verify tls-groups with a common group} {
            set ecdhe_ciphers ECDHE-RSA-AES128-GCM-SHA256
            r CONFIG SET tls-protocols TLSv1.2
            r CONFIG SET tls-ciphers $ecdhe_ciphers
            r CONFIG SET tls-groups prime256v1

            # The client and server both allow prime256v1, so the handshake
            # should complete.
            assert_equal {PONG} [tls_redis_cli [srv 0 host] [srv 0 port] prime256v1]
            # A TLSv1.2 ECDHE handshake has a named curve, which the readout shows.
            if {[tls_group_readout_available]} {
                set g [string tolower [client_tls_group [tls_redis_cli [srv 0 host] [srv 0 port] prime256v1 "CLIENT INFO"]]]
                assert {$g in {secp256r1 prime256v1}}
            }

            r CONFIG SET tls-groups ""
            r CONFIG SET tls-protocols ""
            r CONFIG SET tls-ciphers DEFAULT
        }

        test {TLS: Verify tls-groups with disjoint groups} {
            set ecdhe_ciphers ECDHE-RSA-AES128-GCM-SHA256
            r CONFIG SET tls-protocols TLSv1.2
            r CONFIG SET tls-ciphers $ecdhe_ciphers
            r CONFIG SET tls-groups prime256v1

            # The client and server expose disjoint group lists, so the TLS
            # handshake must fail.
            assert_equal 1 [catch {tls_redis_cli [srv 0 host] [srv 0 port] secp384r1} e]
            # OpenSSL reports this alert differently across platforms:
            # CentOS reports "ssl/tls alert handshake failure"
            # Ubuntu reports "sslv3 alert handshake failure"
            assert_match {*ssl* alert handshake failure*} $e

            r CONFIG SET tls-groups ""
            r CONFIG SET tls-protocols ""
            r CONFIG SET tls-ciphers DEFAULT
        }

        # While no TLS port or link is enabled, CONFIG SET only checks the
        # tls-* settings; the context is rebuilt when TLS comes back.
        test {TLS: tls-groups set while TLS is disabled apply once tls-port is re-enabled} {
            set port [srv 0 port]
            r CONFIG SET tls-port 0 tls-replication no tls-cluster no
            r CONFIG SET tls-groups prime256v1
            r CONFIG SET tls-port $port
            assert_equal 1 [catch {tls_redis_cli [srv 0 host] $port X25519} e]
            assert_equal {PONG} [tls_redis_cli [srv 0 host] $port prime256v1]
            r CONFIG SET tls-groups ""
            r CONFIG SET tls-replication yes tls-cluster yes
        }

        test {TLS: Verify tls-prefer-server-ciphers behaves as expected} {
            r CONFIG SET tls-protocols TLSv1.2
            r CONFIG SET tls-ciphers "AES128-SHA256:AES256-SHA256"

            set s [redis [srv 0 host] [srv 0 port] 0 1 {-cipher "AES256-SHA256:AES128-SHA256"}]
            catch {$s PING} e
            assert_match {PONG} $e

            assert_equal "AES256-SHA256" [dict get [::tls::status [$s channel]] cipher]

            r CONFIG SET tls-prefer-server-ciphers yes

            set s [redis [srv 0 host] [srv 0 port] 0 1 {-cipher "AES256-SHA256:AES128-SHA256"}]
            catch {$s PING} e
            assert_match {PONG} $e

            assert_equal "AES128-SHA256" [dict get [::tls::status [$s channel]] cipher]

            r CONFIG SET tls-protocols ""
            r CONFIG SET tls-ciphers "DEFAULT"
        }

        test {TLS: Verify tls-cert-file is also used as a client cert if none specified} {
            set master [srv 0 client]
            set master_host [srv 0 host]
            set master_port [srv 0 port]

            # Use a non-restricted client/server cert for the replica
            set redis_crt [format "%s/tests/tls/redis.crt" [pwd]]
            set redis_key [format "%s/tests/tls/redis.key" [pwd]]

            start_server [list overrides [list tls-cert-file $redis_crt tls-key-file $redis_key] \
                               omit [list tls-client-cert-file tls-client-key-file]] {
                set replica [srv 0 client]
                $replica replicaof $master_host $master_port
                wait_for_condition 30 100 {
                    [string match {*master_link_status:up*} [$replica info replication]]
                } else {
                    fail "Can't authenticate to master using just tls-cert-file!"
                }
            }
        }

        test {TLS: switch between tcp and tls ports} {
            set srv_port [srv 0 port]

            # TLS
            set rd [redis [srv 0 host] $srv_port 0 1]
            $rd PING

            # TCP
            $rd CONFIG SET tls-port 0
            $rd CONFIG SET port $srv_port
            $rd close

            set rd [redis [srv 0 host] $srv_port 0 0]
            $rd PING

            # TLS
            $rd CONFIG SET port 0
            $rd CONFIG SET tls-port $srv_port
            $rd close

            set rd [redis [srv 0 host] $srv_port 0 1]
            $rd PING
            $rd close
        }

        test {TLS: Working with an encrypted keyfile} {
            # Create an encrypted version
            set keyfile [lindex [r config get tls-key-file] 1]
            set keyfile_encrypted "$keyfile.encrypted"
            exec -ignorestderr openssl rsa -in $keyfile -out $keyfile_encrypted -aes256 -passout pass:1234 2>/dev/null

            # Using it without a password fails
            catch {r config set tls-key-file $keyfile_encrypted} e
            assert_match {*Unable to update TLS*} $e

            # Now use a password
            r config set tls-key-file-pass 1234
            r config set tls-key-file $keyfile_encrypted
        }

	    test {TLS: Auto-authenticate using tls-auth-clients-user (CN)} {
	        # Create a user matching the CN in the client certificate (CN=Client-only)
	        r ACL SETUSER {Client-only} on >clientpass allcommands allkeys

	        # Map the client certificate CN to the ACL user name.
	        r CONFIG SET tls-auth-clients-user CN

	        # Connect over TLS using the test client certificate (CN=Client-only)
	        set s [redis [srv 0 host] [srv 0 port] 0 1]
	        catch {$s PING} e
	        assert_match {PONG} $e
	        assert_equal "Client-only" [$s ACL WHOAMI]
	    }

	    foreach user_type {"non-existent" "disabled"} {
	        test "TLS: $user_type user cannot auto-authenticate via certificate" {
	            if {$user_type eq "non-existent"} {
	                # Ensure the Client-only user does not exist so auto-auth will fail
	                catch {r ACL DELUSER {Client-only}}
	            } else {
	                r ACL SETUSER {Client-only} on >clientpass allcommands allkeys
	                r ACL SETUSER {Client-only} off  ;# Disable the user
	            }
	            r ACL LOG RESET
	            r CONFIG SET tls-auth-clients-user CN

	            # Capture the current value of acl_access_denied_tls_cert from INFO stats
	            set info_before [r INFO stats]
	            regexp {acl_access_denied_tls_cert:(\d+)} $info_before -> before

	            # Connect over TLS using the test client certificate (CN=Client-only)
	            # Since there is no matching ACL user or user is disabled, auto-auth should fail
	            # and the connection should remain authenticated as the default user
	            set s [redis [srv 0 host] [srv 0 port] 0 1]
	            assert_equal "default" [$s ACL WHOAMI]

	            # The ACL LOG should contain a single entry with reason "tls-cert"
	            # and username "Client-only"
	            set log [r ACL LOG]
	            assert_equal 1 [llength $log]
	            set entry [lindex $log 0]
	            assert_equal "tls-cert" [dict get $entry reason]
	            assert_equal "Client-only" [dict get $entry username]

	            # INFO stats should report that acl_access_denied_tls_cert increased by 1
	            set info_after [r INFO stats]
	            regexp {acl_access_denied_tls_cert:(\d+)} $info_after -> after
	            assert {$after == $before + 1}

	            # Verify fallback to password auth works after cert auth fails
	            r ACL SETUSER testuser on >testpass +@all ~*
	            $s AUTH testuser testpass
	            assert_equal "testuser" [$s ACL WHOAMI]
	            assert_equal "PONG" [$s PING]

	            # Clean up
	            r ACL DELUSER testuser
	            catch {r ACL DELUSER {Client-only}}
	        }
	    }

        test {TLS: cert CN with embedded NUL cannot impersonate ACL user} {
            # Regression test for the cert-CN NUL-byte auth bypass: a CA-signed
            # cert with CN "admin\x00innocent" must not auto-authenticate as the
            # privileged "admin" user, since sdsnew() would truncate it at the NUL.
            r ACL SETUSER admin on >admin-very-strong-password-1234567890 allcommands allkeys
            r CONFIG SET tls-auth-clients-user CN
            r ACL LOG RESET

            lassign [mint_nul_cn_cert $::tlsdir attacker_nul "admin" "innocent"] crt key
            set s [redis [srv 0 host] [srv 0 port] 0 1 [list -certfile $crt -keyfile $key]]

            # ::tls::init sets process-global defaults for every later ::tls::socket in
            # this test client, so restore them now that the handshake is done — the cert
            # files are deleted below, and a stale default would break all later servers.
            ::tls::init \
                -cafile "$::tlsdir/ca.crt" \
                -certfile "$::tlsdir/client.crt" \
                -keyfile "$::tlsdir/client.key"

            # Capture before cleanup so it always runs even if the assertion fails.
            set whoami [$s ACL WHOAMI]
            set log [r ACL LOG]

            catch {$s close}
            r ACL DELUSER admin
            r CONFIG SET tls-auth-clients-user OFF
            foreach ext {crt key csr der tbs sig} {
                file delete -force "$::tlsdir/attacker_nul.$ext"
            }

            assert_equal "default" $whoami

            # The full binary-safe CN must be logged verbatim (NUL preserved),
            # proving it was never truncated to "admin" and used for auto-auth.
            assert_equal 1 [llength $log]
            set entry [lindex $log 0]
            assert_equal "tls-cert" [dict get $entry reason]
            assert_equal "admin\x00innocent" [dict get $entry username]
        }
    }
}

# tls-expected-peer-name certificate name verification.
#
# These tests share a single top-level server that presents a certificate whose
# SAN contains redis.local / cluster.local (tests/tls/san.crt) and acts as the
# replication master / MIGRATE target. Each test nests only the replica (or
# MIGRATE source) it needs, so the top-level server is actually used rather than
# being an idle wrapper.
if {$::tls} {
    set san_crt [format "%s/tests/tls/san.crt" [pwd]]
    set san_key [format "%s/tests/tls/san.key" [pwd]]
    start_server [list tags {"tls"} overrides [list tls-cert-file $san_crt tls-key-file $san_key]] {
        set master_host [srv 0 host]
        set master_port [srv 0 port]

        test {TLS: tls-expected-peer-name accepts a matching certificate SAN} {
            start_server [list overrides [list tls-expected-peer-name "redis.local"]] {
                set replica [srv 0 client]
                $replica replicaof $master_host $master_port
                wait_for_condition 50 100 {
                    [string match {*master_link_status:up*} [$replica info replication]]
                } else {
                    fail "Replication link did not come up with a matching tls-expected-peer-name"
                }
            }
        }

        test {TLS: tls-expected-peer-name rejects a mismatching certificate SAN} {
            start_server [list overrides [list tls-expected-peer-name "wrong.example.com"]] {
                set replica [srv 0 client]
                $replica replicaof $master_host $master_port
                # Wait for the connection attempt to resolve one way or the other:
                # either the link comes up (which would be a bug) or the replica logs
                # the TLS certificate verification failure. Anchoring on the failure
                # log lets us conclude quickly instead of waiting out a fixed window.
                wait_for_condition 50 100 {
                    [string match {*master_link_status:up*} [$replica info replication]] ||
                    [count_log_message 0 "certificate verify failed"] > 0
                } else {
                    fail "Replica never resolved its connection attempt (neither up nor errored)"
                }
                # The peer cert has no matching SAN, so the link must not be up.
                assert_no_match {*master_link_status:up*} [$replica info replication]
            }
        }

        test {TLS: tls-expected-peer-name honors a full-label wildcard SAN but not a partial one} {
            # Wildcards are matched from the certificate, not from the option: the
            # cert's "*.wild.local" matches the concrete name node.wild.local, ...
            start_server [list overrides [list tls-expected-peer-name "node.wild.local"]] {
                set replica [srv 0 client]
                $replica replicaof $master_host $master_port
                wait_for_condition 50 100 {
                    [string match {*master_link_status:up*} [$replica info replication]]
                } else {
                    fail "Replication link did not come up through the certificate's full-label wildcard"
                }
            }
            # ... while its partial-label "f*.partial.local" never matches, although
            # OpenSSL would accept foo.partial.local without
            # X509_CHECK_FLAG_NO_PARTIAL_WILDCARDS.
            start_server [list overrides [list tls-expected-peer-name "foo.partial.local"]] {
                set replica [srv 0 client]
                $replica replicaof $master_host $master_port
                wait_for_condition 50 100 {
                    [string match {*master_link_status:up*} [$replica info replication]] ||
                    [count_log_message 0 "certificate verify failed"] > 0
                } else {
                    fail "Replica never resolved its connection attempt (neither up nor errored)"
                }
                assert_no_match {*master_link_status:up*} [$replica info replication]
            }
        }

        test {TLS: tls-expected-peer-name matches any of multiple listed names} {
            # Start with a single non-matching name so the link stays down; then set a
            # space-separated list via CONFIG SET (a single argument, so it is not split)
            # whose second entry (cluster.local) is present in the cert SAN.
            start_server [list overrides [list tls-expected-peer-name "absent.example.com"]] {
                set replica [srv 0 client]
                $replica replicaof $master_host $master_port
                wait_for_condition 50 100 {
                    [string match {*master_link_status:up*} [$replica info replication]] ||
                    [count_log_message 0 "certificate verify failed"] > 0
                } else {
                    fail "Replica never resolved its connection attempt (neither up nor errored)"
                }
                assert_no_match {*master_link_status:up*} [$replica info replication]
                $replica config set tls-expected-peer-name "absent.example.com cluster.local"
                wait_for_condition 50 100 {
                    [string match {*master_link_status:up*} [$replica info replication]]
                } else {
                    fail "Replication link did not come up when the cert matched the second listed name"
                }
            }
        }

        test {TLS: tls-expected-peer-name takes effect on CONFIG SET at runtime} {
            start_server [list overrides [list tls-expected-peer-name "wrong.example.com"]] {
                set replica [srv 0 client]
                $replica replicaof $master_host $master_port
                # Wrong name: the link stays down and the replica logs a verify failure.
                wait_for_condition 50 100 {
                    [string match {*master_link_status:up*} [$replica info replication]] ||
                    [count_log_message 0 "certificate verify failed"] > 0
                } else {
                    fail "Replica never resolved its connection attempt (neither up nor errored)"
                }
                assert_no_match {*master_link_status:up*} [$replica info replication]
                # Correct the expected name at runtime; the next reconnect should succeed.
                $replica config set tls-expected-peer-name "redis.local"
                wait_for_condition 50 100 {
                    [string match {*master_link_status:up*} [$replica info replication]]
                } else {
                    fail "Replication link did not recover after correcting tls-expected-peer-name at runtime"
                }
            }
        }

        test {TLS: tls-expected-peer-name is enforced on MIGRATE (blocking connect)} {
            # MIGRATE opens its target via the blocking connect path, which must apply
            # the same peer-name verification as the async connect path. The shared
            # server is the MIGRATE target (it presents the SAN cert).
            start_server [list overrides [list tls-expected-peer-name "wrong.example.com"]] {
                set src [srv 0 client]
                $src set k1 v1
                # Mismatch: the TLS handshake to the target fails, so MIGRATE errors
                # and the key is not moved. (A failed connect is not cached.)
                catch {$src migrate $master_host $master_port k1 9 5000} e
                assert_match {*IOERR*} $e
                assert_equal 1 [$src exists k1]

                # Correct the expected name: a fresh connection verifies and succeeds.
                $src config set tls-expected-peer-name "redis.local"
                assert_equal {OK} [$src migrate $master_host $master_port k1 9 5000]
                assert_equal 0 [$src exists k1]
            }
        }

        test {TLS: tls-expected-peer-name can be set and cleared} {
            # Round-trip through the config's validation (isValidTlsExpectedPeerName):
            # a name is accepted, and an empty value clears it (the validator receives
            # "" before the empty-to-null conversion and always allows clearing).
            r config set tls-expected-peer-name node.cluster.local
            assert_equal {node.cluster.local} [lindex [r config get tls-expected-peer-name] 1]
            r config set tls-expected-peer-name ""
            assert_equal {} [lindex [r config get tls-expected-peer-name] 1]
        }

        test {TLS: tls-expected-peer-name warns about parent-domain entries} {
            # A leading dot is a legitimate OpenSSL parent-domain pattern, but it
            # matches subdomains at any depth, so its scope is surfaced in the log
            # rather than left silent.
            set base [count_log_message 0 "beginning with a dot"]

            r config set tls-expected-peer-name ".example.com"
            assert_equal [expr {$base + 1}] [count_log_message 0 "beginning with a dot"]
            assert_equal 1 [count_log_message 0 "has 1 entry beginning with a dot"]

            # An explicit host name adds no advisory.
            r config set tls-expected-peer-name "redis.local"
            assert_equal [expr {$base + 1}] [count_log_message 0 "beginning with a dot"]

            # Several parent-domain entries are reported on one line, with their number.
            r config set tls-expected-peer-name "redis.local .a.example.com .b.example.com"
            assert_equal [expr {$base + 2}] [count_log_message 0 "beginning with a dot"]
            assert_equal 1 [count_log_message 0 "has 2 entries beginning with a dot"]

            r config set tls-expected-peer-name ""
        }

        test {TLS: parent-domain advisory is logged at startup} {
            # The advisory is emitted from the post-load config checks, so it appears
            # for a value that comes from the config file, not only from CONFIG SET.
            start_server [list overrides [list tls-expected-peer-name ".local"]] {
                assert_equal 1 [count_log_message 0 "beginning with a dot"]
                assert_equal {.local} [lindex [r config get tls-expected-peer-name] 1]
            }
        }

        test {TLS: parent-domain advisory is not repeated for included configs} {
            # "include" recursively reloads an entire config file, so an advisory
            # emitted once per completed load is repeated for every nesting level.
            # It must be reported once for the configured value instead.
            # The path must be absolute: the generated config sets "dir" before the
            # overrides, and that chdir()s the server away from the test root.
            set inner [file normalize [tmpfile "peer-name-include"]]
            set fd [open $inner w]
            puts $fd "tls-expected-peer-name .example.com"
            close $fd

            start_server [list overrides [list include $inner]] {
                assert_equal {.example.com} [lindex [r config get tls-expected-peer-name] 1]
                assert_equal 1 [count_log_message 0 "beginning with a dot"]
            }
            file delete $inner
        }

        test {TLS: parent-domain advisory is not repeated when TLS is enabled later} {
            # The advisory is reported when the option is set; configuring TLS
            # afterwards must not repeat it. Boot with TLS fully disabled and
            # talk over the plain port (the suite's servers configure TLS at
            # startup): set the option, then enable TLS. Exactly one advisory.
            start_server [list overrides [list tls-port 0 tls-replication no tls-cluster no] wait_ready false] {
                wait_for_condition 50 100 {
                    [count_log_message 0 "Ready to accept"] > 0
                } else {
                    fail "Server did not start"
                }
                set rr [redis [srv 0 host] [srv 0 pport] 0 0]
                $rr config set tls-expected-peer-name ".example.com"
                assert_equal 1 [count_log_message 0 "beginning with a dot"]
                # srv 0 port is the overridden tls-port (0), so allocate a fresh one.
                $rr config set tls-port [find_available_port $::baseport $::portcount]
                assert_equal 1 [count_log_message 0 "beginning with a dot"]
                $rr close
            }
        }

        test {TLS: parent-domain advisory is not repeated for a combined CONFIG SET} {
            # A single command setting both the option and tls-port applies the
            # option and performs the initial TLS configuration in one go.
            # Still exactly one advisory.
            start_server [list overrides [list tls-port 0 tls-replication no tls-cluster no] wait_ready false] {
                wait_for_condition 50 100 {
                    [count_log_message 0 "Ready to accept"] > 0
                } else {
                    fail "Server did not start"
                }
                set rr [redis [srv 0 host] [srv 0 pport] 0 0]
                $rr config set tls-expected-peer-name ".example.com" tls-port [find_available_port $::baseport $::portcount]
                assert_equal 1 [count_log_message 0 "beginning with a dot"]
                $rr close
            }
        }

        test {TLS: tls-expected-peer-name rejects a whitespace-only value} {
            # A value with no usable name (only spaces) would otherwise be stored
            # and then refuse every connection; it must be rejected at config time.
            catch {r config set tls-expected-peer-name "   "} e
            assert_match {*no usable name*} $e
            # Tabs/other whitespace are not name separators (only spaces are), so a
            # tab-only value, or whitespace embedded in a name, would be passed to
            # OpenSSL verbatim and silently match nothing. Reject those too.
            catch {r config set tls-expected-peer-name "\t"} e
            assert_match {*whitespace*} $e
            catch {r config set tls-expected-peer-name "redis.local\tcluster.local"} e
            assert_match {*whitespace*} $e
            # A real name is still accepted; clear afterwards.
            r config set tls-expected-peer-name node.cluster.local
            assert_equal {node.cluster.local} [lindex [r config get tls-expected-peer-name] 1]
            r config set tls-expected-peer-name ""
        }

        test {TLS: tls-expected-peer-name rejects IP addresses} {
            # The option takes DNS names only. An IP address is refused at config
            # time -- alone or mixed with names, IPv4 or IPv6 -- rather than being
            # accepted and failing the handshake.
            foreach val {"127.0.0.1" "10.0.0.1 redis.local" "redis.local ::1"} {
                catch {r config set tls-expected-peer-name $val} e
                assert_match {*DNS names only*} $e
            }
            assert_equal {} [lindex [r config get tls-expected-peer-name] 1]
        }
    }
}

# redis-cli / redis-benchmark verify the server certificate's identity by default
# ("verify-full"): besides chaining to the trusted CA, the certificate must carry
# the name given to --sni, or else the host that was dialed (an IP or DNS name).
# --no-verify-hostname drops back to chain-only validation ("verify-ca"),
# --insecure to none, and --tls-expected-peer-name verifies an explicit identity
# instead of the dialed host / SNI.
#
# Fixtures: the harness's default server certificate (tests/tls/server.crt)
# carries IP:127.0.0.1, IP:::1 and DNS:localhost; tests/tls/san.crt carries only
# DNS names (redis.local, cluster.local); tests/tls/redis.crt carries no SAN at
# all. All three chain to the same test CA, so without identity verification the
# tools would accept any of them for any address.
if {$::tls} {
    source tests/support/cli.tcl
    source tests/support/benchmark.tcl

    set redis_crt [format "%s/tests/tls/redis.crt" [pwd]]
    set redis_key [format "%s/tests/tls/redis.key" [pwd]]
    set san_crt [format "%s/tests/tls/san.crt" [pwd]]
    set san_key [format "%s/tests/tls/san.key" [pwd]]

    start_server {tags {"tls" "cli"}} {
        set host [srv 0 host]
        set port [srv 0 port]

        test {TLS: redis-cli verifies the dialed IP against the certificate by default} {
            exec {*}[rediscli $host $port] PING
        } {PONG}

        test {TLS: redis-cli verifies the dialed DNS name against the certificate by default} {
            exec {*}[rediscli localhost $port] PING
        } {PONG}

        test {TLS: redis-cli verifies the name given to --sni} {
            # server.crt does not carry redis.local, so declaring that name fails
            # the handshake even though the dialed IP is in the certificate.
            catch {exec {*}[rediscli $host $port {--sni redis.local}] PING} e
            assert_match {*does not carry the expected identity 'redis.local'*} $e
            assert_match {*--no-verify-hostname*} $e

            exec {*}[rediscli $host $port {--sni redis.local --no-verify-hostname}] PING
        } {PONG}

        test {TLS: redis-cli rejects contradictory identity options} {
            catch {exec {*}[rediscli $host $port {--tls-expected-peer-name redis.local --no-verify-hostname}] PING} e
            assert_match {*mutually exclusive*} $e
            catch {exec {*}[rediscli $host $port {--insecure --tls-expected-peer-name redis.local}] PING} e
            assert_match {*--insecure cannot be combined*} $e
        }

        test {TLS: redis-cli validates --tls-expected-peer-name values} {
            catch {exec {*}[rediscli $host $port [list --tls-expected-peer-name "   "]] PING} e
            assert_match {*no usable name*} $e
            catch {exec {*}[rediscli $host $port [list --tls-expected-peer-name "redis.local\tcluster.local"]] PING} e
            assert_match {*whitespace*} $e
            # An IP address must be the only name: OpenSSL requires both the IP
            # and a DNS name to match when the two kinds are combined.
            catch {exec {*}[rediscli $host $port [list --tls-expected-peer-name "127.0.0.1 redis.local"]] PING} e
            assert_match {*only expected peer name*} $e
        }

        test {TLS: redis-benchmark verifies the server identity by default} {
            set out [exec {*}[redisbenchmark $host $port {-t ping -n 1 -c 1 -q}]]
            assert_match {*PING*} $out
        }

        # A trusted certificate that carries no identity at all.
        start_server [list overrides [list tls-cert-file $redis_crt tls-key-file $redis_key]] {
            set chost [srv 0 host]
            set cport [srv 0 port]

            test {TLS: redis-cli rejects a trusted certificate lacking the dialed address} {
                catch {exec {*}[rediscli $chost $cport] PING} e
                assert_match "*does not carry the expected identity '$chost'*" $e
                assert_match {*--no-verify-hostname*} $e
            }

            test {TLS: --no-verify-hostname and --insecure accept a certificate lacking the address} {
                assert_equal PONG [exec {*}[rediscli $chost $cport {--no-verify-hostname}] PING]
                assert_equal PONG [exec {*}[rediscli $chost $cport {--insecure}] PING]
                # --insecure already implies no identity check; combining is harmless.
                assert_equal PONG [exec {*}[rediscli $chost $cport {--insecure --no-verify-hostname}] PING]
            }

            test {TLS: the identity is verified before AUTH is sent} {
                r config set requirepass secret
                r acl log reset
                # Mismatch: the handshake fails, so the password never leaves the
                # client and the server records no authentication attempt.
                catch {exec {*}[rediscli $chost $cport {-a wrongpass --no-auth-warning}] PING} e
                assert_match {*does not carry the expected identity*} $e
                assert_equal 0 [llength [r acl log]]
                # The same client with identity verification off does send AUTH.
                catch {exec {*}[rediscli $chost $cport {--no-verify-hostname -a wrongpass --no-auth-warning}] PING} e
                assert_match {*WRONGPASS*} $e
                assert_equal 1 [llength [r acl log]]
                r config set requirepass ""
            }

            test {TLS: redis-benchmark rejects a trusted certificate lacking the dialed address} {
                catch {exec {*}[redisbenchmark $chost $cport {-t ping -n 1 -c 1 -q}]} e
                assert_match {*does not carry the expected identity*} $e
                set out [exec {*}[redisbenchmark $chost $cport {--no-verify-hostname -t ping -n 1 -c 1 -q}]]
                assert_match {*PING*} $out
            }
        }

        # A trusted certificate carrying DNS names but not the dialed IP.
        start_server [list overrides [list tls-cert-file $san_crt tls-key-file $san_key]] {
            set bhost [srv 0 host]
            set bport [srv 0 port]

            test {TLS: a certificate without the dialed IP is accepted when --sni names it} {
                catch {exec {*}[rediscli $bhost $bport] PING} e
                assert_match "*does not carry the expected identity '$bhost'*" $e
                assert_equal PONG [exec {*}[rediscli $bhost $bport {--sni redis.local}] PING]
                catch {exec {*}[rediscli $bhost $bport {--sni wrong.local}] PING} e
                assert_match {*does not carry the expected identity 'wrong.local'*} $e
            }

            test {TLS: --tls-expected-peer-name overrides the dialed host and SNI} {
                assert_equal PONG [exec {*}[rediscli $bhost $bport {--tls-expected-peer-name cluster.local}] PING]
                # The explicit identity wins over a non-matching SNI.
                assert_equal PONG [exec {*}[rediscli $bhost $bport {--sni wrong.local --tls-expected-peer-name cluster.local}] PING]
                # Any listed name may match.
                assert_equal PONG [exec {*}[rediscli $bhost $bport [list --tls-expected-peer-name "absent.local cluster.local"]] PING]
                catch {exec {*}[rediscli $bhost $bport {--tls-expected-peer-name absent.local}] PING} e
                assert_match {*does not carry the expected identity 'absent.local'*} $e
            }

            test {TLS: --tls-expected-peer-name honors a full-label wildcard SAN but not a partial one} {
                # Same wildcard rules as the server's option, through the shared
                # helper: "*.wild.local" in the cert matches node.wild.local, the
                # partial-label "f*.partial.local" does not match foo.partial.local.
                assert_equal PONG [exec {*}[rediscli $bhost $bport {--tls-expected-peer-name node.wild.local}] PING]
                catch {exec {*}[rediscli $bhost $bport {--tls-expected-peer-name foo.partial.local}] PING} e
                assert_match {*does not carry the expected identity 'foo.partial.local'*} $e
            }

            test {TLS: --tls-expected-peer-name warns about parent-domain entries} {
                # A leading dot is OpenSSL's parent-domain pattern: it matches any
                # subdomain at any depth (here redis.local), so its scope is
                # surfaced rather than left silent, like the server does.
                set out [exec {*}[rediscli $bhost $bport {--tls-expected-peer-name .local}] PING 2>@1]
                assert_match {*beginning with a dot*} $out
                assert_match {*PONG*} $out
            }
        }
    }
}

# tls-session-caching governs the server side session cache only. Session
# tickets, which carry the session state to the client under a key only the
# server holds, are issued and accepted with caching off as well, so clients
# that support them keep resuming sessions. A session resumes only on a
# connection with the same client certificate requirements as the one it was
# established on, and no certificate is exchanged again: the resumed connection
# stands on the verdict of the full handshake.
if {$::tls} {
    start_server {tags {"tls"} overrides {tls-session-caching no}} {
        set host [srv 0 host]
        set port [srv 0 port]
        set sess [file join [pwd] tests/tmp resume.[pid].pem]
        set client [list -cert $::tlsdir/client.crt -key $::tlsdir/client.key]

        # The lifetime a saved session reports, in seconds.
        proc saved_session_lifetime {sess} {
            set saved [exec openssl sess_id -in $sess -noout -text 2>@1]
            if {![regexp {lifetime hint: (\d+) \(seconds\)} $saved -> lifetime]} {
                fail "the saved session reports no lifetime"
            }
            return $lifetime
        }

        test {sessions resume by ticket with tls-session-caching no and client certificates required} {
            # tls-auth-clients is at its default, yes: the suite's client
            # certificate is verified on the full handshake.
            assert_equal yes [lindex [r config get tls-auth-clients] 1]
            foreach ver [tls_client_versions $host $port] {
                file delete $sess
                set out [openssl_s_client $host $port $ver {*}$client -sess_out $sess]
                assert_match {*New, TLSv1*} $out
                # Without a cache there is no cache timeout to apply: the
                # ticket carries OpenSSL's default lifetime of two hours.
                assert_equal 7200 [saved_session_lifetime $sess]
                set out [openssl_s_client $host $port $ver {*}$client -sess_in $sess]
                assert_match {*Reused, TLSv1*} $out
            }
        }

        test {tickets expire after tls-session-cache-timeout with tls-session-caching yes} {
            set old_session_caching [lindex [r config get tls-session-caching] 1]
            r config set tls-session-caching yes
            set timeout [lindex [r config get tls-session-cache-timeout] 1]
            foreach ver [tls_client_versions $host $port] {
                file delete $sess
                set out [openssl_s_client $host $port $ver {*}$client -sess_out $sess]
                assert_match {*New, TLSv1*} $out
                assert_equal $timeout [saved_session_lifetime $sess]
            }
            r config set tls-session-caching $old_session_caching
            file delete $sess
        }
    }

    # tls-auth-clients is read when a connection is accepted and changes
    # without rebuilding the SSL context, so the sessions issued before a
    # change stay in the server cache and their tickets stay decryptable. A
    # session is resumed only on a connection with the same client certificate
    # requirements as the one it was established on, so tightening the setting
    # applies to those sessions too: a client that resumed without a
    # certificate under no or optional runs a full handshake under yes, where
    # one is required.
    start_server {tags {"tls"} overrides {tls-auth-clients no}} {
        set host [srv 0 host]
        set port [srv 0 port]
        set sess [file join [pwd] tests/tmp tighten.[pid].pem]
        set client "-cert $::tlsdir/client.crt -key $::tlsdir/client.key"

        test {tightening tls-auth-clients at runtime applies to the sessions issued before it} {
            set old_session_caching [lindex [r config get tls-session-caching] 1]
            r config set tls-session-caching yes
            set old_auth [lindex [r config get tls-auth-clients] 1]
            foreach from {no optional} {
                r config set tls-auth-clients $from
                set variants {
                    {-tls1_2}            TLSv1.2 ticket
                    {-tls1_2 -no_ticket} TLSv1.2 id
                }
                if {[tls13_supported $host $port]} {
                    set variants [concat {{-tls1_3} TLSv1.3 ticket} $variants]
                }
                foreach {flags proto by} $variants {
                    # Issue a session without a certificate. The connection is
                    # kept open until the end: the server drops the cached
                    # session of a connection its peer closed first.
                    file delete $sess
                    set issuing [openssl_s_client_open $host $port {*}$flags -sess_out $sess]
                    wait_for_condition 50 100 {
                        [file exists $sess] && ![catch {exec openssl sess_id -in $sess -noout}]
                    } else {
                        fail "no session was saved from the client port"
                    }
                    set saved [exec openssl sess_id -in $sess -noout -text 2>@1]
                    assert_match "*Protocol*: $proto*" $saved
                    if {$by eq "ticket"} {
                        assert_match {*TLS session ticket:*} $saved
                    } else {
                        assert_no_match {*TLS session ticket:*} $saved
                        assert {[regexp {Session-ID: [0-9A-F]+} $saved]}
                    }

                    # Require certificates. Presented without one, the session
                    # is not resumed, and the full handshake run instead is
                    # refused for the missing certificate.
                    r config set tls-auth-clients yes
                    set loglines [count_log_lines 0]
                    set out [openssl_s_client $host $port {*}$flags -sess_in $sess]
                    assert_no_match {*Reused, TLSv1*} $out
                    wait_for_log_messages 0 \
                        {"*Error accepting a client connection*peer did not return a certificate*"} \
                        $loglines 50 100

                    # Presented with a certificate, it is not resumed either:
                    # the certificate is verified in a full handshake, which
                    # succeeds.
                    set out [openssl_s_client $host $port {*}$flags {*}$client -sess_in $sess]
                    assert_match {*New, TLSv1*} $out
                    assert_no_match {*Reused, TLSv1*} $out
                    assert_no_match {*alert number*} $out

                    # Positive control: back under the issuing setting the same
                    # session resumes, so the refusals above were the change at
                    # work, not a session that had become unusable.
                    r config set tls-auth-clients $from
                    set out [openssl_s_client $host $port {*}$flags -sess_in $sess]
                    assert_match {*Reused, TLSv1*} $out

                    assert_match {*New, TLSv1*} [openssl_s_client_close $issuing]
                }
            }
            r config set tls-auth-clients $old_auth
            r config set tls-session-caching $old_session_caching
            file delete $sess
        }
    }
}
