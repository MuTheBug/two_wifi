#!/usr/bin/env bash
#
# uninstall-laptop.sh -- remove the laptop bond client and restore normal WiFi.
#
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
# shellcheck source=../common/lib.sh
. "$REPO_DIR/common/lib.sh"
need_root

log "Stopping the bond and removing services ..."
if has wifi-bond; then wifi-bond down 2>/dev/null || true; fi

systemctl disable --now wifi-bond.service wifi-bond-ss.service wifi-bond-routes.service 2>/dev/null || true
# Belt and suspenders: ensure routing/MPTCP state is gone.
if has wifi-bond; then wifi-bond _teardown 2>/dev/null || true; fi

rm -f /etc/systemd/system/wifi-bond.service \
      /etc/systemd/system/wifi-bond-ss.service \
      /etc/systemd/system/wifi-bond-routes.service
systemctl daemon-reload

rm -f /etc/NetworkManager/dispatcher.d/90-wifi-bond
rm -f /usr/local/bin/wifi-bond
rm -f /etc/wifi-bond/ss-client.json /etc/wifi-bond/config.env
rmdir /etc/wifi-bond 2>/dev/null || true

info "Laptop bond client removed. Binaries (sslocal/tun2socks) and sysctl files left in place."
info "If your DNS looks off, check /etc/resolv.conf (a .wifi-bond.bak may exist)."
