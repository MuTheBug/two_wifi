#!/usr/bin/env bash
#
# wifi-bond -- control script for the laptop side of the two_wifi MPTCP bond.
#
# This file is installed to /usr/local/bin/wifi-bond by setup-laptop.sh and is
# intentionally SELF-CONTAINED (no external sourcing except its config file).
#
# It reads /etc/wifi-bond/config.env and exposes:
#
#   user commands:
#     up | down | restart        start/stop the whole bond (via systemd)
#     enable | disable           start at boot / don't
#     status                     show service + MPTCP + per-link state
#     bw                         sample per-WiFi throughput for 1s (verify split)
#     mon                        live MPTCP subflow event monitor
#     logs                       follow the journals
#
#   internal commands (called by the systemd units -- you normally don't run these):
#     _setup-base                policy routing + MPTCP endpoints + VPS host routes
#     _enable-tun-default        bring up TUN, make it the default route
#     _disable-tun-default       drop the TUN default route
#     _teardown                  undo _setup-base
#
set -euo pipefail

CONF="/etc/wifi-bond/config.env"

# ---------- defaults (overridden by config.env) ----------------------------
VPS_HOST=""
SOCKS_PORT="1080"
TUN_NAME="wbond0"
TUN_ADDR="198.18.0.1"
TUN_PREFIX="15"
TUN_MTU="1400"
TABLE_BASE="120"
RULE_PRIO_BASE="120"
MPTCP_SUBFLOW_LIMIT="4"
WIFI_IFACES=""
TUN_DNS="1.1.1.1"

# shellcheck disable=SC1090
[ -f "$CONF" ] && . "$CONF"

