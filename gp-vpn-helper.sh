#!/bin/bash
# Root side of `gp_vpn.sh on/off`. Installed root-owned at /usr/local/libexec/gp-vpn-helper and the
# only thing the sudoers rule allows, so it accepts nothing but a fixed action, a user name and a
# host name, each checked against a strict pattern.
# `up` reads the password and the one-time code from stdin, one per line.

set -euo pipefail

PID_FILE="/var/run/gp-vpn.pid"

find_openconnect_prefix() {
  local prefix
  for prefix in /opt/homebrew /usr/local; do
    [ -x "$prefix/bin/openconnect" ] && { echo "$prefix"; return 0; }
  done
  return 1
}

running() {
  [ -f "$PID_FILE" ] && ps -p "$(cat "$PID_FILE")" >/dev/null 2>&1
}

up() {
  local user="${1:-}" portal="${2:-}" prefix
  [[ "$user" =~ ^[A-Za-z0-9._@-]+$ ]] || { echo "Invalid user name." >&2; exit 2; }
  [[ "$portal" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { echo "Invalid portal host." >&2; exit 2; }
  running && { echo "Already running."; exit 0; }
  prefix="$(find_openconnect_prefix)" || { echo "openconnect not found. Run: brew install openconnect" >&2; exit 1; }
  exec "$prefix/bin/openconnect" --protocol=gp --usergroup=gateway --user="$user" --passwd-on-stdin \
    --os=mac-intel --csd-wrapper="$prefix/opt/openconnect/libexec/openconnect/hipreport.sh" \
    --background --pid-file="$PID_FILE" "$portal"
}

case "${1:-}" in
  up) up "${2:-}" "${3:-}" ;;
  down)
    running || { echo "Not running."; exit 0; }
    kill "$(cat "$PID_FILE")"
    ;;
  status)
    running && echo connected || echo disconnected
    ;;
  *)
    echo "Usage: $0 up <user> <portal-host> | down | status" >&2
    exit 2
    ;;
esac
