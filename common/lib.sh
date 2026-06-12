# shellcheck shell=bash
# Shared helpers for the two_wifi setup/uninstall scripts.
# This file is *sourced* by the setup scripts (it is not the runtime control
# script -- that one, laptop/bond.sh, is intentionally self-contained).

# ---- pretty logging -------------------------------------------------------
if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YLW=$'\033[33m'
  C_BLU=$'\033[34m'; C_DIM=$'\033[2m'; C_RST=$'\033[0m'
else
  C_RED=; C_GRN=; C_YLW=; C_BLU=; C_DIM=; C_RST=
fi

log()  { printf '%s[*]%s %s\n' "$C_BLU" "$C_RST" "$*"; }
info() { printf '%s[+]%s %s\n' "$C_GRN" "$C_RST" "$*"; }
warn() { printf '%s[!]%s %s\n' "$C_YLW" "$C_RST" "$*" >&2; }
err()  { printf '%s[x]%s %s\n' "$C_RED" "$C_RST" "$*" >&2; }
die()  { err "$*"; exit 1; }

# ---- small utilities ------------------------------------------------------
has()       { command -v "$1" >/dev/null 2>&1; }
need_root() { [ "$(id -u)" -eq 0 ] || die "This script must be run as root (use sudo)."; }

# Download a URL to a file, retrying with exponential backoff.
dl() { # <url> <dest>
  local url="$1" dest="$2" i delay=2
  for i in 1 2 3 4; do
    if has curl; then
      curl -fsSL --connect-timeout 20 "$url" -o "$dest" && return 0
    elif has wget; then
      wget -q -O "$dest" "$url" && return 0
    else
      die "Need curl or wget to download files."
    fi
    warn "download failed (attempt $i): $url -- retrying in ${delay}s"
    sleep "$delay"; delay=$((delay * 2))
  done
  return 1
}

# Best-effort: latest release tag of a GitHub repo (empty on failure).
gh_latest_tag() { # <owner/repo>
  local repo="$1"
  if has curl; then
    if has jq; then
      curl -fsSL --connect-timeout 20 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | jq -r '.tag_name'
    else
      # Fallback to grep; avoid -m1 to prevent 'curl' write errors (exit 23) in pipefail mode.
      curl -fsSL --connect-timeout 20 "https://api.github.com/repos/${repo}/releases/latest" 2>/dev/null \
        | grep '"tag_name"' | head -n1 | cut -d'"' -f4
    fi
  fi
}

# Map uname -m to the asset arch strings used by our two upstreams.
detect_arch() {
  local m; m="$(uname -m)"
  case "$m" in
    x86_64|amd64)  SS_ARCH="x86_64-unknown-linux-gnu";  T2S_ARCH="linux-amd64" ;;
    aarch64|arm64) SS_ARCH="aarch64-unknown-linux-gnu"; T2S_ARCH="linux-arm64" ;;
    *) die "Unsupported CPU architecture: $m" ;;
  esac
}

# ---- dependency installers -----------------------------------------------

# mptcpize + libmptcpwrap.so (forces MPTCP on any TCP app via LD_PRELOAD).
install_mptcpize() {
  if has mptcpize; then
    info "mptcpize already present"
  else
    log "Installing mptcpd (provides mptcpize) ..."
    if has apt-get; then
      DEBIAN_FRONTEND=noninteractive apt-get update -y >/dev/null 2>&1 || true
      DEBIAN_FRONTEND=noninteractive apt-get install -y mptcpd >/dev/null 2>&1 || true
    fi
    has mptcpize || die "Could not install 'mptcpize'. Install the 'mptcpd' package for your distro, then re-run."
    info "mptcpize installed"
  fi

  # The 'mptcpd' package also auto-enables mptcp.service: a userspace MPTCP
  # path-manager daemon (single-subflow-per-interface + address-advertiser
  # plugins) that drives the SAME kernel endpoint table bond.sh manages by
  # hand. The two fight over it -- flush/re-add races show up as repeated
  # "add_addr: too many addresses or duplicate one" log spam, leave stale
  # endpoints (e.g. a removed interface's dead ifindex) occupying slots, and
  # can silently stop the 2nd WiFi's subflow endpoint from ever registering.
  # mptcpize's LD_PRELOAD shim doesn't need this daemon, so keep it off.
  systemctl disable --now mptcp.service >/dev/null 2>&1 || true
}

