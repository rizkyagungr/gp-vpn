#!/bin/bash
# Connect/disconnect a GlobalProtect VPN in the background, with the authenticator code filled
# in automatically. See README.md for the full picture.
#
# Flow of `on`: read the password and TOTP secret from the Keychain, generate the 6-digit code,
# and pipe "password\ncode" into the root helper (gp-vpn-helper.sh), which runs openconnect.
# `off` stops that process. Both secrets live in the macOS Keychain, never in a file or in
# shell history.
#
# `ui-on`/`ui-off`/`ui-status` are a fallback that clicks the GlobalProtect app instead.

set -euo pipefail

KEYCHAIN_SERVICE="gp-vpn-totp"

usage() {
  cat <<EOF
Usage: $(basename "$0") <command>

  configure      Save your gateway host name and user name
  setup   Store the Google Authenticator secret (base32) in the Keychain
  import-qr <image> [filter]
          Read the secret from a QR screenshot (enrolment or Authenticator export)
  code    Print the current 6-digit code (to verify it matches your phone)
  set-password   Store or update your VPN password in the Keychain
  install-helper Install the root helper and sudoers rule (asks for your Mac password once)
  on      Connect in the background with openconnect, code included
  off     Disconnect
  status  Print connected or disconnected
  ui-on, ui-off, ui-status
          Same, but by clicking the GlobalProtect app (fallback; takes over the screen)
EOF
  exit 1
}

PASSWORD_SERVICE="gp-vpn-password"
HELPER_PATH="/usr/local/libexec/gp-vpn-helper"
SUDOERS_PATH="/etc/sudoers.d/gp-vpn"
VPN_PID_FILE="/var/run/gp-vpn.pid"
CONFIG_FILE="${GP_VPN_CONFIG:-$HOME/.config/gp-vpn/config}"
SCRIPT_DIR="$(cd "$(dirname "$(realpath "$0")")" && pwd)"

CONNECT_TIMEOUT_SECONDS=240
CONNECT_ATTEMPTS=3
STABLE_CHECK_SECONDS=12

# Drives the GlobalProtect menu-bar panel. Needs Accessibility access for the
# terminal app running this script (System Settings > Privacy & Security).
gp_ui() {
  osascript - "$1" <<'APPLESCRIPT'
on run argv
  set verb to item 1 of argv
  tell application "System Events"
    tell process "GlobalProtect"
      if verb is "toggle-panel" then
        click menu bar item 1 of menu bar 2
        return "ok"
      end if
      repeat with w from 1 to count of windows
        try
          if exists text field "Verification code" of window w then
            if verb is "state" then return "otp"
            if verb is "submit" then
              set codeField to text field "Verification code" of window w
              set focused of codeField to true
              set value of codeField to (system attribute "GP_CODE")
              delay 0.5
              click button "Verify" of window w
              return "submitted"
            end if
          end if
          if verb is "connect" and (exists button "Connect" of window w) then
            click button "Connect" of window w
            return "ok"
          end if
          if verb is "disconnect" and (exists button "Disconnect" of window w) then
            click button "Disconnect" of window w
            return "ok"
          end if
          if verb is "state" then
            set labels to value of every static text of window w
            if labels contains "Not Connected" then return "disconnected"
            if labels contains "Connected" then return "connected"
            if (exists button "Connect" of window w) then return "disconnected"
          end if
        end try
      end repeat
      if verb is "state" then return "closed"
      return "missing"
    end tell
  end tell
end run
APPLESCRIPT
}

# The panel is a pop-up that closes when focus leaves it, so open it on demand.
gp_state() {
  local state
  state="$(gp_ui state 2>/dev/null || true)"
  if [ "$state" = "closed" ] || [ -z "$state" ]; then
    gp_ui toggle-panel >/dev/null 2>&1 || true
    sleep 1.5
    state="$(gp_ui state 2>/dev/null || echo unknown)"
  fi
  echo "$state"
}

