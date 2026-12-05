#!/usr/bin/env bash
#
# harden-v2rayn-ai-rules.sh — Pin AI platform domains to top-priority proxy & remote DoH
# --------------------------------------------------------------------------------------
# Idempotently ensures Anthropic (Claude) and OpenAI (ChatGPT/Codex) core domains are
# pinned to outbound `proxy` at the very top (index 0) of v2rayN's Whitelist routing
# table (`guiNDB.db` -> `RoutingItem`) AND in `binConfigs/config.json` (`routing.rules`
# + remote DoH `dns.servers`), above any `direct` / `geosite:cn` / `geoip:cn` rules.
#
# Stream Safety:
#   By default this script updates disk configs (with 0600 backups and `xray run -test`
#   validation) WITHOUT killing active `xray` streams. Reload/restart v2rayN at an idle
#   moment so established AI sessions are never interrupted.
#
# Usage:
#   bash client/common/harden-v2rayn-ai-rules.sh [--dry-run]
#

set -euo pipefail
umask 077

DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      echo "Usage: bash $0 [--dry-run]"
      exit 0
      ;;
    *)
      echo "[x] Unknown argument: $arg" >&2
      exit 1
      ;;
  esac
done

if [ "$(uname -s)" = "Darwin" ]; then
  V2RAYN_DIR="${V2RAYN_DIR:-$HOME/Library/Application Support/v2rayN}"
else
  V2RAYN_DIR="${V2RAYN_DIR:-$HOME/.local/share/v2rayN}"
fi

DB_FILE="$V2RAYN_DIR/guiConfigs/guiNDB.db"
BIN_CFG="$V2RAYN_DIR/binConfigs/config.json"
XRAY_BIN="$V2RAYN_DIR/bin/xray/xray"
ASSET_DIR="$V2RAYN_DIR/bin"

[ -f "$DB_FILE" ] || { echo "[x] v2rayN database not found: $DB_FILE" >&2; exit 1; }
[ -f "$BIN_CFG" ] || { echo "[x] Active Xray config not found: $BIN_CFG" >&2; exit 1; }

if [ "$DRY_RUN" -eq 0 ]; then
  TS="$(date +%Y%m%d-%H%M%S)"
  cp "$DB_FILE" "${DB_FILE}.bak-ai-${TS}" && chmod 600 "${DB_FILE}.bak-ai-${TS}"
  cp "$BIN_CFG" "${BIN_CFG}.bak-ai-${TS}" && chmod 600 "${BIN_CFG}.bak-ai-${TS}"
fi

python3 - "$DB_FILE" "$BIN_CFG" "$DRY_RUN" << 'PY'
import json, os, sqlite3, sys

db_file, bin_cfg, dry_run = sys.argv[1], sys.argv[2], sys.argv[3] == "1"

AI_DOMAINS = [
    "domain:anthropic.com",
    "domain:claude.ai",
    "domain:claude.com",
    "domain:claudeusercontent.com",
    "domain:openai.com",
    "domain:chatgpt.com",
    "domain:oaistatic.com",
    "domain:oaiusercontent.com",
]

RULE_ID = "9100000000000000003"
RULE_REMARKS = "AI platforms (Anthropic/OpenAI) force proxy"

# 1. Update v2rayN SQLite RoutingItem (Whitelist / 绕过大陆)
conn = sqlite3.connect(db_file)
rows = conn.execute(
    "SELECT Id, Remarks, RuleSet FROM RoutingItem WHERE Remarks LIKE '%绕过大陆%' OR Remarks LIKE '%Whitelist%'"
).fetchall()

if not rows:
    print("[!] No Whitelist/绕过大陆 RoutingItem found in guiNDB.db; skipping DB update.")
else:
    for row_id, remarks, rule_set_str in rows:
        rules = json.loads(rule_set_str) if rule_set_str else []
        merged_domains = list(AI_DOMAINS)

        # Find existing top/pinned Anthropic/AI proxy rule if present and preserve extra domains
        existing_idx = None
        for idx, r in enumerate(rules):
            if r.get("Id") == RULE_ID or (
                r.get("OutboundTag") == "proxy"
                and isinstance(r.get("Domain"), list)
                and any("anthropic.com" in d for d in r["Domain"])
            ):
                existing_idx = idx
                for d in r.get("Domain") or []:
                    if d not in merged_domains:
                        merged_domains.append(d)
                break

        new_rule = {
            "Id": RULE_ID,
            "OutboundTag": "proxy",
            "Domain": merged_domains,
            "Enabled": True,
            "Remarks": RULE_REMARKS,
        }

        if existing_idx is not None:
            rules.pop(existing_idx)
        rules.insert(0, new_rule)

        print(f"[+] guiNDB.db RoutingItem '{remarks}' (Id={row_id}): pinned {len(merged_domains)} AI domains at index 0")
        if not dry_run:
            conn.execute(
                "UPDATE RoutingItem SET RuleSet = ?, RuleNum = ? WHERE Id = ?",
                (json.dumps(rules, ensure_ascii=False), len(rules), row_id),
            )

