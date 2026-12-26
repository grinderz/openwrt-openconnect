#!/bin/sh
# Check the three workstation commands without reading local credentials.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/test home" TMPDIR="$tmp" PATH="$tmp/bin:$PATH"
unset XDG_CONFIG_HOME OC_HOST
mkdir -p "$tmp/bin" "$tmp/client" "$HOME/.config/openwrt-openconnect"
cp "$root"/vpn-auth*.sh "$root"/lib.sh "$root"/profile.sh "$root"/deploy.sh "$tmp/client/"
cp -R "$root/etc" "$tmp/client/"
cd "$tmp/client"

# deploy.sh reads the router's hashes even with -n. Check its target locally.
cat > "$tmp/bin/ssh" <<'STUB'
#!/bin/sh
echo ssh >> "$HOME/calls"
case "$*" in
    *"/etc/sysupgrade.conf"*) echo listed ;;
    *"for file in "*)
        printf 'missing  %s\n' /etc/openconnect-vpn/config /etc/openconnect-vpn/vpnc-script \
            /etc/openconnect-vpn/run.sh /etc/init.d/oc-vpn ;;
esac
case " $* " in
    *" $expected "*) exit 0 ;;
    *) exit 1 ;;
esac
STUB
chmod +x "$tmp/bin/ssh"
for tool in openconnect openconnect-sso csd-wrapper pass curl wget openssl; do
    cat > "$tmp/bin/$tool" <<'STUB'
#!/bin/sh
echo invoked >> "$HOME/calls"
exit 1
STUB
    chmod +x "$tmp/bin/$tool"
done

profile() {
    printf 'OC_HOST=%s\nCSD_WRAPPER="%s/bin/csd-wrapper"\n' "$1" "$tmp" > "$2"
}

check() {
    export expected="$1"
    shift
    for cmd in ./vpn-auth.sh ./vpn-auth-sso.sh; do
        plan=$("$cmd" -n -p "$@" -s cli.example.org)
        printf '%s\n' "$plan" | grep -Fq 'cli.example.org'
        printf '%s\n' "$plan" | grep -Fq "ssh $expected:"
    done
    ./deploy.sh -n "$@" >/dev/null
}

# Even deploy -n contacts SSH. Reject an unknown router before any external tool.
reject_command() {
    reason=$1
    shift
    if "$@" > "$tmp/output" 2>&1; then
        echo "Unexpected success for $1" >&2
        exit 1
    fi
    grep -Fq "$reason" "$tmp/output"
    [ ! -e "$HOME/calls" ]
}

reject() {
    reason=$1
    shift
    reject_command "$reason" ./deploy.sh -n "$@"
    for cmd in ./vpn-auth.sh ./vpn-auth-sso.sh; do
        reject_command "$reason" "$cmd" -n -p -s cli.example.org "$@"
    done
}

# Put a non-executable wrapper first in the automatic search on every host.
cat > "$tmp/bin/brew" <<'STUB'
#!/bin/sh
echo "$HOME"
STUB
chmod +x "$tmp/bin/brew"
wrapper="$HOME/libexec/openconnect/csd-post.sh"
mkdir -p "${wrapper%/*}"
: > "$wrapper"
chmod 644 "$wrapper"

reject OC_HOST
for cmd in ./vpn-auth.sh ./vpn-auth-sso.sh; do
    "$cmd" -n -s cli.example.org >/dev/null 2>"$tmp/warning"
    [ ! -x "$wrapper" ]
    grep -Fq "$wrapper is not executable" "$tmp/warning"
done
[ ! -e "$HOME/calls" ]

# A failed chmod must stop both clients before login, even if a later
# candidate is executable. Also cover a no-op chmod that reports success.
cp "$tmp/bin/csd-wrapper" csd-post.sh
mkdir "$tmp/blocked"
cat > "$tmp/blocked/chmod" <<'STUB'
#!/bin/sh
exit "$chmod_status"
STUB
chmod +x "$tmp/blocked/chmod"
for cmd in ./vpn-auth.sh ./vpn-auth-sso.sh; do
    for status in 1 0; do
        reject_command "Cannot make CSD wrapper executable: $wrapper" \
            env PATH="$tmp/blocked:$PATH" chmod_status="$status" "$cmd" -s cli.example.org
        [ ! -x "$wrapper" ]
    done
