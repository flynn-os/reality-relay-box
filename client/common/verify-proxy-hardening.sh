#!/usr/bin/env bash
#
# verify-proxy-hardening.sh — Cross-platform (macOS/Linux) Client Proxy & ADE Security Audit
# ------------------------------------------------------------------------------------------
# Performs neutral, leak-safe checks of your local client proxy hardening:
#   1. Local 127.0.0.1:10808 loopback-only listener (not bound to 0.0.0.0 / ::)
#   2. Neutral HTTP & SOCKS5H connectivity (`gstatic.com/generate_204`) + egress IP check
#   3. Node.js >=24 `NODE_USE_ENV_PROXY=1` built-in `fetch()` proxy enforcement test
#   4. Shell / launchd (macOS) / systemd environment.d (Linux) anti-leak env vars
#   5. OS System Proxy fail-closed lock (macOS `scutil` / Linux GNOME `gsettings`)
#   6. v2rayN anti-fragmentation + top-priority AI platform (Anthropic/OpenAI) routing rules
#
# Usage (avoid leaking your exit IP into shell history):
#   read -rs -p "Expected Fixed-Exit IP (optional): " EXPECTED_EXIT_IP; echo
#   EXPECTED_EXIT_IP="$EXPECTED_EXIT_IP" bash client/common/verify-proxy-hardening.sh
#

set -u

PROXY_HOST="${PROXY_HOST:-127.0.0.1}"
PROXY_PORT="${PROXY_PORT:-10808}"
PROXY_ADDR="${PROXY_HOST}:${PROXY_PORT}"
OS="$(uname -s)"
if [ "$OS" = "Darwin" ]; then
  V2RAYN_DIR="${V2RAYN_DIR:-$HOME/Library/Application Support/v2rayN}"
else
  V2RAYN_DIR="${V2RAYN_DIR:-$HOME/.local/share/v2rayN}"
fi

FAIL=0
WARN=0
ok()   { printf "PASS  %s\n" "$1"; }
warn() { printf "WARN  %s\n" "$1"; WARN=1; }
ng()   { printf "FAIL  %s\n" "$1"; FAIL=1; }

# 1. Local loopback-only listener
if [ "$OS" = "Darwin" ]; then
  LISTEN_OUT="$(lsof -nP -iTCP:"$PROXY_PORT" -sTCP:LISTEN 2>/dev/null || true)"
  echo "$LISTEN_OUT" | grep -q "${PROXY_HOST}:${PROXY_PORT}" && ok "${PROXY_ADDR} loopback listener active" || ng "${PROXY_ADDR} not listening"
  echo "$LISTEN_OUT" | grep -qE "\*:${PROXY_PORT}|\[::\]:${PROXY_PORT}" && ng "${PROXY_PORT} exposed on wildcard address" || ok "${PROXY_PORT} not exposed externally"
else
  LISTEN_OUT="$(ss -tlnH "sport = :${PROXY_PORT}" 2>/dev/null || true)"
  echo "$LISTEN_OUT" | grep -q "${PROXY_HOST}:${PROXY_PORT}" && ok "${PROXY_ADDR} loopback listener active" || ng "${PROXY_ADDR} not listening"
  echo "$LISTEN_OUT" | grep -qE "(0\.0\.0\.0|\*|\[::\]):${PROXY_PORT}" && ng "${PROXY_PORT} exposed on wildcard address" || ok "${PROXY_PORT} not exposed externally"
fi

# 2. Neutral proxy probes (never probe AI domains directly)
HTTP_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -x "http://${PROXY_ADDR}" https://www.gstatic.com/generate_204 || true)"
[ "$HTTP_CODE" = "204" ] && ok "HTTP proxy -> gstatic 204" || ng "HTTP proxy check failed (code=${HTTP_CODE})"

SOCKS_CODE="$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 -x "socks5h://${PROXY_ADDR}" https://www.gstatic.com/generate_204 || true)"
[ "$SOCKS_CODE" = "204" ] && ok "SOCKS5H proxy -> gstatic 204" || ng "SOCKS5H proxy check failed (code=${SOCKS_CODE})"

EXIT_IP="$(curl -s --max-time 8 -x "socks5h://${PROXY_ADDR}" https://ip.me | tr -d '[:space:]' || true)"
DIRECT_IP="$(curl -s --max-time 8 --noproxy '*' https://ip.me | tr -d '[:space:]' || true)"
if [ -n "$EXIT_IP" ] && [ -n "$DIRECT_IP" ] && [ "$EXIT_IP" != "$DIRECT_IP" ]; then
  ok "Proxied egress IP differs from direct ISP IP"
else
  ng "Proxied egress IP missing or matches direct IP"
fi
if [ -n "${EXPECTED_EXIT_IP:-}" ]; then
  [ "$EXIT_IP" = "$EXPECTED_EXIT_IP" ] && ok "Proxied egress IP matches EXPECTED_EXIT_IP" || ng "Proxied egress IP does not match EXPECTED_EXIT_IP"
fi

