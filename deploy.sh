#!/bin/sh
# deploy.sh -- install/update files from etc/ onto an OpenWrt router over ssh.
#
# Copies only changed files (sha256 comparison) and sets permissions.
# Does NOT enable or restart the oc-vpn service -- do that manually:
#   ssh <router> '/etc/init.d/oc-vpn restart'
#
# Usage:
#   ./deploy.sh              # deploy changed files
#   ./deploy.sh -n           # dry run: show what would change
#   ./deploy.sh -c my.conf   # use an alternative config file
#   OC_HOST=root@router.example.org ./deploy.sh
#
# Config order: -c FILE, vpn.conf next to the script, then
# ~/.config/openwrt-openconnect/vpn.conf (XDG_CONFIG_HOME respected).
# The OC_HOST environment variable overrides the router address.
# RC_<KEY> values in vpn.conf are patched into etc/openconnect-vpn/config
# before upload and make that file managed from here (see below).
# (Deliberately not plain HOST: zsh and some systems set that to the
# local hostname.)

set -eu

BASE="$(cd "$(dirname "$0")" && pwd)"
SRC="$BASE/etc"
CONFIG="$BASE/vpn.conf"
[ -f "$CONFIG" ] || CONFIG="${XDG_CONFIG_HOME:-$HOME/.config}/openwrt-openconnect/vpn.conf"

DRY_RUN=0
cli_dry_run=0
while getopts "c:nh" opt; do
    case "$opt" in
        c) CONFIG="$OPTARG"
           [ -f "$CONFIG" ] || { echo "config not found: $CONFIG" >&2; exit 1; } ;;
        n) cli_dry_run=1 ;;
        h|*) sed -n '2,18p' "$0"; exit 0 ;;
    esac
done
readonly cli_dry_run

# shellcheck source=profile.sh
. "$BASE/profile.sh"
if [ "$cli_dry_run" = 1 ]; then DRY_RUN=1; fi
require_router

# File list: local_path  remote_path  mode
FILES="
openconnect-vpn/config       /etc/openconnect-vpn/config   600
openconnect-vpn/vpnc-script  /etc/openconnect-vpn/vpnc-script  755
openconnect-vpn/run.sh       /etc/openconnect-vpn/run.sh       755
init.d/oc-vpn.init           /etc/init.d/oc-vpn            755
"

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }

# /etc/openconnect-vpn/config: the repo file is a template. RC_<KEY> values
# from the selected workstation profile
# replace the matching KEY= lines. With at least one RC_ set the config is
# managed from here: the router's copy is replaced, the previous one kept as
# config.bak. Without any, the old behaviour: the router's copy is left alone
# and the template goes up as config.new to merge by hand.
RC_KEYS="VPN_PROTOCOL VPN_USERAGENT DISABLE_IPV6 DISABLE_DTLS VPN_IFACE SESSION_FILE VPN_ROUTES IGNORE_SERVER_ROUTES USE_DEFAULT_ROUTE USE_VPN_DNS VPN_DNS_DOMAINS LOG_SERVER_CONFIG"
RENDERED="$(mktemp)"
trap 'rm -f "$RENDERED" "$RENDERED.tmp"' EXIT
CONFIG_MANAGED=0
cp "$SRC/openconnect-vpn/config" "$RENDERED"
for k in $RC_KEYS; do
    is_set=''; v=''
    eval "is_set=\${RC_$k+set}; v=\${RC_$k:-}"
    [ -n "$is_set" ] || continue
    # The router sources this file again. Escape shell metacharacters
    # inside double quotes without interpreting awk replacement escapes.
    if ! K="$k" V="$v" awk '
        BEGIN {
            key = ENVIRON["K"] "="
            value = ENVIRON["V"]
            for (i = 1; i <= length(value); i++) {
                ch = substr(value, i, 1)
                if (ch == "\\" || ch == "\"" || ch == "$" || ch == "`") escaped = escaped "\\"
                escaped = escaped ch
            }
        }
        index($0, key) == 1 { count++; print key "\"" escaped "\""; next }
        { print }
        END { if (count != 1) exit 1 }
    ' "$RENDERED" > "$RENDERED.tmp"; then
        echo "cannot render RC_$k: awk failed or expected exactly one $k assignment" >&2
        exit 1
    fi
    mv "$RENDERED.tmp" "$RENDERED"
    CONFIG_MANAGED=1
done

/bin/sh -n "$RENDERED" || { echo "invalid rendered router config" >&2; exit 1; }

# Use one ControlMaster for all calls. Pass the socket path as a single
# argument even when HOME contains spaces. Only uploads read stdin.
router_ssh() {
    ssh -o ControlMaster=auto -S "$HOME/.ssh/deploy-%r@%h:%p" -o ControlPersist=30 "$@"
}

# Fail early with a clear error if the router is unreachable; this also
# opens the ControlMaster connection reused by every later call.
router_ssh -n "$OC_HOST" true || { echo "cannot reach $OC_HOST" >&2; exit 1; }

