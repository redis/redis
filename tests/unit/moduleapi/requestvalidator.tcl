set testmodule [file normalize tests/modules/requestvalidator.so]

start_server {tags {"modules external:skip"}} {
    test {Request validator is released on failed load} {
        assert_error {*Error loading*} {r module load $testmodule fail}
        assert_equal OK [r set denied initial]
        assert_equal OK [r module load $testmodule]
    }

    test {Only matching commands reach the validator and denied writes do not run} {
        set before [r validator.count]
        assert_equal PONG [r ping]
        assert_equal initial [r get denied]
        assert_equal $before [r validator.count]
        assert_equal OK [r SET allowed value]
        assert_error {ERR request rejected} {r sEt denied updated}
        assert_equal initial [r get denied]
        assert_equal [expr {$before + 2}] [r validator.count]
    }

    test {ACL denials take precedence over request validation} {
        r acl setuser reader on nopass ~* +get
        set reader [redis_client]
        $reader auth reader password
        set before [r validator.count]
        assert_error {NOPERM*} {$reader set denied value}
        assert_equal $before [r validator.count]
        $reader close
        r acl deluser reader
    }

    test {Wrong arity is rejected before validation} {
        set before [r validator.count]
        assert_error {*wrong number*} {r set denied}
        assert_equal $before [r validator.count]
    }

    test {A rejected request aborts the transaction at queue time} {
        r multi
        assert_equal QUEUED [r set allowed changed]
        assert_error {ERR request rejected} {r set denied updated}
        assert_error {EXECABORT*} {r exec}
        assert_equal value [r get allowed]
    }

    test {Explicit removal and module unload release validators} {
        assert_equal 1 [r validator.remove]
        assert_equal 0 [r validator.remove]
        assert_equal OK [r set denied changed]
        r module unload requestvalidator
        r module load $testmodule
        assert_error {ERR request rejected} {r set denied updated}
        r module unload requestvalidator
        assert_equal OK [r set denied updated]
    }
}

start_server {tags {modules repl external:skip}} {
    start_server {} {
        set primary [srv 0 client]
        set replica [srv -1 client]
        $replica module load $testmodule
        test {Local request validators do not reject primary writes on a replica} {
            $replica replicaof [srv 0 host] [srv 0 port]
            wait_for_sync $replica
            set before [$replica validator.count]
            $primary set denied replicated
            wait_for_ofs_sync $primary $replica
            assert_equal replicated [$replica get denied]
            assert_equal $before [$replica validator.count]
        }
    }
}
