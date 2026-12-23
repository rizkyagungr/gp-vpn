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
  local topic="${1:-}" heading='' reset=''
  if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && [ -z "${NO_COLOR:-}" ]; then
    heading="$(printf '\033[1;36m')"; reset="$(printf '\033[0m')"
  fi
  case "$topic" in
    ''|overview)
      printf '%sVPN HELPER%s  ·  ./gp_vpn.sh help [setup|qr|storage]\n\n' "$heading" "$reset"
      printf '%s☀️  DAILY USE%s\n' "$heading" "$reset"
      cat <<'HELP'
  ./gp_vpn.sh on       Read credentials from Keychain, generate a code locally,
                   and connect to your gateway using OpenConnect.
  ./gp_vpn.sh off      Stop the OpenConnect tunnel.
  ./gp_vpn.sh status   Check the tunnel process (does not test network traffic).
HELP
      printf '\n%s🚀 FIRST-TIME SETUP%s\n' "$heading" "$reset"
      cat <<'HELP'
  1. Install the VPN client:     brew install openconnect
  2. Set gateway and username:     ./gp_vpn.sh configure
  3. Add an authenticator secret: ./gp_vpn.sh import-qr ~/Downloads/vpn-qr.png
     Or enter the base32 secret:  ./gp_vpn.sh setup
  4. Save your VPN password:      ./gp_vpn.sh set-password
  5. Install the tunnel helper:   ./gp_vpn.sh install-helper
  6. Check the code, then connect: ./gp_vpn.sh code  →  ./gp_vpn.sh on

  Need a QR image? See ./gp_vpn.sh help qr for safe ways to get one.
  Detailed setup and storage: ./gp_vpn.sh help setup  |  ./gp_vpn.sh help storage
HELP
      printf '\n%s🔧 MAINTENANCE%s\n' "$heading" "$reset"
      cat <<'HELP'
  ./gp_vpn.sh set-password     Update the Keychain password after it changes.
  ./gp_vpn.sh import-qr <img>  Replace the authenticator secret after re-enrolment.
  ./gp_vpn.sh code             Print a current code to compare with your phone.
                           Keep it private; it appears in your terminal.
  ./gp_vpn.sh install-helper   Reinstall the helper after its script changes.

HELP
      printf '%s🪟 GLOBALPROTECT APP FALLBACK%s\n' "$heading" "$reset"
      cat <<'HELP'
  ./gp_vpn.sh ui-on | ui-off | ui-status  Control the GlobalProtect app instead.
  Requires Accessibility permission; don't use both VPN clients at once.
HELP
      ;;
    setup)
      printf '%s🚀 SETUP GUIDE%s\n' "$heading" "$reset"
      cat <<'HELP'
  Requirements: macOS, Homebrew, Python 3, OpenConnect, a compatible VPN
  gateway and a password + authenticator (TOTP) login. SSO-only is unsupported.

  1. brew install openconnect
  2. Set gateway and username:     ./gp_vpn.sh configure
  3. Add an authenticator secret: ./gp_vpn.sh import-qr ~/Downloads/vpn-qr.png
     Or enter the base32 secret:  ./gp_vpn.sh setup
  4. Save your VPN password:      ./gp_vpn.sh set-password
  5. Install the tunnel helper:   ./gp_vpn.sh install-helper
  6. Check the code, then connect: ./gp_vpn.sh code  →  ./gp_vpn.sh on

  import-qr decodes the image locally using Apple Vision; setup accepts a
  base32 secret instead. Both store the authenticator secret in Keychain.
  set-password asks twice and stores the password in Keychain.
  install-helper needs your Mac admin password; it installs a root helper and
  a passwordless sudo rule for that helper. See ./gp_vpn.sh help storage.
  code prints a live code; compare it with your phone and keep it private.

  QR instructions: ./gp_vpn.sh help qr
HELP
      ;;
    qr)
      printf '%s📷 GET AN AUTHENTICATOR QR%s\n' "$heading" "$reset"
      cat <<'HELP'
  The QR contains the reusable authenticator secret, not a one-time code.
  Treat it like a password. Use an approved method under your VPN policy.

  Option A — enrolment:
    1. Sign in to your VPN provider's approved MFA enrolment page.
    2. When it displays the authenticator QR, save a screenshot on this Mac.
       If you can't show it again, ask your administrator about re-enrolment.

  Option B — an existing Google Authenticator account, if export is allowed:
    1. On your phone, open Google Authenticator and choose Transfer/Export
       accounts. Select the VPN account and show the export QR.
    2. Obtain an image on this Mac using an approved secure transfer method.
       If export shows several QR codes, save the one with the VPN account.

  Import locally (example image path; use your actual path):
    ./gp_vpn.sh import-qr ~/Downloads/vpn-qr.png
  If an export contains multiple accounts, add a name or issuer filter:
    ./gp_vpn.sh import-qr ~/Downloads/vpn-qr.png Work
  Check the current code with ./gp_vpn.sh code, then securely delete the QR image
  and any copies or synced backups according to your organization's policy.
  Do not paste a QR, its secret, or a live code into chat or a public repo.
