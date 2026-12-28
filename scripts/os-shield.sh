#!/usr/bin/env bash
# ==============================================================================
# NAMICHX OS Shield — Production Linux Kernel & L3/L4/L7 Anti-DDoS Hardener
# Supports: Ubuntu 22.04/24.04, Debian 12, AlmaLinux/Rocky 9
# Usage: sudo bash scripts/os-shield.sh [--apply|--under-attack|--status]
# ==============================================================================
set -euo pipefail

MODE="${1:---apply}"
SYSCTL_FILE="/etc/sysctl.d/99-namichx-shield.conf"
NFT_FILE="/etc/nftables.d/namichx-shield.nft"

if [[ $EUID -ne 0 ]]; then
  echo "[ERROR] Please run NAMICHX OS Shield as root (sudo)."
  exit 1
fi

apply_sysctl() {
  local icmp_ignore=0
  [[ "$MODE" == "--under-attack" ]] && icmp_ignore=1

  cat <<EOF > "$SYSCTL_FILE"
# NAMICHX OS Shield Kernel Hardening
net.ipv4.tcp_syncookies = 1
net.ipv4.tcp_max_syn_backlog = 65535
net.ipv4.tcp_synack_retries = 2
net.ipv4.tcp_syn_retries = 2
net.core.somaxconn = 65535
net.core.netdev_max_backlog = 250000
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.all.secure_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.log_martians = 1
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.icmp_echo_ignore_all = ${icmp_ignore}
net.ipv4.tcp_fin_timeout = 12
net.ipv4.tcp_tw_reuse = 1
net.ipv4.tcp_rfc1337 = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.netfilter.nf_conntrack_max = 524288
EOF

  sysctl --system >/dev/null
  echo "[OK] Kernel sysctl anti-DDoS parameters applied ($SYSCTL_FILE)"
}

apply_nftables() {
  mkdir -p /etc/nftables.d
  local syn_rate=80
  local conn_limit=60
  if [[ "$MODE" == "--under-attack" ]]; then
    syn_rate=20
    conn_limit=25
  fi

  cat <<EOF > "$NFT_FILE"
#!/usr/sbin/nft -f
table inet namichx_shield
delete table inet namichx_shield

table inet namichx_shield {
    set blacklist {
        type ipv4_addr
        flags interval, timeout
        timeout 1h
    }
    set whitelist {
        type ipv4_addr
        flags interval
        elements = { 127.0.0.1 }
    }
    chain prerouting_raw {
        type filter hook prerouting priority raw; policy accept;
        ip saddr @whitelist accept
        ip saddr @blacklist drop
        ip frag-off & 0x1fff != 0 drop
        tcp flags & (fin|syn|rst|psh|ack|urg) == 0 drop
        tcp flags & (fin|syn) == (fin|syn) drop
        tcp flags & (syn|rst) == (syn|rst) drop
        tcp flags & (fin|rst) == (fin|rst) drop
        tcp flags & (fin|psh|urg) == (fin|psh|urg) drop
    }
    chain input {
        type filter hook input priority 0; policy drop;
        iif "lo" accept
        ct state established,related accept
        ct state invalid drop
        ip saddr @whitelist accept
        ip saddr @blacklist drop
        tcp flags syn meter syn_flood { ip saddr limit rate over ${syn_rate}/second burst $((syn_rate * 2)) packets } drop
        tcp dport { 80, 443 } ct state new meter conn_limit { ip saddr ct count over ${conn_limit} } drop
        udp dport { 11211, 1900, 123, 17, 19 } drop
        udp meter udp_flood { ip saddr limit rate over 500/second burst 500 packets } drop
        ip protocol icmp icmp type echo-request limit rate 2/second burst 4 packets accept
        ip protocol icmp drop
        tcp dport { 80, 443, 2222, 25, 465, 587, 993, 21 } accept
        tcp dport 22 ct state new limit rate 6/minute burst 10 packets accept
        udp dport 53 accept
        tcp dport 53 accept
    }
}
EOF

  nft -f "$NFT_FILE"
  echo "[OK] nftables L3/L4 Anti-DDoS Shield loaded (syn_rate=${syn_rate}/s, conn_limit=${conn_limit}/IP)"
}

case "$MODE" in
  --status)
    echo "=== NAMICHX OS Shield Status ==="
    sysctl net.ipv4.tcp_syncookies net.ipv4.tcp_max_syn_backlog net.ipv4.tcp_congestion_control
    nft list table inet namichx_shield 2>/dev/null | head -n 40 || echo "nftables table not loaded"
    ;;
  --apply|--under-attack)
    apply_sysctl
    apply_nftables
    echo "[SUCCESS] NAMICHX OS Shield active in mode: $MODE"
    ;;
  *)
    echo "Usage: $0 [--apply|--under-attack|--status]"
    exit 1
    ;;
esac
