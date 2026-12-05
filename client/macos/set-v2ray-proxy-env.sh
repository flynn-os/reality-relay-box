#!/bin/zsh
#
# set-v2ray-proxy-env.sh — Persist proxy & anti-leak env vars into macOS launchd
# ------------------------------------------------------------------------------
# Exports v2rayN/Xray local proxy variables into the macOS Aqua user launchd
# domain (`launchctl setenv`) so GUI/Dock-launched apps (Electron ADEs, IDEs,
# terminals, background daemons) inherit the exact same proxy environment as
# interactive shells.
#
# Key anti-leak additions:
#   - ALL_PROXY=socks5h://...             Forces remote DNS resolution (never socks5://)
#   - CLAUDE_CODE_PROXY_RESOLVES_HOSTS=1  Prevents local DNS leaks from Claude Code
#   - NODE_USE_ENV_PROXY=1                Makes Node >=24 built-in fetch()/undici &
#                                         http/https honor HTTP(S)_PROXY instead of
#                                         silently connecting direct from domestic IP
#   - DO_NOT_TRACK=1                      Standard opt-out for CLI/ADE telemetry
#
# Usage:
#   zsh client/macos/set-v2ray-proxy-env.sh
#   EXTRA_NO_PROXY="internal.example.com" zsh client/macos/set-v2ray-proxy-env.sh
#
# Persistence:
#   Run on login via a user LaunchAgent (`RunAtLoad: true`, `LimitLoadToSessionType: Aqua`),
#   because `launchctl setenv` does not survive reboots by itself.
#

set -eu

PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-10808}"
PROXY_HTTP="http://${PROXY_HOST}:${PROXY_PORT}"
PROXY_ALL="socks5h://${PROXY_HOST}:${PROXY_PORT}"

DEFAULT_NO_PROXY="localhost,127.0.0.1,::1,192.168.0.0/16,10.0.0.0/8,172.16.0.0/12,100.64.0.0/10,*.local,*.ts.net"
if [[ -n "${EXTRA_NO_PROXY:-}" ]]; then
  NO_PROXY_LIST="${DEFAULT_NO_PROXY},${EXTRA_NO_PROXY}"
else
  NO_PROXY_LIST="${DEFAULT_NO_PROXY}"
fi

launchctl setenv HTTP_PROXY  "$PROXY_HTTP"
launchctl setenv HTTPS_PROXY "$PROXY_HTTP"
launchctl setenv ALL_PROXY   "$PROXY_ALL"
launchctl setenv http_proxy  "$PROXY_HTTP"
launchctl setenv https_proxy "$PROXY_HTTP"
launchctl setenv all_proxy   "$PROXY_ALL"
launchctl setenv NO_PROXY    "$NO_PROXY_LIST"
launchctl setenv no_proxy    "$NO_PROXY_LIST"

launchctl setenv CLAUDE_CODE_PROXY_RESOLVES_HOSTS "1"
launchctl setenv NODE_USE_ENV_PROXY "1"
launchctl setenv DO_NOT_TRACK "1"
