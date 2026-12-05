#!/usr/bin/env bash
#
# nftables-anti-leak.sh — Linux Kernel Fail-Closed Guard for Anthropic Dedicated CIDRs
# ------------------------------------------------------------------------------------
# Blocks direct local egress from this Linux machine to Anthropic's official dedicated
# ARIN AS399358 inbound IP ranges:
#   - IPv4: 160.79.104.0/23, 153.61.224.0/22
#   - IPv6: 2607:6bc0::/48
#   (Reference: https://platform.claude.com/docs/en/api/ip-addresses.md)
#
# Why this has ZERO collateral damage and works even when `xray` shares your UID:
#   1. Unlike shared Cloudflare/Google Anycast CIDRs, 160.79.104.0/23 and 153.61.224.0/22
#      are dedicated solely to Anthropic, PBC (AS399358). Blocking direct connections to
#      them never breaks domestic apps, Tailscale, LAN, or Cloudflare/Google services.
#   2. Proxied Claude traffic goes to 127.0.0.1:10808 -> Entry Relay VPS IP:443, so local
#      `xray` NEVER dials Anthropic's CIDRs directly. Any direct packet matching these
#      CIDRs is by definition a proxy bypass (e.g., Node/Electron bare `fetch()`, buggy
#      sandbox proxy, or a misconfigured `direct` rule) and is rejected fail-closed!
#   3. Persistence (`--persist`) uses a dedicated systemd oneshot unit
#      (`reality-anti-leak.service`) instead of enabling Ubuntu's default `nftables.service`
#      (whose `/etc/nftables.conf` contains `flush ruleset` and would wipe UFW/Docker rules).
#
# Usage:
#   sudo bash client/linux/nftables-anti-leak.sh apply [--persist]
#   sudo bash client/linux/nftables-anti-leak.sh status
#   sudo bash client/linux/nftables-anti-leak.sh remove
#   bash client/linux/nftables-anti-leak.sh --dry-run
#

set -euo pipefail

TABLE_NAME="reality_anti_leak"
PERSIST_FILE="/etc/nftables.d/99-reality-anti-leak.conf"
SYSTEMD_UNIT="/etc/systemd/system/reality-anti-leak.service"
ANTHROPIC_V4="{ 160.79.104.0/23, 153.61.224.0/22 }"
ANTHROPIC_V6="{ 2607:6bc0::/48 }"

RULESET=$(cat <<EOF
table inet ${TABLE_NAME}
flush table inet ${TABLE_NAME}
table inet ${TABLE_NAME} {
    chain output {
        type filter hook output priority 0; policy accept;
        ip daddr ${ANTHROPIC_V4} counter reject with icmp type admin-prohibited comment "block-direct-anthropic-v4"
        ip6 daddr ${ANTHROPIC_V6} counter reject with icmpv6 type admin-prohibited comment "block-direct-anthropic-v6"
    }
}
EOF
)

usage() {
  echo "Usage: sudo bash $0 {apply [--persist] | status | remove} | bash $0 --dry-run"
}

CMD="${1:-}"
PERSIST=0
if [ "${2:-}" = "--persist" ]; then
  PERSIST=1
fi

case "$CMD" in
  --dry-run)
    echo "# Planned nftables ruleset (non-destructive, safe alongside UFW/Docker):"
    echo "$RULESET"
    exit 0
    ;;
  apply)
    [ "$(id -u)" -eq 0 ] || { echo "[x] Must run as root (use sudo)." >&2; exit 1; }
    command -v nft >/dev/null 2>&1 || { echo "[x] nft (nftables) not installed." >&2; exit 1; }
    printf '%s\n' "$RULESET" | nft -f -
    echo "[+] Applied nftables fail-closed table: inet ${TABLE_NAME}"
    nft list table inet "$TABLE_NAME"
    if [ "$PERSIST" -eq 1 ]; then
      mkdir -p /etc/nftables.d
      printf '#!/usr/sbin/nft -f\n%s\n' "$RULESET" > "$PERSIST_FILE"
      chmod 644 "$PERSIST_FILE"
      # Clean up any legacy include in /etc/nftables.conf (do NOT enable nftables.service with flush ruleset)
      if [ -f /etc/nftables.conf ]; then
        sed -i "\|${PERSIST_FILE}|d" /etc/nftables.conf
      fi
      cat > "$SYSTEMD_UNIT" <<EOF
[Unit]
Description=Fail-closed nftables guard blocking direct egress to Anthropic AS399358 CIDRs
After=network-pre.target
Before=network.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f ${PERSIST_FILE}
ExecReload=/usr/sbin/nft -f ${PERSIST_FILE}
ExecStop=-/usr/sbin/nft delete table inet ${TABLE_NAME}

[Install]
WantedBy=multi-user.target
EOF
      chmod 644 "$SYSTEMD_UNIT"
      systemctl daemon-reload
      systemctl enable --now reality-anti-leak.service
      echo "[+] Persisted via dedicated systemd unit: ${SYSTEMD_UNIT} (safe alongside UFW/Docker)"
    fi
    ;;
  status)
    [ "$(id -u)" -eq 0 ] || { echo "[x] Must run as root (use sudo)." >&2; exit 1; }
    if [ -f "$SYSTEMD_UNIT" ]; then
      echo "systemd unit: enabled=$(systemctl is-enabled reality-anti-leak.service 2>/dev/null || true), active=$(systemctl is-active reality-anti-leak.service 2>/dev/null || true)"
    fi
    if nft list table inet "$TABLE_NAME" 2>/dev/null; then
      echo "[+] Table inet ${TABLE_NAME} is ACTIVE (non-zero packet counters indicate blocked proxy-bypass leaks)."
    else
      echo "[-] Table inet ${TABLE_NAME} is NOT loaded."
      exit 1
    fi
    ;;
  remove)
    [ "$(id -u)" -eq 0 ] || { echo "[x] Must run as root (use sudo)." >&2; exit 1; }
    if [ -f "$SYSTEMD_UNIT" ]; then
      systemctl disable --now reality-anti-leak.service 2>/dev/null || true
      rm -f "$SYSTEMD_UNIT"
      systemctl daemon-reload
    fi
    nft delete table inet "$TABLE_NAME" 2>/dev/null || true
    rm -f "$PERSIST_FILE"
    if [ -f /etc/nftables.conf ]; then
      sed -i "\|${PERSIST_FILE}|d" /etc/nftables.conf
    fi
    echo "[+] Removed table inet ${TABLE_NAME}, systemd unit, and persistent file."
    ;;
  *)
    usage
    exit 1
    ;;
esac
