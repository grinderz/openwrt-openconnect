# shellcheck shell=sh
# Shared by deploy.sh (POSIX sh) and both authentication clients (Bash).
# The caller selects CONFIG, including any -c override, before sourcing this file.

OC_HOST_ENV=${OC_HOST:-}
OC_HOST=
if [ -f "$CONFIG" ]; then
    # POSIX dot searches PATH for a bare name. Load exactly the checked file.
    case "$CONFIG" in */*) ;; *) CONFIG=./$CONFIG ;; esac
    # All callers source this file with errexit enabled. Do not wrap the
    # dot command in a conditional, which would mask errors in the profile.
    # Give silent failures context before the caller sets its cleanup trap.
    trap 'if [ "$?" -ne 0 ]; then printf "cannot load config: %s\n" "$CONFIG" >&2; fi' EXIT
    # shellcheck disable=SC1090
    . "$CONFIG"
    trap - EXIT
fi
if [ -n "$OC_HOST_ENV" ]; then
    OC_HOST=$OC_HOST_ENV
fi

require_router() {
    case "${OC_HOST:-}" in
        ''|-*|*[[:space:]]*)
            echo "Set OC_HOST to the SSH destination in the selected profile or environment." >&2
            exit 1 ;;
    esac
}
