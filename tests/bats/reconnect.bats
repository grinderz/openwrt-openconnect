#!/usr/bin/env bats

setup() {
    cd "$BATS_TEST_TMPDIR" || return
    # Keep router paths inside this test. Wait for the background stop
    # instead of sleeping so assertions never race the child process.
    cat > wrapper <<'SH'
client() { echo call >> connects; return "$RESULT"; }
service() { echo "$1" >> service_calls; }
logger() { :; }
sleep() { wait; }
SH
    sed -e 's|/tmp/oc-vpn|./oc-vpn|g' \
        -e 's|/usr/sbin/openconnect|client|' \
        -e 's|/etc/init.d/oc-vpn|service|' \
        "$BATS_TEST_DIRNAME/../../etc/openconnect-vpn/run.sh" >> wrapper
    counter=oc-vpn.cookie-rejected
}

@test "three cookie rejections stop the service and block another attempt" {
    for attempt in 1 2; do
        run env RESULT=2 sh wrapper vpn.example.org
        [ "$status" -eq 2 ]
        [ "$(cat "$counter")" = "$attempt" ]
        [ ! -e service_calls ]
    done
    run env RESULT=2 sh wrapper vpn.example.org
    [ "$status" -eq 1 ]
    [ "$(cat "$counter")" = 3 ]
    [ "$(cat service_calls)" = stop ]
    run env RESULT=0 sh wrapper vpn.example.org
    [ "$status" -eq 1 ]
    [ "$(wc -l < connects)" -eq 3 ]
}

@test "a network error resets the consecutive rejection count" {
    for attempt in 1 2; do
        run env RESULT=2 sh wrapper vpn.example.org
        [ "$status" -eq 2 ]
        [ "$(cat "$counter")" = "$attempt" ]
    done
    run env RESULT=1 sh wrapper vpn.example.org
    [ "$status" -eq 1 ]
    [ ! -e "$counter" ]
    run env RESULT=2 sh wrapper vpn.example.org
    [ "$status" -eq 2 ]
    [ "$(cat "$counter")" = 1 ]
    [ ! -e service_calls ]
}
