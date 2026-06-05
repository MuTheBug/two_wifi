#!/usr/bin/env bash
#
# uninstall-vps.sh -- remove the VPS-side shadowsocks endpoint.
# Leaves the installed binaries (sslocal/ssserver) in place; remove by hand if
# you want. Does not touch the kernel MPTCP/BBR sysctls (harmless to keep).
#
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../common/lib.sh
. "$REPO_DIR/common/lib.sh"
need_root

SS_PORT="8388"
[ -f "$REPO_DIR/config.env" ] && . "$REPO_DIR/config.env" || true
[ -f /etc/wifi-bond/ss-server.json ] && \
  SS_PORT="$(grep '"server_port"' /etc/wifi-bond/ss-server.json | grep -o '[0-9]\+' | head -n1 || echo "$SS_PORT")"

log "Stopping and removing wifi-bond-ss-server.service"
systemctl disable --now wifi-bond-ss-server.service 2>/dev/null || true
rm -f /etc/systemd/system/wifi-bond-ss-server.service
systemctl daemon-reload

rm -f /etc/wifi-bond/ss-server.json
rmdir /etc/wifi-bond 2>/dev/null || true

if has ufw; then
  ufw delete allow "${SS_PORT}/tcp" >/dev/null 2>&1 || true
  ufw delete allow "${SS_PORT}/udp" >/dev/null 2>&1 || true
fi

info "VPS endpoint removed. (Binaries in /usr/local/bin and sysctl files left in place.)"