HELP
      ;;
    storage)
      printf '%s🔐 STORAGE AND DATA FLOW%s\n' "$heading" "$reset"
      cat <<HELP
  Password:             macOS Keychain item $PASSWORD_SERVICE
  Authenticator secret: macOS Keychain item $KEYCHAIN_SERVICE
  Tunnel helper:        $HELPER_PATH
  Passwordless rule:    $SUDOERS_PATH
  Tunnel PID:           $VPN_PID_FILE
  Gateway and username: supplied by configure and saved in ~/.config/gp-vpn/config.

  on reads both Keychain items, generates a time-based code locally and sends
  the password and code through the helper to the configured VPN gateway.
  QR images are read locally and remain on disk until you delete them.
  Temporary progress files contain fixed stage labels, not raw gateway logs.
  status checks the PID only; verify access to a VPN-only site separately.

  Storing the password and authenticator secret on one Mac weakens the
  separation between factors if that Mac is compromised.

  Security: the helper runs OpenConnect as root through a passwordless sudo
  rule. A user who can modify OpenConnect could abuse this privilege. Keychain
  commands currently pass the secret as an argument when saving; other local
  processes may be able to see it briefly. Use only on a trusted Mac.
HELP
      ;;
    *) printf 'Unknown help topic: %s\nUse: ./gp_vpn.sh help [setup|qr|storage]\n' "$topic" >&2; return 1 ;;
  esac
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
set_password() (
  local SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST=''
  trap stop_spinner EXIT
  local password confirmation
  read -rs -p "New VPN password (input hidden): " password
  echo
  read -rs -p "Repeat it: " confirmation
  echo
  [ -n "$password" ] || { echo "Empty password." >&2; exit 1; }
  [ "$password" = "$confirmation" ] || { echo "Passwords do not match; nothing saved." >&2; exit 1; }
  start_spinner 'Saving credentials'
  if ! security add-generic-password -U -s "$PASSWORD_SERVICE" -a "$USER" -w "$password"; then
    stop_spinner; result_message failure 'Could not save the VPN password.' >&2; return 1
  fi
  stop_spinner
  result_message success 'VPN password saved.'
  echo "If you also use the GlobalProtect app (ui-on), update its saved password there too."
)

install_helper() (
  local SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST=''
  trap stop_spinner EXIT
  local rule
  rule="$(mktemp)"
  echo "$USER ALL=(root) NOPASSWD: $HELPER_PATH" >"$rule"
  echo "  Admin access is needed to install the tunnel helper." >&2
  sudo visudo -cf "$rule" >/dev/null
  start_spinner 'Installing VPN helper'
  sudo install -d -o root -g wheel -m 755 "$(dirname "$HELPER_PATH")"
  sudo install -o root -g wheel -m 755 "$SCRIPT_DIR/gp-vpn-helper.sh" "$HELPER_PATH"
  sudo install -o root -g wheel -m 440 "$rule" "$SUDOERS_PATH"
  rm -f "$rule"
  stop_spinner
  result_message success "VPN helper installed."
)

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
  local pid
  pid="$(cat "$VPN_PID_FILE" 2>/dev/null)" || return 1
  [[ "$pid" =~ ^[0-9]+$ ]] && ps -p "$pid" >/dev/null 2>&1
}

# Only display known messages; the OpenConnect log can contain sensitive data.
connection_stage() {
  local log="$1"
  if grep -qiE 'connected .* as |established.*(DTLS|ESP)|ESP session established' "$log"; then
    echo 'Establishing secure tunnel'
  elif grep -qiE 'HIP report|host integrity|csd-wrapper' "$log"; then
    echo 'Checking device requirements'
  elif grep -qiE 'POST https|GET https|password|authentication|verification code|challenge' "$log"; then
    echo 'Authenticating with gateway'
  elif grep -qiE 'connected to |SSL negotiation|SSL connection|attempting to connect' "$log"; then
    echo 'Connecting to gateway'
  else
    echo 'Waiting for gateway response'
  fi
}