# Run this after changing the password at your VPN provider. Typing it twice avoids storing a typo,
# which would cause failed logins and could lock the account.
set_password() {
  local password confirmation
  read -rs -p "New VPN password (input hidden): " password
  echo
  read -rs -p "Repeat it: " confirmation
  echo
  [ -n "$password" ] || { echo "Empty password." >&2; exit 1; }
  [ "$password" = "$confirmation" ] || { echo "Passwords do not match; nothing saved." >&2; exit 1; }
  security add-generic-password -U -s "$PASSWORD_SERVICE" -a "$USER" -w "$password"
  echo "Saved to Keychain item '$PASSWORD_SERVICE'."
  echo "If you also use the GlobalProtect app (ui-on), update its saved password there too."
}

install_helper() {
  local rule
  rule="$(mktemp)"
  echo "$USER ALL=(root) NOPASSWD: $HELPER_PATH" >"$rule"
  sudo visudo -cf "$rule" >/dev/null
  sudo install -d -o root -g wheel -m 755 "$(dirname "$HELPER_PATH")"
  sudo install -o root -g wheel -m 755 "$SCRIPT_DIR/gp-vpn-helper.sh" "$HELPER_PATH"
  sudo install -o root -g wheel -m 440 "$rule" "$SUDOERS_PATH"
  rm -f "$rule"
  echo "Installed $HELPER_PATH and $SUDOERS_PATH."
}

# Plain key=value lines; read, never sourced, so the file cannot run code.
config_get() {
  [ -f "$CONFIG_FILE" ] || return 0
  sed -n "s/^$1=//p" "$CONFIG_FILE" | head -1
}

vpn_portal() {
  local portal="${GP_VPN_PORTAL:-$(config_get portal)}"
  [ -n "$portal" ] || { echo "No gateway configured. Run: $(basename "$0") configure" >&2; return 1; }
  echo "$portal"
}

vpn_user() {
  local user="${GP_VPN_USER:-$(config_get user)}"
  [ -n "$user" ] || user="$(defaults read "$HOME/Library/Preferences/com.paloaltonetworks.GlobalProtect.client" User 2>/dev/null || true)"
  [ -n "$user" ] || { echo "No user name configured. Run: $(basename "$0") configure" >&2; return 1; }
  echo "$user"
}

