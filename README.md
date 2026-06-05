# two_wifi — bond two WiFi links (two ISPs) into one faster connection

Combine your laptop's **two WiFi connections** (each on a different router/ISP)
into a single, faster pipe using **Multipath TCP (MPTCP)** with your **VPS** as
the aggregation endpoint. A single download can then pull data over *both* WiFi
links at once.

```
        ┌──  WiFi A  (ISP 1)  ──┐
 Laptop ─┤                       ├──►  VPS  ──►  Internet
        └──  WiFi B  (ISP 2)  ──┘
   one MPTCP connection, split into two subflows (one per WiFi);
   the VPS reassembles them, so throughput ≈ link A + link B.
```

## Why a VPS is required

Your two WiFis have **different public IPs** (different ISPs). No trick on the
laptop alone can make a single download faster, because the remote server sends
data to one IP over one path. The fix is to terminate **both** links at a single
machine you control — your VPS — which merges the two subflows back into one
stream and then talks to the wider internet on your behalf.

This is the same idea as [OpenMPTCProuter](https://www.openmptcprouter.com/),
implemented as plain scripts for an existing Pop!_OS laptop + Ubuntu VPS.

## How it works

| Layer | Laptop (Pop!_OS) | VPS (Ubuntu) |
|------|------------------|--------------|
| Kernel | MPTCP on; loose `rp_filter`; BBR | MPTCP on; BBR |
| Path control | one routing table **per WiFi** + `ip rule from <wifi-ip>` + `ip mptcp endpoint … subflow` | — |
| Transport | `sslocal` (shadowsocks) run under **`mptcpize`** so its socket to the VPS is MPTCP and fans out across both WiFis | `ssserver` under **`mptcpize`** so the listener accepts both subflows |
| Capture | **tun2socks** TUN device = default route ⇒ *all* traffic enters the tunnel | NATs the reassembled stream out to the internet |

`mptcpize` (`LD_PRELOAD`) forces MPTCP on the shadowsocks sockets, so this works
regardless of whether the app has native MPTCP support. The per-WiFi policy
routing is what actually pushes the second subflow out the second WiFi.

## Requirements

- **VPS:** Ubuntu, root/sudo, Linux **≥ 5.6** (5.15+ recommended), a public IP,
  and the shadowsocks port open in the cloud firewall/security group.
- **Laptop:** Pop!_OS (NetworkManager), root/sudo, kernel **≥ 5.6**, and **two
  WiFi adapters** each connected to its own network (e.g. built-in + a USB WiFi
  dongle — one radio can't join two networks at once).
- Outbound internet on both machines to fetch `shadowsocks-rust` + `tun2socks`
  release binaries, and `mptcpd` from your package manager.

Check MPTCP support on either box:
```bash
test -f /proc/sys/net/mptcp/enabled && echo "MPTCP available" || echo "no MPTCP"
```

## Install

### 1) On the VPS
```bash
git clone <this-repo> two_wifi && cd two_wifi
sudo ./vps/setup-vps.sh
```
It enables MPTCP/BBR, installs shadowsocks-rust + mptcpize, generates a key,
starts the server, opens the firewall, and **prints a config block** like:

```
VPS_HOST="203.0.113.10"
SS_PORT="8388"
SS_METHOD="2022-blake3-aes-256-gcm"
SS_PASSWORD="…base64…"
```

### 2) On the laptop
```bash
git clone <this-repo> two_wifi && cd two_wifi
cp config.example.env config.env
# paste the 4 lines from the VPS output into config.env
$EDITOR config.env

sudo ./laptop/setup-laptop.sh     # installs deps + the 'wifi-bond' tool
sudo wifi-bond up                 # start the bond
sudo wifi-bond status             # verify
```

> Tip: instead of copy/paste, `scp` the generated `vps/client-config.env` from
> the VPS and merge it into the laptop's `config.env`.

## Verify you're actually bonding

```bash
sudo wifi-bond status     # services up? two MPTCP 'subflow' endpoints listed?
```

Then start a large download (a big file, or `speedtest-cli`) and in another
terminal watch both radios carry traffic at the same time:

```bash
sudo wifi-bond bw         # per-WiFi Mbit/s sampled over 1s — both should be busy
sudo wifi-bond mon        # live MPTCP subflow events (ESTABLISHED on both)
```

A successful result: total speed noticeably higher than either link alone, and
`bw` shows **both** `wlanX` interfaces moving data during a single download.

## Everyday use

```bash
sudo wifi-bond up | down | restart   # control the bond
sudo wifi-bond status                # health + MPTCP + routing
sudo wifi-bond bw                    # per-link throughput (1s sample)
sudo wifi-bond logs                  # follow all three service journals
sudo wifi-bond enable | disable      # start at boot / not
```

Config lives in `/etc/wifi-bond/config.env`; edit then `sudo wifi-bond restart`.

## Tuning & limits (read this)

- **Your speed ceiling is the VPS.** Aggregated throughput can't exceed the
  VPS's own bandwidth, and every byte makes an extra hop through it (added
  latency). Pick a VPS that's network-close to you with generous bandwidth.
- **MPTCP aggregates TCP**, which is most traffic (web, downloads, video). UDP
  (some game/VoIP traffic, QUIC) is still tunneled and works, but rides a single
  path — it gets failover, not bandwidth-stacking.
- **Latency-sensitive apps:** bonding two links with different RTTs can add
  jitter. For a single stream it's usually fine; if a real-time app misbehaves,
  you can exclude it (proxy-only mode) — ask and it's a small change.
- **Asymmetric links:** MPTCP's scheduler handles unequal link speeds fine; the
  faster link simply carries more.
- **MTU:** if you see stalls on large transfers, lower `TUN_MTU` (e.g. 1360) in
  `/etc/wifi-bond/config.env` and `wifi-bond restart`.
- **IPv6:** this setup tunnels IPv4. IPv6 traffic still uses your normal WiFi
  default and is *not* bonded; disable IPv6 on the WiFi connections if you want
  everything to go through the bond.

## Troubleshooting

| Symptom | Check |
|--------|-------|
| Only one subflow ever appears | `ip mptcp endpoint show` should list **both** WiFi IPs as `subflow`. Confirm `ip rule` has a `from <wifi-ip>` per link and each per-WiFi table has its own `default via <gw>`. |
| No connectivity after `up` | `sudo wifi-bond logs`. Most often the VPS port isn't open in the cloud firewall, or `VPS_HOST/SS_PASSWORD` is wrong. |
| Works then dies on reconnect | The NetworkManager dispatcher re-applies routing; verify `/etc/NetworkManager/dispatcher.d/90-wifi-bond` exists and `wifi-bond-routes` is active. |
| DNS broken with tunnel up | DNS defaults to `TUN_DNS=1.1.1.1` (public, reachable through the tunnel). Change it in `/etc/wifi-bond/config.env` + `wifi-bond restart`, or set it empty to leave `/etc/resolv.conf` untouched. |
| `mptcpize: command not found` | Install your distro's `mptcpd` package, then re-run setup. |
| Throughput not higher | You may be VPS-bandwidth-limited; test each WiFi alone vs bonded, and run `wifi-bond bw` during a download to confirm both links are used. |

## Uninstall

```bash
# laptop
sudo ./laptop/uninstall-laptop.sh
# vps
sudo ./vps/uninstall-vps.sh
```

## Layout

```
config.example.env      # copy to config.env (gitignored; holds the VPS creds)
common/lib.sh           # shared install/util helpers (sourced by setup scripts)
vps/setup-vps.sh        # VPS endpoint: MPTCP + shadowsocks server + firewall
vps/uninstall-vps.sh
laptop/setup-laptop.sh  # laptop: deps + systemd units + installs 'wifi-bond'
laptop/bond.sh          # the 'wifi-bond' control tool (self-contained)
laptop/uninstall-laptop.sh
```

## Security notes

This bonds **your own** devices, ISPs, and VPS. All laptop traffic transits the
VPS, so the VPS operator (you) can see it — treat the VPS as trusted
infrastructure, keep it patched, and keep the generated `SS_PASSWORD` secret
(`config.env` and `vps/client-config.env` are gitignored for this reason).