# Reduce gateway output to fixed labels without writing raw messages to disk.
filter_connection_output() {
  local line
  shopt -s nocasematch
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *fail*|*invalid*|*incorrect*|*expired*|*denied*|*locked*) printf 'failed\n' ;;
      *'connected '*' as '*|*'established'*DTLS*|*'established'*ESP*|*'ESP session established'*) printf 'ESP session established\n' ;;
      *'HIP report'*|*'host integrity'*|*csd-wrapper*) printf 'HIP report\n' ;;
      *'POST https'*|*'GET https'*|*password*|*authentication*|*'verification code'*|*challenge*) printf 'authentication\n' ;;
      *'connected to '*|*'SSL negotiation'*|*'SSL connection'*|*'attempting to connect'*) printf 'connected to gateway\n' ;;
    esac
  done
}

progress_update() {
  local message="$1" elapsed="$2" tick="$3" frame icon color detail
  case "$message" in
    'Saving credentials') icon='🔒'; color=35; detail='Updating Keychain' ;;
    'Installing VPN helper') icon='🛠️'; color=33; detail='Installing tunnel permissions' ;;
    'Reading authenticator QR') icon='📷'; color=35; detail='Decoding the image locally' ;;
    'Preparing authenticator code') icon='🔑'; color=35; detail='Reading the secret from Keychain' ;;
    'Working with GlobalProtect') icon='🪟'; color=34; detail='Waiting for the app' ;;
    'Reading VPN credentials') icon='🔑'; color=35; detail='Waiting for Keychain' ;;
    'Preparing verification code') icon='🔐'; color=35; detail='Preparing authentication' ;;
    'Checking VPN status') icon='🔎'; color=36; detail='Checking the VPN process' ;;
    'Disconnecting VPN') icon='🔌'; color=33; detail='Waiting for the VPN process to stop' ;;
    'Checking gateway availability') icon='🌐'; color=36; detail='Checking network reachability' ;;
    'Connecting to gateway') icon='🔌'; color=34; detail='Opening a connection' ;;
    'Authenticating with gateway') icon='🔐'; color=35; detail='Waiting for authentication response' ;;
    'Checking device requirements') icon='🛡️'; color=33; detail='Completing device checks' ;;
    'Establishing secure tunnel') icon='🚇'; color=32; detail='Setting up the tunnel' ;;
    *) icon='⏳'; color=36; detail='Waiting for a gateway response' ;;
  esac
  if [ -t 2 ] && [ "${TERM:-dumb}" != dumb ]; then
    if [ "${PROGRESS_VISIBLE:-0}" = 1 ] && [ "$message" != "${PROGRESS_LAST:-}" ]; then
      progress_finish_stage
    fi
    case $((tick % 4)) in
      0) frame='⠋' ;; 1) frame='⠙' ;; 2) frame='⠹' ;; 3) frame='⠸' ;;
    esac
    if [ -z "${NO_COLOR:-}" ]; then
      printf '\r\033[2K  \033[%sm%s %s  %s\033[0m  ·  %s  ·  %ss' "$color" "$icon" "$frame" "$message" "$detail" "$elapsed" >&2
    else
      printf '\r\033[2K  %s %s  %s  ·  %s  ·  %ss' "$icon" "$frame" "$message" "$detail" "$elapsed" >&2
    fi
    PROGRESS_VISIBLE=1
  elif [ "$tick" -eq 0 ] || [ $((tick % 20)) -eq 0 ] || [ "$message" != "${PROGRESS_LAST:-}" ]; then
    printf '  %s — %s (%ss)\n' "$message" "$detail" "$elapsed" >&2
  fi
  PROGRESS_LAST="$message"
}

progress_clear() {
  if [ "${PROGRESS_VISIBLE:-0}" = 1 ]; then
    printf '\r\033[2K' >&2
    PROGRESS_VISIBLE=0
  fi
}

# The spinner writes only fixed labels, never the command output.
start_spinner() {
  local message="$1" start=$SECONDS
  SPINNER_PID=''
  progress_update "$message" 0 0
  if [ -t 2 ] && [ "${TERM:-dumb}" != dumb ]; then
    (
      local tick=1
      while :; do
        sleep 0.25
        progress_update "$message" "$((SECONDS - start))" "$tick"
        tick=$((tick + 1))
      done
    ) >/dev/null &
    SPINNER_PID=$!
  fi
}

stop_spinner() {
  if [ -n "${SPINNER_PID:-}" ]; then
    kill "$SPINNER_PID" 2>/dev/null || true
    wait "$SPINNER_PID" 2>/dev/null || true
    SPINNER_PID=''
  fi
  progress_clear
}