configure() {
  local portal user
  read -r -p "Gateway host name (for example vpn.example.com): " portal
  read -r -p "VPN user name: " user
  [[ "$portal" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { echo "Invalid host name." >&2; exit 1; }
  [[ "$user" =~ ^[A-Za-z0-9._@-]+$ ]] || { echo "Invalid user name." >&2; exit 1; }
  mkdir -p "$(dirname "$CONFIG_FILE")"
  printf 'portal=%s\nuser=%s\n' "$portal" "$user" >"$CONFIG_FILE"
  echo "Saved to $CONFIG_FILE."
}

vpn_running() {
  [ -f "$VPN_PID_FILE" ] && ps -p "$(cat "$VPN_PID_FILE")" >/dev/null 2>&1
}

# Right after GlobalProtect disconnects, the network can be unreachable for a few seconds.
wait_for_portal() {
  local portal="$1" deadline=$((SECONDS + 30))
  until curl -s -m 3 -o /dev/null "https://$portal/global-protect/prelogin.esp"; do
    [ "$SECONDS" -lt "$deadline" ] || { echo "Portal unreachable." >&2; return 1; }
    sleep 2
  done
}

vpn_on() {
  local password log portal user
  [ -x "$HELPER_PATH" ] || { echo "Run first: $(basename "$0") install-helper" >&2; return 1; }
  vpn_running && { echo "Already connected."; return 0; }
  password="$(security find-generic-password -s "$PASSWORD_SERVICE" -a "$USER" -w 2>/dev/null)" \
    || { echo "No password in Keychain. Run: $(basename "$0") set-password" >&2; return 1; }
  portal="$(vpn_portal)" && user="$(vpn_user)" || return 1
  wait_for_portal "$portal"
  # The daemon keeps its stdout open, so log to a file; a pipe would never close.
  log="$(mktemp)"
  # The log is a user-owned temp file on purpose; root never needs to write it.
  # shellcheck disable=SC2024
  printf '%s\n%s\n' "$password" "$(current_code)" | sudo -n "$HELPER_PATH" up "$user" "$portal" >"$log" 2>&1 || true
  if vpn_running; then
    echo "Connected."
    rm -f "$log"
  else
    sed -E 's/(COOKIE|authcookie)=.*/\1=[hidden]/I' "$log" >&2
    if grep -qiE "fail|invalid|incorrect|expired|denied|locked" "$log"; then
      echo "Login was rejected. If your password changed or expired, update it: $(basename "$0") set-password" >&2
    fi
    rm -f "$log"
    echo "Could not connect." >&2
    return 1
  fi
}

vpn_off() {
  sudo -n "$HELPER_PATH" down
  local deadline=$((SECONDS + 15))
  while vpn_running; do
    [ "$SECONDS" -lt "$deadline" ] || { echo "VPN process did not stop." >&2; return 1; }
    sleep 0.5
  done
  echo "Disconnected."
}

vpn_status() {
  vpn_running && echo connected || echo disconnected
}

wait_for_state() {
  local wanted="$1" deadline=$((SECONDS + $2))
  while [ "$SECONDS" -lt "$deadline" ]; do
    [ "$(gp_state)" = "$wanted" ] && return 0
    sleep 2
  done
  return 1
}

connect() {
  local attempt state last_code="" code deadline
  open -a GlobalProtect
  for attempt in $(seq "$CONNECT_ATTEMPTS"); do
    state="$(gp_state)"
    if [ "$state" = "connected" ]; then echo "Already connected."; return 0; fi
    [ "$state" = "disconnected" ] && gp_ui connect >/dev/null

    deadline=$((SECONDS + CONNECT_TIMEOUT_SECONDS))
    while [ "$SECONDS" -lt "$deadline" ]; do
      sleep 2
      state="$(gp_ui state 2>/dev/null || true)"
      case "$state" in
        otp)
          # A code is accepted once, so wait for the next one if it was just used.
          code="$(current_code)"
          if [ "$code" != "$last_code" ]; then
            GP_CODE="$code" gp_ui submit >/dev/null
            last_code="$code"
          fi
          ;;
        connected) break ;;
      esac
    done

    # The gateway can reuse a stale login cookie and drop the tunnel seconds later.
    sleep "$STABLE_CHECK_SECONDS"
    if wait_for_state connected 15; then echo "Connected."; return 0; fi
    echo "Connection dropped (attempt $attempt/$CONNECT_ATTEMPTS), retrying..." >&2
  done
  echo "Could not connect." >&2
  return 1
}

disconnect() {
  local state
  state="$(gp_state)"
  if [ "$state" = "disconnected" ]; then echo "Already disconnected."; return 0; fi
  gp_ui disconnect >/dev/null
  wait_for_state disconnected 20 || { echo "Still connected after clicking Disconnect." >&2; return 1; }
  echo "Disconnected."
}

setup() {
  local secret
  read -rs -p "Authenticator secret (base32, input hidden): " secret
  echo
  secret="$(echo "$secret" | tr -d ' -' | tr 'a-z' 'A-Z')"
  generate_code "$secret" >/dev/null || { echo "Not a valid base32 secret." >&2; exit 1; }
  security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$USER" -w "$secret"
  echo "Saved to Keychain item '$KEYCHAIN_SERVICE'. Compare: $(current_code)"
}

# Accepts a screenshot of either an otpauth:// enrolment QR or a Google Authenticator
# "Export accounts" QR. Decoding is local; only the chosen secret reaches the Keychain.
import_qr() {
  local image="${1:-}" filter="${2:-}" payload secret
  [ -f "$image" ] || { echo "Usage: $(basename "$0") import-qr <image> [name-or-issuer-filter]" >&2; exit 1; }
  payload="$(decode_qr "$image")" || { echo "No QR code found in $image." >&2; exit 1; }
  secret="$(printf '%s' "$payload" | QR_FILTER="$filter" extract_secret)" || exit 1
  generate_code "$secret" >/dev/null
  security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$USER" -w "$secret"
  echo "Saved to Keychain item '$KEYCHAIN_SERVICE'. Compare with your phone: $(current_code)"
  echo "Delete the QR image now: rm \"$image\""
}

