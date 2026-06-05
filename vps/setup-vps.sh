#!/usr/bin/env bash
#
# setup-vps.sh -- configure the Ubuntu VPS as the MPTCP aggregation endpoint.
#
# What it does (idempotent):
#   1. Verifies the kernel supports MPTCP and enables it persistently.
#   2. Enables BBR congestion control for better throughput.
#   3. Installs shadowsocks-rust (server) + mptcpize.
#   4. Generates a shadowsocks key (or reuses your config.env) and writes the
#      server config + a systemd service that runs the server under mptcpize
#      (so its listening socket negotiates MPTCP and accepts both subflows).
#   5. Opens the firewall for the shadowsocks port.
#   6. Prints the exact config block to paste into the laptop's config.env.
#
# Usage:  sudo ./vps/setup-vps.sh
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../common/lib.sh
. "$REPO_DIR/common/lib.sh"

CONF_DIR="/etc/wifi-bond"
SERVER_JSON="$CONF_DIR/ss-server.json"
SERVICE="/etc/systemd/system/wifi-bond-ss-server.service"

need_root

# --- load any existing values from the repo config.env (optional) ----------
SS_PORT="8388"; SS_METHOD="2022-blake3-aes-256-gcm"; SS_PASSWORD=""; VPS_HOST=""
if [ -f "$REPO_DIR/config.env" ]; then
  # shellcheck disable=SC1091
  . "$REPO_DIR/config.env"
fi

log "two_wifi -- VPS aggregation endpoint setup"

# --- 1. kernel MPTCP support ----------------------------------------------
if [ ! -f /proc/sys/net/mptcp/enabled ]; then
  die "This kernel has no MPTCP support (no /proc/sys/net/mptcp/enabled).
     You need Linux >= 5.6 (5.15+ recommended). On Ubuntu: sudo apt install linux-generic-hwe-* and reboot."
fi
cat > /etc/sysctl.d/90-wifi-bond-mptcp.conf <<'EOF'
# Enable Multipath TCP (two_wifi)
net.mptcp.enabled = 1
EOF
sysctl -qw net.mptcp.enabled=1
info "MPTCP enabled (kernel $(uname -r))"

# --- 2. BBR ----------------------------------------------------------------
enable_bbr
info "BBR congestion control enabled (if supported)"

# --- 3. dependencies -------------------------------------------------------
install_mptcpize
install_shadowsocks
has ssserver || die "ssserver not installed"

# --- 4. shadowsocks server config -----------------------------------------
mkdir -p "$CONF_DIR"
if [ -z "$SS_PASSWORD" ]; then
  if [ -f "$SERVER_JSON" ] && grep -q '"password"' "$SERVER_JSON"; then
    SS_PASSWORD="$(grep '"password"' "$SERVER_JSON" | head -n1 | cut -d'"' -f4)"
    SS_PORT="$(grep '"server_port"' "$SERVER_JSON" | head -n1 | grep -o '[0-9]\+' | head -n1 || echo "$SS_PORT")"
    info "Reusing existing shadowsocks key from $SERVER_JSON"
  else
    SS_PASSWORD="$(openssl rand -base64 32)"
    info "Generated a new shadowsocks key"
  fi
fi

umask 077
cat > "$SERVER_JSON" <<EOF
{
    "server": "0.0.0.0",
    "server_port": ${SS_PORT},
    "method": "${SS_METHOD}",
    "password": "${SS_PASSWORD}",
    "mode": "tcp_and_udp",
    "fast_open": false
}
EOF
umask 022
info "Wrote server config -> $SERVER_JSON"

# --- systemd service (run under mptcpize so the listener is MPTCP) ---------
cat > "$SERVICE" <<EOF
[Unit]
Description=two_wifi shadowsocks server (MPTCP aggregation endpoint)
After=network-online.target
Wants=network-online.target

[Service]
ExecStart=/usr/bin/mptcpize run /usr/local/bin/ssserver -c ${SERVER_JSON}
Restart=on-failure
RestartSec=2
LimitNOFILE=51200
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now wifi-bond-ss-server.service
sleep 1
if systemctl is-active --quiet wifi-bond-ss-server.service; then
  info "shadowsocks server running and enabled at boot"
else
  warn "service did not start; check: journalctl -u wifi-bond-ss-server -e"
fi

# --- 5. firewall -----------------------------------------------------------
if has ufw && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow "${SS_PORT}/tcp" >/dev/null 2>&1 || true
  ufw allow "${SS_PORT}/udp" >/dev/null 2>&1 || true
  info "ufw: opened ${SS_PORT}/tcp and ${SS_PORT}/udp"
elif has firewall-cmd && firewall-cmd --state >/dev/null 2>&1; then
  firewall-cmd --permanent --add-port="${SS_PORT}/tcp" >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-port="${SS_PORT}/udp" >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
  info "firewalld: opened ${SS_PORT}/tcp and ${SS_PORT}/udp"
else
  warn "No active ufw/firewalld detected. Make sure your cloud provider's"
  warn "security group / firewall allows inbound TCP+UDP on port ${SS_PORT}."
fi

# --- 6. detect public IP & print laptop config ----------------------------
if [ -z "$VPS_HOST" ]; then
  for u in https://api.ipify.org https://ifconfig.me https://icanhazip.com; do
    VPS_HOST="$(curl -fsS --connect-timeout 10 "$u" 2>/dev/null | tr -d '[:space:]')" || true
    [ -n "$VPS_HOST" ] && break
  done
fi
[ -n "$VPS_HOST" ] || VPS_HOST="<YOUR_VPS_PUBLIC_IP>"

# Save a client snippet next to the repo for convenience (scp it to the laptop).
SNIP="$REPO_DIR/vps/client-config.env"
umask 077
cat > "$SNIP" <<EOF
# Generated by setup-vps.sh on $(date -u +%FT%TZ)
# Paste these into the laptop's config.env
VPS_HOST="${VPS_HOST}"
SS_PORT="${SS_PORT}"
SS_METHOD="${SS_METHOD}"
SS_PASSWORD="${SS_PASSWORD}"
EOF
umask 022

cat <<EOF

${C_GRN}========================================================================${C_RST}
${C_GRN} VPS endpoint is ready.${C_RST}
${C_GRN}========================================================================${C_RST}

Copy the block below into the laptop repo's ${C_BLU}config.env${C_RST}
(also saved to: ${SNIP}):

${C_YLW}VPS_HOST="${VPS_HOST}"
SS_PORT="${SS_PORT}"
SS_METHOD="${SS_METHOD}"
SS_PASSWORD="${SS_PASSWORD}"${C_RST}

Then on the laptop run:  ${C_BLU}sudo ./laptop/setup-laptop.sh${C_RST}

Useful on the VPS:
  systemctl status wifi-bond-ss-server
  journalctl -u wifi-bond-ss-server -f
  ss -lntuM        # confirm MPTCP listener

EOF