# A stage transition means it was observed, not necessarily completed successfully.
progress_finish_stage() {
  if [ "${PROGRESS_VISIBLE:-0}" = 1 ]; then
    progress_clear
    printf '  · %s (observed)\n' "$PROGRESS_LAST" >&2
  fi
}

result_message() {
  local kind="$1" message="$2" color icon
  if [ "$kind" = success ]; then color=32; icon='✅'; else color=31; icon='❌'; fi
  if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then
    if [ -z "${NO_COLOR:-}" ]; then
      printf '  \033[%sm%s %s\033[0m\n' "$color" "$icon" "$message"
    else
      printf '  %s %s\n' "$icon" "$message"
    fi
  else
    printf '%s\n' "$message"
  fi
}

# The foreground process owns the temporary log and the helper's lifetime.
connection_cleanup() {
  local status=$?
  trap - EXIT INT TERM
  stop_spinner
  if [ -n "${CONNECTION_PID:-}" ] && kill -0 "$CONNECTION_PID" 2>/dev/null; then
    kill "$CONNECTION_PID" 2>/dev/null || true
    wait "$CONNECTION_PID" 2>/dev/null || true
  fi
  if [ -n "${FILTER_PID:-}" ]; then
    kill "$FILTER_PID" 2>/dev/null || true
    wait "$FILTER_PID" 2>/dev/null || true
  fi
  progress_clear
  [ -z "${CONNECTION_DIR:-}" ] || rm -rf "$CONNECTION_DIR"
  exit "$status"
}

wait_for_portal() {
  local portal="$1" started=$SECONDS deadline=$((SECONDS + 30))
  start_spinner 'Checking gateway availability'
  while ! curl -s -m 3 -o /dev/null "https://$portal/global-protect/prelogin.esp"; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      stop_spinner
      result_message failure 'Gateway unreachable after 30 seconds. Check your network and try again.' >&2
      return 1
    fi
    sleep 1
  done
  stop_spinner
  printf '  Gateway reachable (%ss)\n' "$((SECONDS - started))" >&2
}

vpn_on() (
  local password code portal user started tick=0 helper_status=0
  local CONNECTION_LOG='' CONNECTION_DIR='' CONNECTION_PID='' FILTER_PID='' SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST=''
  trap connection_cleanup EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM
  [ -x "$HELPER_PATH" ] || { echo "Run first: $(basename "$0") install-helper" >&2; return 1; }
  vpn_running && { echo 'Already connected.'; return 0; }
  start_spinner 'Reading VPN credentials'
  if ! password="$(security find-generic-password -s "$PASSWORD_SERVICE" -a "$USER" -w 2>/dev/null)"; then
    stop_spinner
    result_message failure "No password in Keychain. Run: $(basename "$0") set-password" >&2
    return 1
  fi
  stop_spinner
  echo '  Credentials retrieved from Keychain.' >&2
  portal="$(vpn_portal)" && user="$(vpn_user)" || return 1
  wait_for_portal "$portal" || return 1
  start_spinner 'Preparing verification code'
  if ! code="$(current_code)"; then
    stop_spinner
    result_message failure 'Could not prepare verification code.' >&2
    return 1
  fi
  stop_spinner
  echo '  Verification code ready.' >&2
  CONNECTION_DIR="$(mktemp -d)" || return 1
  CONNECTION_LOG="$CONNECTION_DIR/stages"
  : >"$CONNECTION_LOG"
  mkfifo "$CONNECTION_DIR/output" || return 1
  filter_connection_output <"$CONNECTION_DIR/output" >>"$CONNECTION_LOG" &
  FILTER_PID=$!
  started=$SECONDS
  # The daemon inherits the log descriptor, so a pipe for output would not close.
  # shellcheck disable=SC2024
  printf '%s\n%s\n' "$password" "$code" | sudo -n "$HELPER_PATH" up "$user" "$portal" >"$CONNECTION_DIR/output" 2>&1 &
  CONNECTION_PID=$!
  unset password code
  while kill -0 "$CONNECTION_PID" 2>/dev/null; do
    progress_update "$(connection_stage "$CONNECTION_LOG")" "$((SECONDS - started))" "$tick"
    sleep 0.25
    tick=$((tick + 1))
  done
  wait "$CONNECTION_PID" || helper_status=$?
  CONNECTION_PID=''
  # Allow the filter to process buffered output before checking the result.
  sleep 0.1
  progress_finish_stage
  if [ "$helper_status" -eq 0 ] && vpn_running; then
    # Keep draining output while the detached VPN process has the pipe open.
    FILTER_PID=''
    result_message success "Connected. (Gateway process running; $((SECONDS - started))s)"
  else
    if grep -qiE 'fail|invalid|incorrect|expired|denied|locked' "$CONNECTION_LOG"; then
      result_message failure "Connection or login failed. If your password changed, run: $(basename "$0") set-password" >&2
    else
      result_message failure 'Could not connect. Check network access and the VPN configuration.' >&2
    fi
    return 1
  fi
)