if not dry_run:
    conn.commit()
    os.chmod(db_file, 0o600)
conn.close()

# 2. Update active binConfigs/config.json (routing.rules[0] + remote DoH dns.servers)
with open(bin_cfg, "r", encoding="utf-8") as f:
    cfg = json.load(f)

routing = cfg.setdefault("routing", {})
r_rules = routing.setdefault("rules", [])

merged_bin_domains = list(AI_DOMAINS)
bin_existing_idx = None
for idx, r in enumerate(r_rules):
    if (
        r.get("outboundTag") == "proxy"
        and isinstance(r.get("domain"), list)
        and any("anthropic.com" in d for d in r["domain"])
    ):
        bin_existing_idx = idx
        for d in r["domain"]:
            if d not in merged_bin_domains:
                merged_bin_domains.append(d)
        break

new_bin_rule = {
    "type": "field",
    "domain": merged_bin_domains,
    "outboundTag": "proxy",
}
if bin_existing_idx is not None:
    r_rules.pop(bin_existing_idx)
r_rules.insert(0, new_bin_rule)

# Ensure remote DoH server covers all AI_DOMAINS (never resolved via domestic DNS)
dns = cfg.get("dns")
if isinstance(dns, dict) and isinstance(dns.get("servers"), list):
    servers = dns["servers"]
    remote_doh_addr = "https://cloudflare-dns.com/dns-query"
    for s in servers:
        if isinstance(s, str) and s.startswith("https://"):
            remote_doh_addr = s
            break
        if isinstance(s, dict) and str(s.get("address", "")).startswith("https://"):
            remote_doh_addr = s["address"]
            break

    # Find an existing remote DoH entry with domains list mentioning anthropic, or insert right after bootstrap DNS
    doh_idx = None
    for idx, s in enumerate(servers):
        if isinstance(s, dict) and str(s.get("address", "")).startswith("https://"):
            doms = s.get("domains")
            if isinstance(doms, list) and any("anthropic.com" in d for d in doms):
                doh_idx = idx
                break

    if doh_idx is not None:
        doms = servers[doh_idx]["domains"]
        for d in AI_DOMAINS:
            if d not in doms:
                doms.insert(0, d)
        print(f"[+] binConfigs/config.json dns.servers[{doh_idx}]: ensured {len(AI_DOMAINS)} AI domains use remote DoH ({remote_doh_addr})")
    else:
        insert_pos = 1 if (servers and isinstance(servers[0], dict) and servers[0].get("domains") == ["full:cloudflare-dns.com"]) else 0
        servers.insert(
            insert_pos,
            {
                "address": remote_doh_addr,
                "domains": list(AI_DOMAINS),
                "skipFallback": True,
            },
        )
        print(f"[+] binConfigs/config.json dns.servers[{insert_pos}]: inserted remote DoH ({remote_doh_addr}) for {len(AI_DOMAINS)} AI domains")

print(f"[+] binConfigs/config.json routing.rules[0]: pinned {len(merged_bin_domains)} AI domains -> proxy")

if not dry_run:
    tmp_path = bin_cfg + ".tmp"
    with open(tmp_path, "w", encoding="utf-8") as f:
        json.dump(cfg, f, indent=2, ensure_ascii=False)
    os.chmod(tmp_path, 0o600)
    os.replace(tmp_path, bin_cfg)
PY

if [ "$DRY_RUN" -eq 0 ] && [ -x "$XRAY_BIN" ]; then
  XRAY_LOCATION_ASSET="$ASSET_DIR" "$XRAY_BIN" run -test -c "$BIN_CFG" >/dev/null
  echo "[+] xray run -test passed for $BIN_CFG"
  echo "[*] Note: Active xray process was NOT restarted to protect live sessions."
  echo "[*] Reload/restart v2rayN at an idle moment so the running xray core loads the updated rules."
elif [ "$DRY_RUN" -eq 1 ]; then
  echo "[*] Dry-run complete; no files were modified."
fi
