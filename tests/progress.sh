#!/bin/bash
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
# shellcheck source=../gp_vpn.sh
source "${VPN_SCRIPT:-$ROOT/gp_vpn.sh}"
export HELPER_PATH=/usr/bin/true
export GP_VPN_PORTAL=vpn.example.com
export GP_VPN_USER=alice
vpn_user() { printf '%s\n' alice; }
security() { printf '%s\n' 'test-password'; }
current_code() { printf '%s\n' '123456'; }
curl() { return 0; }
vpn_running() { [ -f "$WORK/running" ]; }
sudo() {
  printf 'POST https://vpn.example.com/login\n'
  sleep 2
  if [ "${MOCK_RESULT:-success}" = failure ]; then
    printf 'authentication failed: test-password 123456\n' >&2
    return 1
  fi
  touch "$WORK/running"
}

fail() { echo "FAIL: $1" >&2; exit 1; }

vpn_on >"$WORK/out" 2>"$WORK/err" || { cat "$WORK/err"; fail 'connection should succeed'; }
grep -q 'Gateway reachable' "$WORK/err" || fail 'gateway progress missing'
grep -q 'Authenticating with gateway' "$WORK/err" || fail 'authentication progress missing'
grep -q 'Connected.' "$WORK/out" || fail 'connection success missing'
if grep -qE 'test-password|123456' "$WORK/out" "$WORK/err"; then fail 'credentials appeared in output'; fi
rm "$WORK/running"
if MOCK_RESULT=failure vpn_on >"$WORK/out" 2>"$WORK/err"; then fail 'connection failure returned success'; fi
grep -q 'Connection or login failed' "$WORK/err" || fail 'failure explanation missing'
if grep -qE 'test-password|123456' "$WORK/out" "$WORK/err"; then fail 'credentials appeared on failure'; fi
printf 'POST https://private.example/SECRET token=123456\nauthentication failed: test-password\n' | filter_connection_output >"$WORK/filtered"
if grep -qE 'private.example|SECRET|123456|test-password' "$WORK/filtered"; then fail 'raw gateway output was retained'; fi
grep -q authentication "$WORK/filtered" || fail 'authentication label missing'
printf 'Connected to 192.0.2.1\n' >"$WORK/log"
[ "$(connection_stage "$WORK/log")" = 'Connecting to gateway' ] || fail 'connection stage incorrect'
printf 'POST https://vpn.example.com/login\n' >>"$WORK/log"
[ "$(connection_stage "$WORK/log")" = 'Authenticating with gateway' ] || fail 'authentication stage incorrect'
printf 'HIP report requested\n' >>"$WORK/log"
[ "$(connection_stage "$WORK/log")" = 'Checking device requirements' ] || fail 'device check stage incorrect'
curl() { SECONDS=$((SECONDS + 31)); return 1; }
if wait_for_portal vpn.example.com >"$WORK/out" 2>"$WORK/err"; then fail 'unreachable gateway returned success'; fi
grep -q 'Gateway unreachable' "$WORK/err" || fail 'gateway failure explanation missing'
# Status remains machine-readable outside an interactive terminal.
[ "$(vpn_status)" = disconnected ] || fail 'disconnected status incorrect'
[ "$(vpn_off)" = 'Already disconnected.' ] || fail 'already-disconnected output incorrect'
touch "$WORK/running"
[ "$(vpn_status)" = connected ] || fail 'connected status incorrect'
rm "$WORK/running"
# A missing PID file is normal after the process exits.
check_missing_pid() (
  # shellcheck source=../gp_vpn.sh
  source "${VPN_SCRIPT:-$ROOT/gp_vpn.sh}"
  export VPN_PID_FILE="$WORK/missing"
  vpn_running
)
check_missing_pid 2>"$WORK/pid-error" && fail 'missing PID reported running'
[ ! -s "$WORK/pid-error" ] || fail 'missing PID produced an error'
# Exercise the interactive path using a pseudo-terminal.
export VPN_TEST_SCRIPT="${VPN_SCRIPT:-$ROOT/gp_vpn.sh}"
TERM=xterm script -q /dev/null /bin/bash -c 'source "$VPN_TEST_SCRIPT"; PROGRESS_VISIBLE=0; PROGRESS_LAST=""; progress_update "Connecting to gateway" 1 0; progress_update "Authenticating with gateway" 2 1; progress_finish_stage' >"$WORK/terminal" 2>&1
grep -q 'Connecting to gateway (observed)' "$WORK/terminal" || fail 'previous interactive stage not retained'
grep -q 'Authenticating with gateway (observed)' "$WORK/terminal" || fail 'final interactive stage not retained'
# Slow mocked operations demonstrate animation without requiring a real VPN.
export VPN_TEST_WORK="$WORK"
TERM=xterm script -q /dev/null /bin/bash -c '
  source "$VPN_TEST_SCRIPT"
  HELPER_PATH=/usr/bin/true
  vpn_portal() { printf "%s\n" vpn.example.com; }
  vpn_user() { printf "%s\n" alice; }
  vpn_running() { [ -f "$VPN_TEST_WORK/tty-running" ]; }
  security() { sleep 1; printf "%s\n" test-password; }
  current_code() { sleep 1; printf "%s\n" 123456; }
  curl() { sleep 1; return 0; }
  sudo() {
    if [ "$3" = down ]; then sleep 1; rm -f "$VPN_TEST_WORK/tty-running"; return; fi
    printf "authentication\n"; sleep 1; touch "$VPN_TEST_WORK/tty-running"
  }
  vpn_on
  vpn_off
  vpn_running() { sleep 1; return 1; }
  vpn_status
' >"$WORK/animated" 2>&1 || fail 'interactive VPN simulation failed'
for stage in 'Reading VPN credentials' 'Preparing verification code' 'Checking gateway availability' 'Disconnecting VPN' 'Checking VPN status'; do
  grep -q "$stage" "$WORK/animated" || fail "interactive stage missing: $stage"
done
grep -q '⠙' "$WORK/animated" || fail 'spinner did not advance'
if grep -qE 'test-password|123456' "$WORK/animated"; then fail 'credentials appeared in interactive output'; fi
help_text="$(usage)"
for section in 'DAILY USE' 'FIRST-TIME SETUP' 'MAINTENANCE' 'GLOBALPROTECT APP FALLBACK'; do
  grep -q "$section" <<<"$help_text" || fail "help section missing: $section"
done
qr_help="$(usage qr)"
grep -q 'Export' <<<"$qr_help" || fail 'QR export instructions missing'
grep -q 'import-qr' <<<"$qr_help" || fail 'QR import example missing'
grep -q 'reusable authenticator secret' <<<"$qr_help" || fail 'QR sensitivity missing'
storage_help="$(usage storage)"
grep -q "$PASSWORD_SERVICE" <<<"$storage_help" || fail 'password storage item missing'
grep -q "$KEYCHAIN_SERVICE" <<<"$storage_help" || fail 'authenticator storage item missing'
grep -q "$HELPER_PATH" <<<"$storage_help" || fail 'helper location missing'
grep -q 'processes may be able to see' <<<"$storage_help" || fail 'credential exposure limitation missing'
usage invalid >/dev/null 2>&1 && fail 'unknown help topic accepted'
[ "$(show_code 2>/dev/null)" = 123456 ] || fail 'code output changed'
ui_test_command() { printf '%s\n' 'app result'; }
[ "$(run_ui_command ui_test_command 2>/dev/null)" = 'app result' ] || fail 'app command output changed'
echo 'Progress checks passed.'