vpn_off() (
  local SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST='' deadline
  trap stop_spinner EXIT
  start_spinner 'Checking VPN status'
  if ! vpn_running; then
    stop_spinner
    result_message success 'Already disconnected.'
    return 0
  fi
  stop_spinner
  start_spinner 'Disconnecting VPN'
  if ! sudo -n "$HELPER_PATH" down >/dev/null; then
    stop_spinner
    result_message failure 'Could not disconnect the VPN.' >&2
    return 1
  fi
  deadline=$((SECONDS + 15))
  while vpn_running; do
    if [ "$SECONDS" -ge "$deadline" ]; then
      stop_spinner
      result_message failure 'VPN process did not stop.' >&2
      return 1
    fi
    sleep 0.25
  done
  stop_spinner
  result_message success 'Disconnected.'
)

vpn_status() (
  local SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST=''
  trap stop_spinner EXIT
  start_spinner 'Checking VPN status'
  if vpn_running; then
    stop_spinner
    if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then
      result_message success 'VPN connected (process running).'
    else
      echo connected
    fi
  else
    stop_spinner
    if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then
      result_message failure 'VPN disconnected.'
    else
      echo disconnected
    fi
  fi
)

run_ui_command() (
  local SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST='' output status=0
  trap stop_spinner EXIT
  start_spinner 'Working with GlobalProtect'
  output="$("$@")" || status=$?
  stop_spinner
  [ -z "$output" ] || printf '%s\n' "$output"
  return "$status"
)

show_code() (
  local SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST='' code
  trap stop_spinner EXIT
  start_spinner 'Preparing authenticator code'
  if ! code="$(current_code)"; then stop_spinner; return 1; fi
  stop_spinner
  printf '%s\n' "$code"
)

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

setup() (
  local SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST=''
  trap stop_spinner EXIT
  local secret
  read -rs -p "Authenticator secret (base32, input hidden): " secret
  echo
  secret="$(echo "$secret" | tr -d ' -' | tr 'a-z' 'A-Z')"
  generate_code "$secret" >/dev/null || { echo "Not a valid base32 secret." >&2; exit 1; }
  start_spinner 'Saving credentials'
  if ! security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$USER" -w "$secret"; then
    stop_spinner; result_message failure 'Could not save the authenticator secret.' >&2; return 1
  fi
  stop_spinner
  echo "Authenticator saved. Run code to compare with your phone."
)

# Accepts a screenshot of either an otpauth:// enrolment QR or a Google Authenticator
# "Export accounts" QR. Decoding is local; only the chosen secret reaches the Keychain.
import_qr() (
  local image="${1:-}" filter="${2:-}" payload secret
  local SPINNER_PID='' PROGRESS_VISIBLE=0 PROGRESS_LAST=''
  trap stop_spinner EXIT
  [ -f "$image" ] || { echo "Usage: $(basename "$0") import-qr <image> [name-or-issuer-filter]" >&2; exit 1; }
  start_spinner 'Reading authenticator QR'
  if ! payload="$(decode_qr "$image")"; then
    stop_spinner
    result_message failure 'Could not decode the authenticator QR image.' >&2
    return 1
  fi
  stop_spinner
  secret="$(printf '%s' "$payload" | QR_FILTER="$filter" extract_secret)" || exit 1
  generate_code "$secret" >/dev/null
  start_spinner 'Saving credentials'
  if ! security add-generic-password -U -s "$KEYCHAIN_SERVICE" -a "$USER" -w "$secret"; then
    stop_spinner; result_message failure 'Could not save the authenticator secret.' >&2; return 1
  fi
  stop_spinner
  echo "Authenticator saved. Run code to compare with your phone."
  echo "Delete the QR image now: rm \"$image\""
)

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
    code) show_code ;;
    set-password) set_password ;;
    install-helper) install_helper ;;
    on) vpn_on ;;
    off) vpn_off ;;
    status) vpn_status ;;
    ui-on) run_ui_command connect ;;
    ui-off) run_ui_command disconnect ;;
    ui-status) run_ui_command gp_state ;;
    help|-h|--help) usage "${2:-}" ;;
    *) usage; exit 1 ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