done

# Exercise normal resolution without starting either VPN client.
bash -c '. ./lib.sh; SCRIPT_DIR=$PWD; CSD_WRAPPER=""; resolve_csd_wrapper'
[ -x "$wrapper" ]

printf 'OC_HOST=""\n' > empty.conf
reject OC_HOST -c empty.conf
printf 'OC_HOST="-option"\n' > option.conf
reject OC_HOST -c option.conf

# The earlier assignments are valid even if Bash fails to parse the rest.
profile router broken.conf
printf 'VPN_GROUP="unterminated\n' >> broken.conf
reject broken.conf -c broken.conf

# Failed assignments must not be hidden by later valid settings.
profile router partial.conf
cat >> partial.conf <<'PROFILE'
VPN_SERVER=$(echo "profile failure" >&2; false)
VPN_USER=example
PROFILE
reject 'profile failure' -c partial.conf
profile router conditional.conf
printf '%s\n' '[ -n "" ] && VPN_GROUP=work' >> conditional.conf
reject 'cannot load config: ./conditional.conf' -c conditional.conf
mv profile.sh profile.off
reject profile.sh -c partial.conf
mv profile.off profile.sh

# The template must be fully rendered before even a read-only SSH probe.
profile router managed.conf
printf 'RC_VPN_IFACE=vpn0\n' >> managed.conf
cat > "$tmp/blocked/awk" <<'STUB'
#!/bin/sh
echo 'VPN_IFACE="vpn0"'
exit 2
STUB
chmod +x "$tmp/blocked/awk"
reject_command 'cannot render RC_VPN_IFACE' env PATH="$tmp/blocked:$PATH" ./deploy.sh -c managed.conf
template=etc/openconnect-vpn/config
sed '/^VPN_IFACE=/d' "$root/$template" > "$template"
reject_command 'cannot render RC_VPN_IFACE' ./deploy.sh -n -c managed.conf
cp "$root/$template" "$template"
printf 'VPN_IFACE="duplicate"\n' >> "$template"
reject_command 'cannot render RC_VPN_IFACE' ./deploy.sh -c managed.conf
cp "$root/$template" "$template"

printf '%s\n' 'invalid="' >> "$template"
reject_command 'invalid rendered router config' ./deploy.sh -c managed.conf
cp "$root/$template" "$template"

printf 'PUSH=1\n' > push.conf
for cmd in ./vpn-auth.sh ./vpn-auth-sso.sh; do
    reject_command OC_HOST "$cmd" -n -c push.conf
done
profile home "$HOME/.config/openwrt-openconnect/vpn.conf"
# An explicit missing profile must never fall back to a configured router.
reject "config not found" -c missing.conf
check home
export XDG_CONFIG_HOME="$tmp/custom config"
mkdir -p "$XDG_CONFIG_HOME/openwrt-openconnect"
profile xdg "$XDG_CONFIG_HOME/openwrt-openconnect/vpn.conf"
check xdg
profile local vpn.conf
check local
profile explicit override.conf
check explicit -c override.conf
printf '%s\n' 'false || VPN_USER=example' >> override.conf
check explicit -c override.conf
cat >> override.conf <<'PROFILE'
if [ -n "${WORK:-}" ]; then
    VPN_GROUP=work
fi
PROFILE
check explicit -c override.conf
export OC_HOST="env"
check env -c ./override.conf

# Model router probes and log writes instead of running remote commands.
cp "$root/tests/mock-ssh.sh" "$tmp/bin/ssh"

deploy() {
    : > "$HOME/writes"
    env -i HOME="$HOME" TMPDIR="$TMPDIR" PATH="$tmp/bin:$PATH" OC_HOST=router \
        probe=absent probe_status=0 "$@" > "$tmp/output" 2>&1
}

fail_deploy() {
    reason=$1
    shift
    if deploy "$@"; then
        echo "Unexpected deploy success: $*" >&2
        exit 1
    fi
    grep -Fq "$reason" "$tmp/output"
    [ ! -s "$HOME/writes" ]
}

