#!/bin/zsh
#
# pf-anti-leak.sh — macOS PF Anchor Fail-Closed Guard for Anthropic Dedicated CIDRs
# ---------------------------------------------------------------------------------
# Installs a dedicated macOS `pf` anchor (`reality-relay-anti-leak`) blocking direct
# local egress to Anthropic's official dedicated ARIN AS399358 inbound IP ranges:
#   - IPv4: 160.79.104.0/23, 153.61.224.0/22
#   - IPv6: 2607:6bc0::/48
#   (Reference: https://platform.claude.com/docs/en/api/ip-addresses.md)
#
# Why this has ZERO collateral damage and works alongside v2rayN/xray:
#   - 160.79.104.0/23 and 153.61.224.0/22 are dedicated exclusively to Anthropic, PBC
#     (AS399358), NOT shared Cloudflare/Google Anycast ranges.
#   - Proxied traffic travels over 127.0.0.1:10808 -> Entry Relay VPS IP:443, so local
#     `xray` never connects directly to Anthropic's CIDRs. Any direct packet matching
#     these CIDRs is a proxy bypass and fails closed immediately (`block return`).
#   - Uses reference-counted `pfctl -E` / `-X` tokens so existing macOS `com.apple/*`
#     anchors are preserved untouched.
#
# Usage:
#   sudo zsh client/macos/pf-anti-leak.sh apply
#   sudo zsh client/macos/pf-anti-leak.sh status
#   sudo zsh client/macos/pf-anti-leak.sh remove
#   zsh client/macos/pf-anti-leak.sh --dry-run
#

set -euo pipefail

ANCHOR_NAME="reality-relay-anti-leak"
ANCHOR_FILE="/etc/pf.anchors/${ANCHOR_NAME}"
PF_CONF="/etc/pf.conf"
TOKEN_FILE="/var/run/${ANCHOR_NAME}.pf-token"

ANCHOR_CONTENT=$(cat <<'EOF'
# Managed by reality-relay-box (client/macos/pf-anti-leak.sh)
# Fail-closed guard blocking direct domestic egress to Anthropic AS399358 CIDRs.
table <anthropic_dedicated_v4> const { 160.79.104.0/23, 153.61.224.0/22 }
table <anthropic_dedicated_v6> const { 2607:6bc0::/48 }
block return out quick inet to <anthropic_dedicated_v4>
block return out quick inet6 to <anthropic_dedicated_v6>
EOF
)

usage() {
  echo "Usage: sudo zsh $0 {apply | status | remove} | zsh $0 --dry-run"
}

CMD="${1:-}"
case "$CMD" in
  --dry-run)
    echo "# Planned macOS PF anchor (${ANCHOR_FILE}):"
    echo "$ANCHOR_CONTENT"
    echo ""
    echo "# Syntax check via pfctl -nf:"
    printf '%s\n' "$ANCHOR_CONTENT" | pfctl -nf -
    echo "[+] PF syntax OK"
    exit 0
    ;;
  apply)
    [[ "$(id -u)" -eq 0 ]] || { echo "[x] Must run as root (use sudo)." >&2; exit 1; }
    printf '%s\n' "$ANCHOR_CONTENT" | pfctl -nf -
    mkdir -p /etc/pf.anchors
    printf '%s\n' "$ANCHOR_CONTENT" > "$ANCHOR_FILE"
    chmod 644 "$ANCHOR_FILE"

    if ! grep -Fq "anchor \"${ANCHOR_NAME}\"" "$PF_CONF"; then
      cp "$PF_CONF" "${PF_CONF}.bak-$(date +%Y%m%d-%H%M%S)"
      cat >> "$PF_CONF" <<EOF

# Managed by reality-relay-box (client/macos/pf-anti-leak.sh)
anchor "${ANCHOR_NAME}"
load anchor "${ANCHOR_NAME}" from "${ANCHOR_FILE}"
EOF
      pfctl -nf "$PF_CONF"
      pfctl -f "$PF_CONF"
    else
      pfctl -a "$ANCHOR_NAME" -f "$ANCHOR_FILE"
    fi

    if [[ ! -f "$TOKEN_FILE" ]]; then
      TOKEN="$(pfctl -E 2>&1 | awk '/Token/{print $NF}' | tail -n 1 || true)"
      if [[ -n "$TOKEN" ]]; then
        printf '%s\n' "$TOKEN" > "$TOKEN_FILE"
        chmod 600 "$TOKEN_FILE"
      fi
    fi

    echo "[+] Applied PF anchor '${ANCHOR_NAME}' (fail-closed for Anthropic AS399358 CIDRs)."
    pfctl -a "$ANCHOR_NAME" -sr -v
    ;;
  status)
    [[ "$(id -u)" -eq 0 ]] || { echo "[x] Must run as root (use sudo)." >&2; exit 1; }
    pfctl -s info | head -n 5
    echo "--- anchor: ${ANCHOR_NAME} ---"
    pfctl -a "$ANCHOR_NAME" -sr -v || exit 1
    ;;
  remove)
    [[ "$(id -u)" -eq 0 ]] || { echo "[x] Must run as root (use sudo)." >&2; exit 1; }
    pfctl -a "$ANCHOR_NAME" -F all 2>/dev/null || true
    rm -f "$ANCHOR_FILE"
    if grep -Fq "$ANCHOR_NAME" "$PF_CONF"; then
      cp "$PF_CONF" "${PF_CONF}.bak-remove-$(date +%Y%m%d-%H%M%S)"
      grep -Fv "$ANCHOR_NAME" "$PF_CONF" | grep -Fv "client/macos/pf-anti-leak.sh" > "${PF_CONF}.tmp"
      pfctl -nf "${PF_CONF}.tmp"
      mv "${PF_CONF}.tmp" "$PF_CONF"
      pfctl -f "$PF_CONF"
    fi
    if [[ -f "$TOKEN_FILE" ]]; then
      TOKEN="$(cat "$TOKEN_FILE")"
      [[ -n "$TOKEN" ]] && pfctl -X "$TOKEN" 2>/dev/null || true
      rm -f "$TOKEN_FILE"
    fi
    echo "[+] Removed PF anchor '${ANCHOR_NAME}'."
    ;;
  *)
    usage
    exit 1
    ;;
esac