# 3. Shell & OS environment anti-leak variables
[ "${ALL_PROXY:-}" = "socks5h://${PROXY_ADDR}" ] && ok "Shell ALL_PROXY=socks5h://${PROXY_ADDR}" || ng "Shell ALL_PROXY not set to socks5h://${PROXY_ADDR}"
[ "${HTTPS_PROXY:-}" = "http://${PROXY_ADDR}" ] && ok "Shell HTTPS_PROXY=http://${PROXY_ADDR}" || ng "Shell HTTPS_PROXY not set to http://${PROXY_ADDR}"
[ "${CLAUDE_CODE_PROXY_RESOLVES_HOSTS:-}" = "1" ] && ok "Shell CLAUDE_CODE_PROXY_RESOLVES_HOSTS=1" || warn "Shell CLAUDE_CODE_PROXY_RESOLVES_HOSTS != 1"
[ "${NODE_USE_ENV_PROXY:-}" = "1" ] && ok "Shell NODE_USE_ENV_PROXY=1" || ng "Shell NODE_USE_ENV_PROXY != 1 (Node fetch bypass risk)"
[ "${DO_NOT_TRACK:-}" = "1" ] && ok "Shell DO_NOT_TRACK=1" || warn "Shell DO_NOT_TRACK != 1"

# 4. Real Node.js built-in fetch() proxy enforcement test (Node >=24)
if command -v node >/dev/null 2>&1; then
  NODE_MAJOR="$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)"
  if [ "$NODE_MAJOR" -ge 24 ] && [ -n "$EXIT_IP" ]; then
    NODE_IP="$(node -e 'fetch("https://ip.me",{headers:{"User-Agent":"curl/8.0"}}).then(r=>r.text()).then(t=>console.log(t.trim())).catch(()=>process.exit(1))' 2>/dev/null || true)"
    if [ "$NODE_IP" = "$EXIT_IP" ]; then
      ok "Node v${NODE_MAJOR} bare fetch() routes through proxy (matches exit IP)"
    else
      ng "Node v${NODE_MAJOR} bare fetch() BYPASSED proxy (got direct/unexpected IP — check NODE_USE_ENV_PROXY=1)"
    fi
  else
    warn "Node version < 24 or exit IP unavailable; skipped live Node fetch() proxy test"
  fi
fi

# 5. OS-specific GUI env & fail-closed System Proxy checks
if [ "$OS" = "Darwin" ]; then
  [ "$(launchctl getenv ALL_PROXY 2>/dev/null || true)" = "socks5h://${PROXY_ADDR}" ] \
    && [ "$(launchctl getenv HTTPS_PROXY 2>/dev/null || true)" = "http://${PROXY_ADDR}" ] \
    && [ "$(launchctl getenv CLAUDE_CODE_PROXY_RESOLVES_HOSTS 2>/dev/null || true)" = "1" ] \
    && [ "$(launchctl getenv NODE_USE_ENV_PROXY 2>/dev/null || true)" = "1" ] \
    && ok "launchctl env complete (incl. NODE_USE_ENV_PROXY=1)" \
    || ng "launchctl env incomplete (run client/macos/set-v2ray-proxy-env.sh)"

  SCUTIL_OUT="$(scutil --proxy 2>/dev/null || true)"
  echo "$SCUTIL_OUT" | grep -q 'HTTPEnable : 1' \
    && echo "$SCUTIL_OUT" | grep -q 'HTTPSEnable : 1' \
    && echo "$SCUTIL_OUT" | grep -q 'SOCKSEnable : 1' \
    && echo "$SCUTIL_OUT" | grep -q "HTTPSPort : ${PROXY_PORT}" \
    && ok "macOS System Proxy locked to ${PROXY_ADDR}" \
    || ng "macOS System Proxy not locked to ${PROXY_ADDR}"

  [ ! -e "$HOME/.local/state/v2ray-proxy-watchdog.pause" ] && ok "No watchdog pause flag" || warn "Watchdog pause flag exists"
else
  ENV_D="$HOME/.config/environment.d"
  if grep -qs 'NODE_USE_ENV_PROXY=1' "$ENV_D"/*.conf 2>/dev/null && grep -qs 'CLAUDE_CODE_PROXY_RESOLVES_HOSTS=1' "$ENV_D"/*.conf 2>/dev/null; then
    ok "systemd user environment.d includes NODE_USE_ENV_PROXY=1 & CLAUDE_CODE_PROXY_RESOLVES_HOSTS=1"
  else
    warn "systemd user environment.d missing NODE_USE_ENV_PROXY=1 or CLAUDE_CODE_PROXY_RESOLVES_HOSTS=1"
  fi
fi

# 6. v2rayN anti-fragmentation & AI top-priority routing checks
GUI_CFG="$V2RAYN_DIR/guiConfigs/guiNConfig.json"
BIN_CFG="$V2RAYN_DIR/binConfigs/config.json"
if [ -f "$GUI_CFG" ]; then
  grep -Eq '"EnableFragment": *false' "$GUI_CFG" && ok "v2rayN EnableFragment=false" || ng "v2rayN EnableFragment is not false"
fi
if [ -f "$BIN_CFG" ]; then
  grep -q 'finalmask' "$BIN_CFG" && ng "binConfigs/config.json contains finalmask" || ok "No finalmask in binConfigs/config.json"
  python3 - "$BIN_CFG" << 'PY' && ok "AI domains (Anthropic + OpenAI) pinned at routing.rules[0] -> proxy" || ng "AI domains missing from top routing rule (run client/common/harden-v2rayn-ai-rules.sh)"
import json, sys
c = json.load(open(sys.argv[1]))
rules = c.get("routing", {}).get("rules", [])
req = {"domain:anthropic.com", "domain:claude.ai", "domain:openai.com", "domain:chatgpt.com"}
top = rules[0] if rules else {}
assert top.get("outboundTag") == "proxy" and req.issubset(set(top.get("domain") or []))
PY
fi

# 7. Summary
echo "---"
if [ "$FAIL" -eq 0 ]; then
  echo "RESULT: PASS (warnings=${WARN})"
else
  echo "RESULT: FAIL (warnings=${WARN})"
fi
exit "$FAIL"
