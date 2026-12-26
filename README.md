# vpn-auth

Obtains an OpenConnect session cookie (Cisco ASA) on a desktop machine and
optionally pushes it to an OpenWrt router, restarting the `oc-vpn` service.
Two authentication paths, one per tunnel-group type:

- `vpn-auth.sh` — form-based login + password + SMS code
- `vpn-auth-sso.sh` — SAML/SSO in a browser window

Shared helper functions (csd-wrapper lookup, session save/push) live in
`lib.sh`, sourced by both scripts.

## Authentication

### Password + SMS (`vpn-auth.sh`)

Plain `openconnect --authenticate`, form-based (`--no-external-auth`, no SAML/browser):

- **1st factor** — password obtained by running `PASSWORD_CMD`.
- **2nd factor** — SMS code. The password goes first through an open FIFO → the server
  sends an SMS → the script prompts for the code → appends it to the same stream.
- **Hostscan (CSD)** — the stock `csd-post.sh` from the openconnect brew package.

### Browser SAML/SSO (`vpn-auth-sso.sh`)

For tunnel-groups using the *embedded browser* SAML flow (single-sign-on-v2),
which plain `openconnect --external-browser` cannot handle ("No SSO handler").
Uses [openconnect-sso](https://github.com/vlaci/openconnect-sso) (Qt WebEngine
login window; the form is filled by hand — no autofill, no keyring). Install:

```sh
uv tool install --python 3.12 --with "setuptools<81" openconnect-sso
```

Some ASAs demand a hostscan report even for the SAML group (`error id=13`
otherwise), which stock openconnect-sso does not support:
`openconnect-sso-csd.py` monkeypatches it to run `csd-post.sh` between the
init request and the browser step.

The cookie is bound to the User-Agent that obtained it; the script records a
matching `VPN_USERAGENT` in the session file and the router picks it up
automatically.

## Configuration

Run `make help` for lint and test targets. Both authentication scripts and
`deploy.sh` read a shared shell profile on each run. They look for
the first matching file in this order. A missing explicit file is an error.

1. The file specified by `-c FILE`.
2. `vpn.conf` next to the scripts, for a local override.
3. `$XDG_CONFIG_HOME/openwrt-openconnect/vpn.conf`, defaulting to
   `~/.config/openwrt-openconnect/vpn.conf`.

Copy `vpn.conf.example` to the XDG location or to `vpn.conf` next to the
scripts and edit it. The profile is sourced as shell code. Use a private
directory (0700), restrict the file to its owner (0600) and keep passwords in
a password manager. For example, set `PASSWORD_CMD="passp show vpn/example | head -n 1"`
if `passp` is available as an executable. Set `OC_HOST` to the router's SSH
alias and keep any `RC_*` overrides in the same profile.

Both login clients now load the profile with `set -e`, just like
`deploy.sh`. An unhandled failure such as a failed assignment from a
command stops the script before login, even in a dry run. The profile must
also return success. For an optional setting at the end of the file, use
`if` because `[ ... ] && ...` returns a failure when the test is false.

```sh
if [ -n "${WORK:-}" ]; then
    VPN_GROUP=work
fi
```

To share a trusted profile between workstations, you can link the XDG
directory to `~/sync/openwrt/openconnect/` containing `vpn.conf`. Keep session
files local. Before switching profiles, check for a local override and run
`./vpn-auth.sh -n` privately. To check just the push destination in Bash, use
the same `-c FILE` as for login if applicable.

```bash
(set -o pipefail; ./vpn-auth.sh -n -p | grep '^push:')
```

The full output includes the password command and VPN options.

Command-line flags override config values. The `OC_HOST` environment variable
overrides the router address. Set it in the selected profile or environment
before running `deploy.sh` (including `-n`) or either login script with `-p`.
Local authentication without a push does not require a router address.
Set `VPN_GROUP` for form authentication in `vpn-auth.sh` and `VPN_SSO_GROUP`
for SAML in `vpn-auth-sso.sh`. See `vpn.conf.example` for both settings.

Both clients use the first CSD wrapper found. A normal login tries to
make an automatically selected file executable and stops before
authentication if that fails. A dry run only warns. An explicit
`CSD_WRAPPER` must already be executable.

Usage:

```sh
./vpn-auth.sh          # cookie saved locally to ./session
./vpn-auth.sh -p       # + push to the router and restart oc-vpn
./vpn-auth.sh -c work.conf -p
./vpn-auth.sh -n -p    # dry run: resolved settings, commands, push target; no auth
./vpn-auth-sso.sh -p   # same via browser SSO
./vpn-auth-sso.sh -n   # dry run for the SSO path
./deploy.sh            # push etc/ files to the router (deploy/update)
./deploy.sh -n         # compare with the router over SSH without uploading files
```