# ---------- logging --------------------------------------------------------
if [ -t 1 ]; then C_G=$'\033[32m'; C_Y=$'\033[33m'; C_R=$'\033[31m'; C_B=$'\033[34m'; C_D=$'\033[2m'; C_0=$'\033[0m'
else C_G=; C_Y=; C_R=; C_B=; C_D=; C_0=; fi
log()  { printf '%s[*]%s %s\n' "$C_B" "$C_0" "$*"; }
ok()   { printf '%s[+]%s %s\n' "$C_G" "$C_0" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_Y" "$C_0" "$*" >&2; }
die()  { printf '%s[x]%s %s\n' "$C_R" "$C_0" "$*" >&2; exit 1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "Run as root (sudo wifi-bond $*)"; }

# ---------- interface / address discovery ----------------------------------

# Echo wireless interfaces that currently have a global IPv4 address.
discover_wifi() {
  local d
  for d in /sys/class/net/*/wireless; do
    [ -e "$d" ] || continue
    d="$(basename "$(dirname "$d")")"
    if ip -4 -o addr show dev "$d" scope global up 2>/dev/null | grep -q 'inet '; then
      echo "$d"
    fi
  done
}

iface_ip() { # <dev>
  ip -4 -o addr show dev "$1" scope global up 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1
}

iface_gw() { # <dev>
  local gw=""
  if command -v nmcli >/dev/null 2>&1; then
    gw="$(nmcli -g IP4.GATEWAY device show "$1" 2>/dev/null | head -n1)"
  fi
  [ -n "$gw" ] || gw="$(ip -4 route show default dev "$1" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')"
  [ -n "$gw" ] || gw="$(ip -4 route show dev "$1" 2>/dev/null | awk '/default/{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')"
  # With two active default-route-capable connections, NetworkManager only
  # promotes ONE of them into the main table; the other keeps its default
  # route solely in its own auto-assigned per-connection table (commonly
  # 100+ifindex). Check all tables as a last resort.
  [ -n "$gw" ] || gw="$(ip -4 route show table all default dev "$1" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="via"){print $(i+1); exit}}')"
  echo "$gw"
}

iface_subnet() { # <dev> -- connected (link-scope) subnet, e.g. 192.168.1.0/24
  ip -4 -o route show dev "$1" scope link 2>/dev/null | awk '{print $1; exit}'
}

# Resolve VPS_HOST to one or more IPv4 addresses (literal IP passes through).
vps_ips() {
  if printf '%s' "$VPS_HOST" | grep -Eq '^[0-9]+(\.[0-9]+){3}$'; then
    echo "$VPS_HOST"
  else
    getent ahostsv4 "$VPS_HOST" 2>/dev/null | awk '{print $1}' | sort -u
  fi
}

# Populate the IFACES array (config override or auto-discovery).
# Non-fatal: callers decide whether the count is acceptable (so teardown and
# status still work when a WiFi has already dropped).
load_ifaces() {
  IFACES=()
  if [ -n "${WIFI_IFACES// /}" ]; then
    read -r -a IFACES <<< "$WIFI_IFACES"
  else
    mapfile -t IFACES < <(discover_wifi)
  fi
}

# ===========================================================================
#  INTERNAL: routing + MPTCP setup
# ===========================================================================
cmd_setup_base() {
  need_root
  [ -n "$VPS_HOST" ] || die "VPS_HOST is empty in $CONF"
  load_ifaces
  [ "${#IFACES[@]}" -ge 1 ] || die "No active WiFi interface with IPv4 found.
     Connect your WiFi(s) (or set WIFI_IFACES in $CONF) and retry."
  [ "${#IFACES[@]}" -ge 2 ] || warn "Only one WiFi link is up -- bonding will engage once the second connects (the NetworkManager dispatcher re-applies automatically)."

  log "Bonding interfaces: ${IFACES[*]}"

  # Kernel knobs: MPTCP on, reverse-path filtering to 'loose' (multi-uplink).
  sysctl -qw net.mptcp.enabled=1 2>/dev/null || die "Kernel lacks MPTCP support."
  sysctl -qw net.ipv4.conf.all.rp_filter=2 2>/dev/null || true
  sysctl -qw net.ipv4.conf.default.rp_filter=2 2>/dev/null || true

  # MPTCP path-manager limits (allow >=2 subflows / accepted addrs).
  ip mptcp limits set subflow "$MPTCP_SUBFLOW_LIMIT" add_addr_accepted "$MPTCP_SUBFLOW_LIMIT" 2>/dev/null || true

  # Start from a clean slate for OUR endpoints/rules (idempotent re-apply).
  ip mptcp endpoint flush 2>/dev/null || true

  local idx=0 dev ip4 gw subnet table prio
  GW0=""; DEV0=""
  for dev in "${IFACES[@]}"; do
    ip4="$(iface_ip "$dev")"
    gw="$(iface_gw "$dev")"
    subnet="$(iface_subnet "$dev")"
    table=$((TABLE_BASE + idx))
    prio=$((RULE_PRIO_BASE + idx))

    [ -n "$ip4" ] || { warn "$dev has no IPv4 yet -- skipping"; idx=$((idx+1)); continue; }
    [ -n "$gw" ]  || { warn "$dev has no gateway yet -- skipping"; idx=$((idx+1)); continue; }

    log "  $dev: ip=$ip4 gw=$gw table=$table"

    # Per-WiFi routing table: its subnet + its own default route.
    ip route flush table "$table" 2>/dev/null || true
    [ -n "$subnet" ] && ip route replace "$subnet" dev "$dev" src "$ip4" table "$table" 2>/dev/null || true
    ip route replace default via "$gw" dev "$dev" src "$ip4" table "$table"

    # Source rule: packets FROM this WiFi's address use its table. This is what
    # lets each MPTCP subflow egress out of the correct interface/gateway.
    ip rule del priority "$prio" 2>/dev/null || true
    ip rule add from "$ip4" table "$table" priority "$prio"

    sysctl -qw "net.ipv4.conf.$dev.rp_filter=2" 2>/dev/null || true

    # Register this address as an MPTCP "subflow" endpoint so the in-kernel
    # path manager opens an additional subflow from it on every connection.
    ip mptcp endpoint add "$ip4" dev "$dev" subflow 2>/dev/null || true

    # Remember the first usable WiFi as the initial-subflow path to the VPS.
    [ -z "$GW0" ] && { GW0="$gw"; DEV0="$dev"; IP0="$ip4"; }
    idx=$((idx+1))
  done

  [ -n "$GW0" ] || die "No usable WiFi interface (need IPv4 + gateway)."

  # Pin a host route to the VPS via the first WiFi so the SS<->VPS connection
  # never loops back into the TUN. The 2nd subflow reaches the VPS via the
  # per-WiFi 'from <ip>' rule above.
  local vip
  for vip in $(vps_ips); do
    ip route replace "$vip" via "$GW0" dev "$DEV0" src "$IP0" 2>/dev/null \
      || warn "could not pin route to VPS $vip"
  done

  ok "Routing + MPTCP endpoints configured."
}

wait_for_dev() { # <dev> <seconds>
  local d="$1" n="${2:-8}" i=0
  while [ "$i" -lt "$n" ]; do
    ip link show "$d" >/dev/null 2>&1 && return 0
    sleep 0.5; i=$((i+1))
  done
  return 1
}

cmd_enable_tun_default() {
  need_root
  wait_for_dev "$TUN_NAME" 10 || die "TUN $TUN_NAME never appeared (is tun2socks running?)"
  ip addr replace "${TUN_ADDR}/${TUN_PREFIX}" dev "$TUN_NAME" 2>/dev/null || true
  ip link set "$TUN_NAME" up
  ip link set "$TUN_NAME" mtu "$TUN_MTU" 2>/dev/null || true
  # Make the TUN the most-preferred default route. Existing WiFi defaults stay
  # in the table at higher metrics as fallback; teardown just drops this one.
  ip route replace default dev "$TUN_NAME" metric 1
  # Point DNS at a public resolver reachable THROUGH the tunnel. Your normal
  # WiFi/router resolver is usually a private IP that the VPS can't reach, so
  # leaving it would silently break name resolution. We replace the symlink
  # itself (writing through it would corrupt the systemd-resolved stub).
  if [ -n "${TUN_DNS// /}" ]; then
    if [ ! -e /etc/resolv.conf.wifi-bond.bak ] && [ ! -h /etc/resolv.conf.wifi-bond.bak ]; then
      cp -a /etc/resolv.conf /etc/resolv.conf.wifi-bond.bak 2>/dev/null || true
    fi
    rm -f /etc/resolv.conf
    printf 'nameserver %s\n' "$TUN_DNS" > /etc/resolv.conf
  fi
  ok "All traffic now routed through the bonded tunnel ($TUN_NAME)."
}

cmd_disable_tun_default() {
  need_root
  ip route del default dev "$TUN_NAME" metric 1 2>/dev/null || true
  ip route del default dev "$TUN_NAME" 2>/dev/null || true
  if [ -e /etc/resolv.conf.wifi-bond.bak ] || [ -h /etc/resolv.conf.wifi-bond.bak ]; then
    rm -f /etc/resolv.conf
    mv -f /etc/resolv.conf.wifi-bond.bak /etc/resolv.conf 2>/dev/null || true
  fi
  ok "Tunnel default route removed; back to normal WiFi routing."
}

cmd_teardown() {
  need_root
  cmd_disable_tun_default || true
  # Sweep our ip rules and routing tables (a fixed range, so cleanup works even
  # if the interface count changed since setup or a link already dropped).
  local p
  for p in $(seq "$RULE_PRIO_BASE" $((RULE_PRIO_BASE + 7))); do
    ip rule del priority "$p" 2>/dev/null || true
  done
  for p in $(seq "$TABLE_BASE" $((TABLE_BASE + 7))); do
    ip route flush table "$p" 2>/dev/null || true
  done
  ip mptcp endpoint flush 2>/dev/null || true
  local vip
  for vip in $(vps_ips 2>/dev/null); do ip route del "$vip" 2>/dev/null || true; done
  ok "Routing/MPTCP state torn down."
}

# ===========================================================================
#  USER commands
# ===========================================================================
SERVICES=(wifi-bond-routes.service wifi-bond-ss.service wifi-bond.service)

cmd_up()      { need_root; systemctl start wifi-bond.service && ok "bond up"; }
cmd_down()    { need_root; systemctl stop "${SERVICES[@]}" 2>/dev/null; ok "bond down"; }
cmd_restart() { cmd_down || true; sleep 1; cmd_up; }
cmd_enable()  { need_root; systemctl enable "${SERVICES[@]}" >/dev/null && ok "enabled at boot"; }
cmd_disable() { need_root; systemctl disable "${SERVICES[@]}" >/dev/null && ok "boot autostart disabled"; }
cmd_logs()    { journalctl -f -u wifi-bond-routes -u wifi-bond-ss -u wifi-bond; }
cmd_mon()     { need_root; echo "Watching MPTCP subflow events (Ctrl-C to stop)..."; ip mptcp monitor; }

cmd_status() {
  echo "${C_B}== services ==${C_0}"
  local s
  for s in "${SERVICES[@]}"; do
    printf '  %-26s %s\n' "$s" "$(systemctl is-active "$s" 2>/dev/null || echo inactive)"
  done

  echo "${C_B}== WiFi links ==${C_0}"
  load_ifaces
  local dev
  if [ "${#IFACES[@]}" -gt 0 ]; then
    for dev in "${IFACES[@]}"; do
      printf '  %-8s ip=%-15s gw=%s\n' "$dev" "$(iface_ip "$dev")" "$(iface_gw "$dev")"
    done
  else
    echo "  (no active WiFi detected)"
  fi

  echo "${C_B}== MPTCP endpoints ==${C_0}"
  ip mptcp endpoint show 2>/dev/null | sed 's/^/  /' || echo "  (none)"
  echo "${C_B}== MPTCP limits ==${C_0}"
  ip mptcp limits show 2>/dev/null | sed 's/^/  /' || true

  echo "${C_B}== active MPTCP sockets (subflows) ==${C_0}"
  if ss -M -i -n 2>/dev/null | grep -q .; then ss -M -i -n 2>/dev/null | sed 's/^/  /'
  else echo "  (no MPTCP sockets right now -- generate traffic, e.g. a download)"; fi

  echo "${C_B}== default route ==${C_0}"
  ip route show default 2>/dev/null | sed 's/^/  /' || true

  echo
  echo "Tip: start a big download, then run '${C_B}sudo wifi-bond bw${C_0}' to see both WiFis carrying traffic."
}

# Sample per-interface (and TUN) throughput over 1 second.
cmd_bw() {
  load_ifaces
  local devs=() d
  [ "${#IFACES[@]}" -gt 0 ] && devs=("${IFACES[@]}")
  devs+=("$TUN_NAME")
  declare -A rx0 tx0
  for d in "${devs[@]}"; do
    rx0[$d]=$(cat "/sys/class/net/$d/statistics/rx_bytes" 2>/dev/null || echo 0)
    tx0[$d]=$(cat "/sys/class/net/$d/statistics/tx_bytes" 2>/dev/null || echo 0)
  done
  sleep 1
  printf '%-10s %12s %12s\n' "iface" "down(Mbit/s)" "up(Mbit/s)"
  for d in "${devs[@]}"; do
    local r1 t1 dr dt
    r1=$(cat "/sys/class/net/$d/statistics/rx_bytes" 2>/dev/null || echo 0)
    t1=$(cat "/sys/class/net/$d/statistics/tx_bytes" 2>/dev/null || echo 0)
    dr=$(awk "BEGIN{printf \"%.1f\", ($r1-${rx0[$d]})*8/1e6}")
    dt=$(awk "BEGIN{printf \"%.1f\", ($t1-${tx0[$d]})*8/1e6}")
    printf '%-10s %12s %12s\n' "$d" "$dr" "$dt"
  done
}

usage() {
  # Print the header doc block (from the title line up to, but not including,
  # the first code line), stripping the leading "# ".
  sed -n '/^# wifi-bond/,/^set -/p' "$0" | sed '/^set -/d; s/^# \{0,1\}//'
}

case "${1:-}" in
  up)        cmd_up ;;
  down)      cmd_down ;;
  restart)   cmd_restart ;;
  enable)    cmd_enable ;;
  disable)   cmd_disable ;;
  status)    cmd_status ;;
  bw)        cmd_bw ;;
  mon)       cmd_mon ;;
  logs)      cmd_logs ;;
  _setup-base)          cmd_setup_base ;;
  _enable-tun-default)  cmd_enable_tun_default ;;
  _disable-tun-default) cmd_disable_tun_default ;;
  _teardown)            cmd_teardown ;;
  ""|-h|--help|help)    usage ;;
  *) die "Unknown command: $1  (try: wifi-bond help)" ;;
esac
