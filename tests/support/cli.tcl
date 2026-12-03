proc rediscli_tls_config {testsdir} {
    set tlsdir [file join $testsdir tls]
    set cert [file join $tlsdir client.crt]
    set key [file join $tlsdir client.key]
    set cacert [file join $tlsdir ca.crt]

    if {$::tls} {
        return [list --tls --cert $cert --key $key --cacert $cacert]
    } else {
        return {}
    }
}

# Connection overrides must use the host/port arguments so credentials stay scoped.
proc rediscli {host port {opts {}}} {
    set cmd [list src/redis-cli -h $host -p $port]
    lappend cmd {*}[rediscli_tls_config "tests"]
    lappend cmd {*}$opts
    set auth [::redis::external_auth $host $port]
    if {$auth ne {}} {
        binary scan $auth c* bytes
        set octal {}
        foreach byte $bytes { append octal [format {\0%03o} [expr {$byte & 255}]] }
        # Decode after exec to avoid Tcl 8.5 re-encoding non-BMP password bytes.
        set cmd [list sh -c {
            REDISCLI_AUTH=$(printf '%b.' "$1")
            REDISCLI_AUTH=${REDISCLI_AUTH%.}
            export REDISCLI_AUTH
            shift
            exec "$@"
        } redis-cli $octal {*}$cmd]
    }
    return $cmd
}

# Returns command line for executing redis-cli with a unix socket address
proc rediscli_unixsocket {unixsocket {opts {}}} {
    return [list src/redis-cli -s $unixsocket {*}$opts]
}

# Run redis-cli with specified args on the server of specified level.
# Returns output broken down into individual lines.
proc rediscli_exec {level args} {
    set cmd [rediscli_unixsocket [srv $level unixsocket] $args]
    set fd [open "|$cmd" "r"]
    set ret [lrange [split [read $fd] "\n"] 0 end-1]
    close $fd

    return $ret
}
