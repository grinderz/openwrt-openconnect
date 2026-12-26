#!/bin/sh
set -eu
socket='' operation='' no_stdin=0
while getopts "nS:o:O:" opt; do
    case "$opt" in
        n) no_stdin=1 ;;
        S) socket=$OPTARG ;;
        o) ;;
        O) operation=$OPTARG ;;
        *) exit 2 ;;
    esac
done
shift "$((OPTIND - 1))"
[ "$socket" = "$HOME/.ssh/deploy-%r@%h:%p" ]
[ "$1" = router ]
[ "$TMPDIR" = "${HOME%/*}" ]
if [ "$operation" = exit ]; then
    [ "$#" -eq 1 ]
    echo closed >> "$HOME/connections"
    exit 0
fi
[ "$#" -eq 2 ]
cmd=$2
case "$cmd" in
    *"cat > "*) [ "$no_stdin" -eq 0 ] ;;
    *) [ "$no_stdin" -eq 1 ] ;;
esac
case "$cmd" in
    true) exit 0 ;;
    *"/etc/sysupgrade.conf"*)
        # Run the actual probe or append against a local test file.
        cd "$HOME"
        remote=$(printf '%s\n' "$cmd" | sed 's|/etc/sysupgrade.conf|sysupgrade.conf|g')
        PATH="$HOME/bin:$PATH" sh -c "$remote"
        exit "${keep_status:-0}" ;;
    "for file in "*)
        # Exercise the actual probe against the fixture, including read errors.
        cd "$HOME"
        remote=$(printf '%s\n' "$cmd" | sed 's|/etc/|./etc/|g')
        sums=$(PATH="$HOME/bin:$PATH" sh -c "$remote")
        sums=$(printf '%s\n' "$sums" | sed 's| \./etc/| /etc/|')
        case ${reply:-} in
            empty) ;;
            partial) printf '%s\n' "$sums" | sed '$d' ;;
            duplicate) printf '%s\n' "$sums" | sed 's|/etc/init.d/oc-vpn|/etc/openconnect-vpn/config|' ;;
            malformed) printf '%s\n' "$sums" | sed '1s/^missing/bad/' ;;
            *) printf '%s\n' "$sums" ;;
        esac
        exit "${remote_status:-0}" ;;
    "if [ -f "*)
        echo "${probe?}"
        exit "${probe_status?}" ;;
    *"cp '"*|*"cat > "*)
        echo "$cmd" >> "$HOME/writes"
        case "$cmd" in
            *"cat > '/etc/openconnect-vpn/config'"*) cat > "$HOME/rendered" ;;
            *"cat > "*) cat >/dev/null ;;
        esac ;;
    *) echo "unexpected SSH command: $cmd" >&2; exit 2 ;;
esac