config=/etc/openconnect-vpn/config
echo "$config" > "$HOME/sysupgrade.conf"
deploy ./deploy.sh -n
[ "$(grep -c 'would be updated' "$tmp/output")" -eq 4 ]
[ ! -s "$HOME/writes" ]
deploy ./deploy.sh
[ "$(grep -c closed "$HOME/connections")" -eq 2 ]
[ "$(grep -c 'cat >' "$HOME/writes")" -eq 4 ]
grep -Fq "umask 077 && set -C && cat > '$config'" "$HOME/writes"

# A profile cannot turn off a command-line dry run, including an append
# to a missing sysupgrade list.
printf 'DRY_RUN=0\n' >> managed.conf
rm "$HOME/sysupgrade.conf"
deploy ./deploy.sh -n -c managed.conf
grep -Fq 'would be added' "$tmp/output"
[ ! -s "$HOME/writes" ]
[ ! -e "$HOME/sysupgrade.conf" ]
echo "$config" > "$HOME/sysupgrade.conf"

# Read one existing file and allow new files in the same deployment.
mkdir -p "$HOME/bin" "$HOME/etc/openconnect-vpn"
cp etc/openconnect-vpn/vpnc-script "$HOME/etc/openconnect-vpn/"
printf '#!/bin/sh\nexec shasum -a 256 "$@"\n' > "$HOME/bin/sha256sum"
chmod +x "$HOME/bin/sha256sum"
deploy ./deploy.sh
grep -q 'vpnc-script .*unchanged' "$tmp/output"
[ "$(grep -c 'cat >' "$HOME/writes")" -eq 3 ]
printf '#!/bin/sh\nexit 1\n' > "$HOME/bin/sha256sum"
fail_deploy "cannot read router checksums" ./deploy.sh
rm "$HOME/etc/openconnect-vpn/vpnc-script" "$HOME/bin/sha256sum"
for reply in empty partial duplicate malformed; do
    fail_deploy "cannot read router checksums" reply="$reply" ./deploy.sh
done
deploy probe=present ./deploy.sh
grep -Fq "cat > '$config.new'" "$HOME/writes"
if grep -Fq "'$config'" "$HOME/writes"; then exit 1; fi
literal=$(cat <<'VALUE'
Agent "quoted" $HOME $(printf changed) `printf changed` \path\ 'single' & end\
VALUE
)
deploy RC_VPN_IFACE=vpn0 "RC_VPN_USERAGENT=$literal" ./deploy.sh
grep -Fq "cp '$config' '$config.bak'" "$HOME/writes"
grep -Fq "cat > '$config'" "$HOME/writes"
grep -Fxq 'VPN_IFACE="vpn0"' "$HOME/rendered"
(
    # shellcheck disable=SC1091
    . "$HOME/rendered"
    [ "$VPN_USERAGENT" = "$literal" ]
)

# Never infer absence from a failed SSH call, even with plausible stdout.
fail_deploy "cannot determine" probe_status=255 ./deploy.sh
fail_deploy "cannot determine" probe= ./deploy.sh
fail_deploy "cannot determine" probe=unexpected ./deploy.sh
fail_deploy "cannot read router checksums" remote_status=255 ./deploy.sh

# A missing or failed shasum must never match a missing remote file.
# Put only the required tools in PATH for the missing-command case.
mkdir "$tmp/minimal"
for tool in dirname mktemp cp awk ssh rm sed sh; do
    ln -s "$(command -v "$tool")" "$tmp/minimal/$tool"
done
cat > "$tmp/bin/shasum" <<'STUB'
#!/bin/sh
case "$failure" in
    error) printf '%064d  -\n' 0; exit 1 ;;
    empty) exit 0 ;;
    short) echo 'abcd  -' ;;
    invalid) printf 'z%063d  -\n' 0 ;;
    late)
        if [ -e "$HOME/hashed" ]; then exit 1; fi
        : > "$HOME/hashed"
        printf '%064d  -\n' 0 ;;
esac
STUB
chmod +x "$tmp/bin/shasum"
for mode in '' -n; do
    fail_deploy "cannot compute SHA256" PATH="$tmp/minimal" ./deploy.sh ${mode:+"$mode"}
    rm -f "$HOME/hashed"
    for failure in error empty short invalid late; do
        fail_deploy "cannot compute SHA256" failure="$failure" ./deploy.sh ${mode:+"$mode"}
    done
done
