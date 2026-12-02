# gp-vpn

[![test](https://github.com/rizkyagungr/gp-vpn/actions/workflows/test.yml/badge.svg)](https://github.com/rizkyagungr/gp-vpn/actions/workflows/test.yml)

Connect to a **GlobalProtect** VPN from the macOS terminal, in the background, with the
authenticator (TOTP) code filled in for you.

```bash
gp_vpn.sh on       # connect, no windows, no code typing
gp_vpn.sh off      # disconnect
gp_vpn.sh status   # connected | disconnected
```

Built on [`openconnect`](https://www.infradead.org/openconnect/), so it needs no GlobalProtect
app and no clicking. Your password and authenticator secret stay in the macOS Keychain. They are
never written to a file, a shell history or a process list.

> Works for gateways that ask for **username + password + a TOTP code** (Google Authenticator
> style). SSO/SAML-only gateways are not supported.

## Quick start

You need macOS and [Homebrew](https://brew.sh). Five steps, once:

```bash
# 1. Get it and install the one dependency
git clone https://github.com/rizkyagungr/gp-vpn.git && cd gp-vpn
brew install openconnect

# 2. Tell it where your VPN is (host name only, no https://)
./gp_vpn.sh configure

# 3. Store your authenticator secret. Pick ONE:
./gp_vpn.sh import-qr ~/Downloads/qr.png    # from a screenshot of the enrolment QR
./gp_vpn.sh setup                           # or paste the base32 secret by hand
./gp_vpn.sh code                            # must match the code on your phone

# 4. Store your VPN password
./gp_vpn.sh set-password

# 5. Install the small root helper (asks for your Mac password once)
./gp_vpn.sh install-helper
```

Then connect:

```bash
./gp_vpn.sh on
```

Optional: make it a short command by adding this to `~/.zshrc`
(use the real path of your clone):

```bash
alias vpn="$HOME/path/to/gp-vpn/gp_vpn.sh"
```

After that, `vpn on` and `vpn off` work from any folder.

### Where do I get the authenticator secret?

When you enrol Google Authenticator for the VPN, the site shows a QR code. Take a screenshot of it
and use `import-qr`. The image is decoded **on your Mac** with Apple's Vision framework, so it is
never uploaded. It also accepts a Google Authenticator *Export accounts* QR; if that contains several
accounts, pass a name to pick one: `./gp_vpn.sh import-qr qr.png Work`. Delete the image afterwards.

If you only have the text secret, use `setup` instead. Whichever you use, run `./gp_vpn.sh code`
and check that the 6 digits match your phone.

## Commands

| Command | What it does |
|---|---|
| `configure` | Save the gateway host name and your user name (`~/.config/gp-vpn/config`). |
| `import-qr <image> [filter]` | Read the secret from a QR screenshot into the Keychain. |
| `setup` | Paste the base32 secret by hand into the Keychain. |
| `code` | Print the current 6-digit code, to compare with your phone. |
| `set-password` | Store or update the VPN password (asks twice to avoid typos). |
| `install-helper` | Install the root helper and the sudoers rule. Re-run after updating this repo. |
| `on` / `off` / `status` | Connect, disconnect, show state. |
| `ui-on` / `ui-off` / `ui-status` | Fallback that clicks the GlobalProtect app instead (slow, needs Accessibility access). Do not mix with `on`. |

Settings can also come from the environment, which wins over the config file:
`GP_VPN_PORTAL`, `GP_VPN_USER`, `GP_VPN_CONFIG` (alternate config path).

## How it works

```text
gp_vpn.sh on   (runs as you)
  ├─ reads password  ← Keychain item gp-vpn-password
  ├─ reads secret    ← Keychain item gp-vpn-totp  → generates the 6-digit code
  └─ pipes "password\ncode\n" into
       sudo /usr/local/libexec/gp-vpn-helper up <user> <gateway>     (runs as root)
         └─ openconnect --protocol=gp --usergroup=gateway ... --background
              ├─ logs in at the gateway and answers the code challenge
              ├─ sends the host-check (HIP) report
              └─ creates the tunnel, then detaches; PID in /var/run/gp-vpn.pid
```

`off` stops the process in the PID file. `status` checks only that process, not whether traffic
really flows.

Design choices worth knowing:

- **Gateway directly (`--usergroup=gateway`).** Going through the portal makes the gateway ask for
  the password and code a second time, and a code works only once.
- **A root helper plus one sudoers rule.** Creating a tunnel needs root. The rule allows exactly one
  root-owned program, which accepts only `up <user> <host>`, `down` and `status`, and rejects
  anything else (tested, see below). That is why `on` never asks for your Mac password.
- **The code is generated locally.** RFC 6238 (SHA-1, 30 s, 6 digits) with the Python 3 that ships
  with macOS, so no `oathtool`. The secret travels through the environment, not as an argument, so
  it never shows up in `ps`.

## Security

**What is stored where**

| Item | Location |
|---|---|
| Password | macOS Keychain, item `gp-vpn-password` |
| Authenticator secret | macOS Keychain, item `gp-vpn-totp` |
| Gateway host and user name | `~/.config/gp-vpn/config` (plain text, not secret) |
| Helper and sudoers rule | `/usr/local/libexec/gp-vpn-helper`, `/etc/sudoers.d/gp-vpn` |

This repository contains no credentials, hosts or accounts. Nothing is sent anywhere except to
your own VPN gateway.

**Trade-off you accept.** The sudoers rule lets your user start the helper without a password, and
the helper runs Homebrew's `openconnect`, which your user can modify. Malware already running as you
could abuse this to run code as root. That is acceptable on a personal laptop; do not use it on a
shared or locked-down machine. To remove it all:

```bash
sudo rm /etc/sudoers.d/gp-vpn /usr/local/libexec/gp-vpn-helper
security delete-generic-password -s gp-vpn-password
security delete-generic-password -s gp-vpn-totp
rm -r ~/.config/gp-vpn
```

Using this may be against your employer's IT policy. Check before you rely on it.

## Verification

Run the offline test suite (no VPN, Keychain, sudo or network needed):

```bash
tests/run.sh
```

It runs on every push in GitHub Actions on macOS (see the badge above), and checks:

| Area | What is proven |
|---|---|
| TOTP | Six official [RFC 6238](https://www.rfc-editor.org/rfc/rfc6238) test vectors give the exact expected codes. |
| QR import | A generated QR image decodes with Apple Vision back to the exact `otpauth://` URI. |
| Authenticator export | A Google Authenticator export payload yields the right secret, and an ambiguous filter is refused. |
| Config | Saved and read back; the environment overrides it; the file is parsed as data and never executed; bad host names are refused. |
| Root helper | Unknown actions and user/host values with shell characters, spaces or a leading `--` are rejected before `openconnect` is reached. |

Expected output ends with `All checks passed.`

**Not covered by automation:** the real connection. It needs a live gateway and account, so it
cannot run in CI. After setup, confirm it yourself:

```bash
./gp_vpn.sh on        # prints: Connected.
./gp_vpn.sh status    # prints: connected
curl -I https://<an internal site>   # reachable only through the VPN
./gp_vpn.sh off       # prints: Disconnected.
```

## Troubleshooting

| Symptom | Cause and fix |
|---|---|
| `No gateway configured` | Run `./gp_vpn.sh configure`. |
| `Login was rejected` | Password changed or expired: `set-password`. If it persists, compare `code` with your phone. |
| `Network is unreachable` / `Portal unreachable` | The network was reconfiguring (for example right after another VPN client disconnected). `on` waits 30 s; retry. |
| `Already connected` but nothing loads | Stale session. `off`, then `on`. |
| `No password in Keychain` / `No secret in Keychain` | Run `set-password` or `import-qr` / `setup`. |
| `openconnect not found` | `brew install openconnect`. |
| A site is blocked while connected | Some gateways restrict clients that fail the host check (HIP). Compare with the official app; try `ui-on`. |
| `not allowed assistive access` | Only for the `ui-*` fallback: allow your terminal under Privacy & Security → Accessibility. |

`ifconfig` is not a reliable status check, because a stale `utun` can keep its address after the
VPN is gone. Use `status`.

## Limits

- macOS only (uses Keychain, `security`, Apple Vision, `sudo`).
- No automatic reconnect after a network change or session expiry; run `on` again.
- The host-check report identifies the client as `mac-intel`, even on Apple Silicon. That is what
  most gateways accept, but yours may differ.

## License

[MIT](LICENSE)