# shadowsocks-rust: installs sslocal + ssserver into /usr/local/bin.
install_shadowsocks() {
  if has sslocal && has ssserver; then info "shadowsocks-rust already present"; return 0; fi
  detect_arch
  local tag; tag="${SS_VERSION:-$(gh_latest_tag shadowsocks/shadowsocks-rust)}"
  [ -n "$tag" ] || { warn "GitHub API unreachable; falling back to pinned shadowsocks version"; tag="v1.23.5"; }
  local f="shadowsocks-${tag}.${SS_ARCH}.tar.xz"
  local url="https://github.com/shadowsocks/shadowsocks-rust/releases/download/${tag}/${f}"
  local tmp; tmp="$(mktemp -d)"
  log "Downloading shadowsocks-rust ${tag} (${SS_ARCH}) ..."
  dl "$url" "$tmp/ss.tar.xz" || die "Failed to download shadowsocks-rust from $url"
  tar -xJf "$tmp/ss.tar.xz" -C "$tmp" || die "Failed to extract shadowsocks-rust archive"
  install -m 0755 "$tmp/sslocal"  /usr/local/bin/sslocal  2>/dev/null || true
  install -m 0755 "$tmp/ssserver" /usr/local/bin/ssserver 2>/dev/null || true
  rm -rf "$tmp"
  has ssserver || has sslocal || die "shadowsocks-rust install did not produce expected binaries"
  info "shadowsocks-rust ${tag} installed"
}

# tun2socks (xjasonlyu): transparent TUN -> SOCKS bridge, into /usr/local/bin.
install_tun2socks() {
  if has tun2socks; then info "tun2socks already present"; return 0; fi
  detect_arch
  if ! has unzip && has apt-get; then
    DEBIAN_FRONTEND=noninteractive apt-get install -y unzip >/dev/null 2>&1 || true
  fi
  has unzip || die "Need 'unzip' to install tun2socks."
  local tag; tag="${TUN2SOCKS_VERSION:-$(gh_latest_tag xjasonlyu/tun2socks)}"
  [ -n "$tag" ] || { warn "GitHub API unreachable; falling back to pinned tun2socks version"; tag="v2.6.0"; }
  local f="tun2socks-${T2S_ARCH}.zip"
  local url="https://github.com/xjasonlyu/tun2socks/releases/download/${tag}/${f}"
  local tmp; tmp="$(mktemp -d)"
  log "Downloading tun2socks ${tag} (${T2S_ARCH}) ..."
  dl "$url" "$tmp/t2s.zip" || die "Failed to download tun2socks from $url"
  unzip -o -q "$tmp/t2s.zip" -d "$tmp" || die "Failed to unzip tun2socks"
  local bin; bin="$(find "$tmp" -maxdepth 1 -type f -name 'tun2socks*' | head -n1)"
  [ -n "$bin" ] || die "tun2socks binary not found in archive"
  install -m 0755 "$bin" /usr/local/bin/tun2socks
  rm -rf "$tmp"
  info "tun2socks ${tag} installed"
}

# Enable BBR + fq for better throughput on long/fat aggregated pipes.
enable_bbr() {
  local f=/etc/sysctl.d/90-wifi-bond-bbr.conf
  cat > "$f" <<'EOF'
# Better congestion control for high-bandwidth aggregated links (two_wifi)
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
EOF
  sysctl -p "$f" >/dev/null 2>&1 || true
}
