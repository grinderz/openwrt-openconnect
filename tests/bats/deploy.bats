#!/usr/bin/env bats

setup() {
    root="$BATS_TEST_DIRNAME/../.."
    export HOME="$BATS_TEST_TMPDIR/test home"
    mkdir -p "$HOME/bin" "$BATS_TEST_TMPDIR/bin"
    cp "$root/tests/mock-ssh.sh" "$BATS_TEST_TMPDIR/bin/ssh"
    : > "$HOME/vpn.conf"
    keep=/etc/openconnect-vpn/config
    list="$HOME/sysupgrade.conf"
}

deploy() {
    run env -i HOME="$HOME" TMPDIR="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_TMPDIR/bin:$PATH" \
        OC_HOST=router probe=absent probe_status=0 keep_status="${keep_status:-0}" \
        sh "$root/deploy.sh" -c "$HOME/vpn.conf" "$@"
}

@test "append once when absent from the list and keep other entries" {
    echo "$keep.old" > "$list"
    deploy
    [ "$status" -eq 0 ]
    [ "$(cat "$list")" = "$keep.old"$'\n'"$keep" ]
    deploy
    [ "$status" -eq 0 ]
    [ "$(cat "$list")" = "$keep.old"$'\n'"$keep" ]
}

@test "separate a final entry without a newline" {
    printf '%s' "$keep.old" > "$list"
    deploy
    [ "$status" -eq 0 ]
    printf '%s\n' "$keep.old" "$keep" | cmp - "$list"
}

@test "a missing list is only created on a real run" {
    deploy -n
    [ "$status" -eq 0 ]
    [[ "$output" == *"would be added to /etc/sysupgrade.conf"* ]]
    [ ! -e "$list" ]
    [ ! -e "$HOME/writes" ]
    deploy
    [ "$status" -eq 0 ]
    [ "$(cat "$list")" = "$keep" ]
}

@test "grep error stops deployment before writing anything" {
    printf '#!/bin/sh\nexit 2\n' > "$HOME/bin/grep"
    chmod +x "$HOME/bin/grep"
    echo existing > "$list"
    deploy
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot check /etc/sysupgrade.conf"* ]]
    [ ! -e "$HOME/writes" ]
    [ "$(cat "$list")" = existing ]
}

@test "SSH failure invalidates even a plausible answer" {
    keep_status=255 deploy
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot check /etc/sysupgrade.conf"* ]]
    [ ! -e "$HOME/writes" ]
    [ ! -e "$list" ]
}

@test "a dangling symlink is not a missing sysupgrade list" {
    ln -s "$HOME/missing" "$list"
    deploy
    [ "$status" -ne 0 ]
    [[ "$output" == *"cannot check /etc/sysupgrade.conf"* ]]
    [ ! -e "$HOME/writes" ]
    [ ! -e "$HOME/missing" ]
}