decode_qr() {
  # Vision can print an unterminated warning to stdout inside VMs, so keep only the URI.
  swift - "$1" <<'SWIFT' | grep -oE 'otpauth(-migration)?://.*' | tail -n 1
import Foundation
import Vision
import ImageIO

let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
      let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { exit(1) }
let request = VNDetectBarcodesRequest()
request.symbologies = [.qr]
try VNImageRequestHandler(cgImage: image).perform([request])
guard let payload = request.results?.compactMap({ $0.payloadStringValue }).first else { exit(1) }
print(payload)
SWIFT
}

extract_secret() {
  local program
  program="$(cat <<'PY'
import base64, os, sys, urllib.parse

def varint(data, i):
    shift = value = 0
    while True:
        byte = data[i]; i += 1
        value |= (byte & 0x7F) << shift
        if not byte & 0x80:
            return value, i
        shift += 7

def fields(data):
    i = 0
    while i < len(data):
        tag, i = varint(data, i)
        if tag & 7 == 0:
            value, i = varint(data, i)
        elif tag & 7 == 2:
            length, i = varint(data, i)
            value, i = data[i:i + length], i + length
        else:
            raise ValueError("unsupported protobuf field")
        yield tag >> 3, value

uri = urllib.parse.urlparse(sys.stdin.read().strip())
query = urllib.parse.parse_qs(uri.query)
entries = []
if uri.scheme == "otpauth":
    entries.append((urllib.parse.unquote(uri.path.lstrip("/")), query["secret"][0].upper()))
elif uri.scheme == "otpauth-migration":
    payload = base64.b64decode(query["data"][0])
    for field, entry in fields(payload):
        if field != 1:
            continue
        parts = dict(fields(entry))
        label = (parts.get(3, b"").decode() + " " + parts.get(2, b"").decode()).strip()
        entries.append((label, base64.b32encode(parts[1]).decode().rstrip("=")))
else:
    sys.exit("QR code is not an authenticator QR.")

wanted = os.environ.get("QR_FILTER", "").lower()
matches = [e for e in entries if wanted in e[0].lower()]
if len(matches) != 1:
    print(f"{len(matches)} of {len(entries)} accounts match; pass a filter that matches exactly one:", file=sys.stderr)
    for label, _ in entries:
        print(f"  - {label}", file=sys.stderr)
    sys.exit(1)
print(matches[0][1])
PY
)"
  /usr/bin/python3 -c "$program"
}

current_code() {
  generate_code "$(security find-generic-password -s "$KEYCHAIN_SERVICE" -a "$USER" -w 2>/dev/null)" \
    || { echo "No secret in Keychain. Run: $(basename "$0") setup" >&2; return 1; }
}

# Secret goes through the environment, not argv, so it never shows up in `ps`.
generate_code() {
  TOTP_SECRET="$1" TOTP_NOW="${TOTP_NOW:-}" /usr/bin/python3 - <<'PY'
import base64, hashlib, hmac, os, struct, sys, time

secret = os.environ["TOTP_SECRET"]
if not secret:
    sys.exit(1)
key = base64.b32decode(secret + "=" * (-len(secret) % 8))
counter = int(os.environ["TOTP_NOW"] or time.time()) // 30
digest = hmac.new(key, struct.pack(">Q", counter), hashlib.sha1).digest()
offset = digest[-1] & 0x0F
print(f"{(struct.unpack('>I', digest[offset:offset + 4])[0] & 0x7FFFFFFF) % 1000000:06d}")
PY
}

main() {
  case "${1:-}" in
    configure) configure ;;
    setup) setup ;;
    import-qr) import_qr "${2:-}" "${3:-}" ;;
    code) current_code ;;
    set-password) set_password ;;
    install-helper) install_helper ;;
    on) vpn_on ;;
    off) vpn_off ;;
    status) vpn_status ;;
    ui-on) connect ;;
    ui-off) disconnect ;;
    ui-status) gp_state ;;
    *) usage ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
