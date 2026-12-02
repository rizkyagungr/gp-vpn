#!/bin/bash
# Offline checks: no VPN, Keychain, sudo or network needed. Run: tests/run.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
FAILED=0

pass() { echo "  ok    $1"; }
fail() { echo "  FAIL  $1"; FAILED=$((FAILED + 1)); }

expect_equal() {
  [ "$2" = "$3" ] && pass "$1" || fail "$1 (expected '$3', got '$2')"
}

# shellcheck source=../gp_vpn.sh
source "$ROOT/gp_vpn.sh"

echo "Syntax"
bash -n "$ROOT/gp_vpn.sh" && pass "gp_vpn.sh parses" || fail "gp_vpn.sh parses"
bash -n "$ROOT/gp-vpn-helper.sh" && pass "gp-vpn-helper.sh parses" || fail "gp-vpn-helper.sh parses"

echo "TOTP against RFC 6238 test vectors (SHA-1, secret '12345678901234567890')"
RFC_SECRET="GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
check_code() {
  expect_equal "t=$1 -> $2" "$(TOTP_NOW="$1" generate_code "$RFC_SECRET")" "$2"
}
check_code 59 287082
check_code 1111111109 081804
check_code 1111111111 050471
check_code 1234567890 005924
check_code 2000000000 279037
check_code 20000000000 353130

echo "Secret extraction (otpauth:// and Google Authenticator export)"
expect_equal "otpauth URI" \
  "$(printf 'otpauth://totp/Work:me?secret=abcdefghijklmnop&issuer=Work' | QR_FILTER=work extract_secret)" \
  "ABCDEFGHIJKLMNOP"
MIGRATION_URI="$(/usr/bin/python3 - <<'PY'
import base64, urllib.parse

def varint(n):
    out = b""
    while True:
        byte = n & 0x7F
        n >>= 7
        out += bytes([byte | (0x80 if n else 0)])
        if not n:
            return out

def field(number, data):
    return varint(number << 3 | 2) + varint(len(data)) + data

def account(name, issuer, raw_secret):
    return field(1, field(1, raw_secret) + field(2, name) + field(3, issuer))

payload = account(b"me", b"Work", b"12345678901234567890") + account(b"me", b"Other", b"abcdefghij")
print("otpauth-migration://offline?data=" + urllib.parse.quote(base64.b64encode(payload).decode()))
PY
)"
expect_equal "authenticator export, filtered to one account" \
  "$(printf '%s' "$MIGRATION_URI" | QR_FILTER=work extract_secret)" "$RFC_SECRET"
printf '%s' "$MIGRATION_URI" | QR_FILTER="" extract_secret >/dev/null 2>&1 \
  && fail "ambiguous filter is rejected" || pass "ambiguous filter is rejected"

echo "QR image round trip (Apple Vision)"
cat >"$WORK/make_qr.swift" <<'SWIFT'
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers

let text = CommandLine.arguments[1]
let filter = CIFilter(name: "CIQRCodeGenerator")!
filter.setValue(Data(text.utf8), forKey: "inputMessage")
let scaled = filter.outputImage!.transformed(by: CGAffineTransform(scaleX: 12, y: 12))
let image = CIContext().createCGImage(scaled, from: scaled.extent)!
let destination = CGImageDestinationCreateWithURL(
  URL(fileURLWithPath: CommandLine.arguments[2]) as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(destination, image, nil)
CGImageDestinationFinalize(destination)
SWIFT
URI="otpauth://totp/Work:me?secret=GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ&issuer=Work"
if swift "$WORK/make_qr.swift" "$URI" "$WORK/qr.png" 2>/dev/null; then
  expect_equal "QR image decodes to the original URI" "$(decode_qr "$WORK/qr.png")" "$URI"
else
  fail "could not generate a QR image (needs macOS with Swift)"
fi

echo "Configuration"
export GP_VPN_CONFIG="$WORK/config"
unset GP_VPN_PORTAL GP_VPN_USER
printf 'vpn.example.com\nalice\n' | configure >/dev/null
expect_equal "portal is saved" "$(vpn_portal)" "vpn.example.com"
expect_equal "user is saved" "$(vpn_user)" "alice"
expect_equal "environment overrides the file" "$(GP_VPN_PORTAL=other.example.com vpn_portal)" "other.example.com"
printf 'bad host;rm\nalice\n' | configure >/dev/null 2>&1 && fail "invalid host is rejected" || pass "invalid host is rejected"
# Contents of the file must never be executed.
printf 'portal=vpn.example.com$(touch %s/pwned)\n' "$WORK" >"$GP_VPN_CONFIG"
vpn_portal >/dev/null
[ ! -e "$WORK/pwned" ] && pass "config file is data, not code" || fail "config file is data, not code"

echo "Root helper input validation (never reaches openconnect)"
helper_exit() { "$ROOT/gp-vpn-helper.sh" "$@" >/dev/null 2>&1; echo $?; }
expect_equal "no arguments" "$(helper_exit)" 2
expect_equal "unknown action" "$(helper_exit shell)" 2
expect_equal "user with shell characters" "$(helper_exit up 'a;b' vpn.example.com)" 2
expect_equal "portal with shell characters" "$(helper_exit up alice 'vpn.example.com;id')" 2
expect_equal "portal with spaces" "$(helper_exit up alice 'a b')" 2
expect_equal "portal that looks like an option" "$(helper_exit up alice '--help')" 2

echo
if [ "$FAILED" -eq 0 ]; then
  echo "All checks passed."
else
  echo "$FAILED check(s) failed."
  exit 1
fi