# Request one record per fixed path in a single SSH call. A failed read of
# an existing file must not look like a first install.
REMOTE_PATHS="$(echo "$FILES" | awk 'NF { printf "%s ", $2 }')"
checksum_error() {
    echo "cannot read router checksums" >&2
    exit 1
}
REMOTE_SUMS=$(router_ssh -n "$OC_HOST" "for file in $REMOTE_PATHS; do
    if [ -f \"\$file\" ]; then
        sha256sum \"\$file\" || exit 1
    elif [ ! -e \"\$file\" ] && [ ! -L \"\$file\" ]; then
        printf 'missing  %s\n' \"\$file\"
    else
        exit 1
    fi
done") || checksum_error

# Check the entire reply before any upload, including a truncated success.
printf '%s\n' "$REMOTE_SUMS" | awk -v paths="$REMOTE_PATHS" '
    BEGIN { count = split(paths, expected) }
    NF != 2 || $2 != expected[NR] { exit 1 }
    $1 != "missing" && (length($1) != 64 || $1 ~ /[^0-9a-fA-F]/) { exit 1 }
    END { if (NR != count) exit 1 }
' || checksum_error

local_sha() {
    # Do not let a pipeline mask an error or compare two missing hashes.
    result=$(shasum -a 256 < "$1") || return 1
    digest=${result%% *}
    [ "${#digest}" -eq 64 ] || return 1
    case "$digest" in *[!0123456789abcdefABCDEF]*) return 1 ;; esac
    printf '%s\n' "$digest"
}

CHANGED=0
NEEDS_MERGE=0

# Hash all files before writing. Queue each entry as separate arguments
# so local paths need no escaping or word splitting.
set --
while read -r local remote mode; do
    [ -n "$local" ] || continue
    src="$SRC/$local"
    [ "$remote" = "/etc/openconnect-vpn/config" ] && src="$RENDERED"
    [ -f "$src" ] || { echo "missing file: $src" >&2; exit 1; }

    hash=$(local_sha "$src") || { echo "cannot compute SHA256 for $local" >&2; exit 1; }
    remote_hash=$(printf '%s\n' "$REMOTE_SUMS" | awk -v f="$remote" '$2 == f { print $1 }')
    if [ "$hash" = "$remote_hash" ]; then
        printf '    %-35s unchanged\n' "$remote"
        continue
    fi
    set -- "$@" "$remote" "$mode" "$src"
done <<EOF
$FILES
EOF

# Probe before the first upload. Only a missing file or grep's no-match
# status allows an append. Require an explicit answer even if ssh exits 0.
KEEP="/etc/openconnect-vpn/config"
keep_state=$(router_ssh -n "$OC_HOST" "
    if [ ! -e /etc/sysupgrade.conf ] && [ ! -L /etc/sysupgrade.conf ]; then
        echo add
    elif [ ! -f /etc/sysupgrade.conf ]; then
        exit 2
    elif grep -qxF '$KEEP' /etc/sysupgrade.conf; then
        echo listed
    elif [ \$? -eq 1 ]; then
        echo add
    else
        exit 2
    fi") || keep_state=unknown
case "$keep_state" in
    listed|add) ;;
    *) echo "cannot check /etc/sysupgrade.conf" >&2; exit 1 ;;
esac

while [ "$#" -gt 0 ]; do
    remote=$1 mode=$2 src=$3
    shift 3

    if [ "$DRY_RUN" = 1 ]; then
        printf '    %-35s \033[1;33mwould be updated\033[0m\n' "$remote"
        CHANGED=1
        continue
    fi

    create_only=
    if [ "$remote" = "/etc/openconnect-vpn/config" ]; then
        if [ "$CONFIG_MANAGED" = 1 ]; then
            router_ssh -n "$OC_HOST" "[ ! -f '$remote' ] || (umask 077 && cp '$remote' '$remote.bak' && chmod 600 '$remote.bak')"
        else
            # Only a successful probe can authorize a first install.
            state=$(router_ssh -n "$OC_HOST" "if [ -f '$remote' ]; then echo present;
                elif [ ! -e '$remote' ] && [ ! -L '$remote' ]; then echo absent; fi") || state=unknown
            case "$state" in
                present)
                    remote=$remote.new
                    NEEDS_MERGE=1 ;;
                absent)
                    # The operator may create the file after the probe.
                    create_only='set -C && ' ;;
                *) echo "cannot determine whether $remote exists" >&2; exit 1 ;;
            esac
        fi
    fi

    info "updating $remote"
    # Upload via ssh pipe: scp needs sftp-server on the router,
    # which dropbear does not ship
    router_ssh "$OC_HOST" "mkdir -p '$(dirname "$remote")' && umask 077 && ${create_only}cat > '$remote' && chmod $mode '$remote'" < "$src"
    CHANGED=1
done

# Keep the VPN config across sysupgrade: list it in /etc/sysupgrade.conf
if [ "$keep_state" = add ]; then
    if [ "$DRY_RUN" = 1 ]; then
        printf '    %-35s \033[1;33mwould be added to /etc/sysupgrade.conf\033[0m\n' "$KEEP"
        CHANGED=1
    else
        info "adding $KEEP to /etc/sysupgrade.conf"
        # Command substitution removes a final newline. Preserve an
        # unterminated last entry by separating it from the new path.
        router_ssh -n "$OC_HOST" "
            if [ -s /etc/sysupgrade.conf ]; then
                last=\$(tail -c 1 /etc/sysupgrade.conf) || exit 2
                if [ -n \"\$last\" ]; then
                    echo >> /etc/sysupgrade.conf || exit 2
                fi
            fi
            echo '$KEEP' >> /etc/sysupgrade.conf"
        CHANGED=1
    fi
else
    printf '    %-35s in sysupgrade.conf\n' "$KEEP"
fi

if [ "$DRY_RUN" = 1 ]; then
    info "dry run: nothing was changed"
elif [ "$CHANGED" = 1 ]; then
    info "done; apply with: ssh $OC_HOST '/etc/init.d/oc-vpn restart'"
    if [ "$NEEDS_MERGE" = 1 ]; then
        info "config uploaded as config.new: merge it into /etc/openconnect-vpn/config on the router"
    fi
else
    info "everything up to date"
fi

# Close the master connection
router_ssh -O exit "$OC_HOST" 2>/dev/null || true