`deploy.sh` only copies files (and keeps `/etc/openconnect-vpn/config` listed
in `/etc/sysupgrade.conf` so it survives firmware upgrades) — after it, apply
changes with:

```sh
ssh router-example '/etc/init.d/oc-vpn restart'
```

For a custom session path, set `OC_HOST_SESSION` to the path the router
reads from `SESSION_FILE`. The workstation's own `SESSION_FILE` only controls
the local copy. If you already manage the router configuration through
`RC_*`, set `RC_SESSION_FILE="$OC_HOST_SESSION"` after `OC_HOST_SESSION`
in the profile. Otherwise update the router setting by hand to keep
manual control of the file.

Set `RC_<KEY>` overrides such as `RC_VPN_IFACE` and `RC_VPN_ROUTES` in the
selected workstation profile. Before connecting, `deploy.sh` applies each
override to exactly one assignment in `etc/openconnect-vpn/config`. Values
are quoted so the router reads them literally. With at least one override,
`deploy.sh` replaces the router's copy, keeping the previous one as
`config.bak`. Without any, an existing config is never overwritten: the new
version goes up as `config.new` to merge by hand. A first install requires
confirmation that the file is absent. If the SSH check fails or the reply
is ambiguous, deployment stops. Both modes require a working local
`shasum`. Before uploading, the script validates all four local checksums,
requires a checksum or an explicit indication of absence for each router
file and checks the router's `/etc/sysupgrade.conf`. A missing file or entry
is added after the uploads. A read or SSH error stops the deployment.

## Router setup (OpenWrt)

One-time preparation on the router, in addition to `./deploy.sh`:

1. Install openconnect: `opkg update && opkg install openconnect`
   (pulls in `kmod-tun`).
2. Declare the tunnel interface in `/etc/config/network` — the name must
   match `VPN_IFACE` in `/etc/openconnect-vpn/config`:

   ```
   config interface 'vpn'
       option proto 'none'
       option device 'vpntun'
   ```

3. Add the interface to a firewall zone in `/etc/config/firewall` (e.g. a
   `vpn` zone with forwarding from `lan`), otherwise LAN traffic will not
   pass through the tunnel:

   ```
   config zone
       option name 'vpn'
       list network 'vpn'
       option input 'REJECT'
       option output 'ACCEPT'
       option forward 'REJECT'
       option masq '1'
       option mtu_fix '1'

   config forwarding
       option src 'lan'
       option dest 'vpn'
   ```

4. Reload: `service network reload && service firewall reload`.
5. Enable the service so it starts on boot: `service oc-vpn enable`.
   `deploy.sh` only copies files; enabling and restarting `oc-vpn` is manual.

Diagnostics on the router: `/etc/init.d/oc-vpn diag` — shows the interface
state, tunnel routes and recent log lines.

The session file lives in `/tmp/oc-vpn.session` (tmpfs): it does not survive
a reboot — push a fresh one with `./vpn-auth.sh -p`.

If the server rejects the cookie (expired session, HTTP 401) three times in
a row, the service stops itself instead of retrying forever — check
`logread` for `cookie rejected by server`, then push a fresh session with
`./vpn-auth.sh -p` (it restarts the service).

## Session timeouts (Cisco ASA)

Read the CSTP CONNECT headers for the selected gateway and tunnel group.
The gateway supplies the limits in seconds. Policies can differ between groups.

| Header | Example from one group | What to check |
|---|---|---|
| `X-CSTP-Session-Timeout` | 345600 s (96 h) | Maximum session lifetime measured from authentication. Reconnecting with the same cookie does not restart this timer. |
| `X-CSTP-Idle-Timeout` | 18000 s (5 h) | How long an idle tunnel can remain connected. |
| `X-CSTP-Disconnected-Timeout` | 18000 s (5 h) | How long the session may remain disconnected before a new login is required. |
| DPD / Keepalive | 30 s / 20 s | Peer detection and keepalive intervals. Neither extends the maximum session lifetime. |

For example, if the tunnel drops 95 hours after login, the session has at
most one hour left, even with a five-hour disconnection allowance.

Compare the time since login with the time since disconnection. If the
session has expired, authenticate again with the form or SSO script for
the selected group. Keep session cookies and unredacted logs private.

## Development

`make test` checks profile selection and router address overrides for all
three entry points using temporary configurations and a mock SSH client.
Install Bats for the deployment and reconnect tests included in `make test`.
Run those alone with `make test.bats`. No test contacts a router or starts
a VPN client.

`make lint` runs shellcheck over every script (the ones under `etc/`
included), ruff over the Python helper and the pre-commit hooks; gitleaks is
among them, since `vpn.conf` and `session` are gitignored and a pasted secret
must not reach the history of a public repo. CI runs both targets on pushes
and pull requests. Renovate updates actions, hooks and ShellCheck weekly.
