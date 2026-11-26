Bypass-Blocking-Tool

<p align="center">
  <b>Root Network Utility for Android</b><br>
  <sub>Version 3.0 · Termux · Root Required</sub>
</p><p align="center">
  <img src="https://img.shields.io/badge/Version-3.0-blue?style=for-the-badge">
  <img src="https://img.shields.io/badge/Platform-Android-green?style=for-the-badge">
  <img src="https://img.shields.io/badge/Environment-Termux-black?style=for-the-badge">
  <img src="https://img.shields.io/badge/Root-Required-orange?style=for-the-badge">
</p>---

Overview

Bypass-Blocking-Tool is an Android root utility designed to manage network components, connectivity configurations, and network diagnostics through a unified command-line interface.

The project operates through Termux and requires root access.

Features

- Modular network component management
- Independent component configuration
- Network status monitoring
- System diagnostics
- Logging and troubleshooting
- Configuration management
- Cleanup and restoration support
- Root integration
- Termux compatibility

Components

Component| Technology
Network Engine| "sing-box"
Core Engine| "Xray-core"
Network Component| "ByeDPI / ciadpi"
Userspace Networking| "wireproxy"
Network Account| "Cloudflare WARP"
VPN App Support| Any VPN app (Mysterium by default)
Shell Interface| Shell Scripts
Android Integration| Root / Termux

---

Requirements

- Android device
- Root access
- Termux
- Internet connection
- Required system utilities ("curl", "unzip", "clang", "make")

---
Setup & Usage (Termux)

Requires a rooted Android device and Termux.

### 1. Install (One-time setup)

Run this single command in Termux:

```sh
pkg install -y curl unzip clang make && mkdir -p ~/unblocker && cd ~/unblocker && for f in unblock.sh start.sh stop.sh; do curl -fsSLO "https://raw.githubusercontent.com/slimanabumrahell/Bypass-Blocking-Tool/main/$f"; done && su -c "cp $PWD/unblock.sh /data/local/tmp/unblock.sh && chmod 755 /data/local/tmp/unblock.sh && sh /data/local/tmp/unblock.sh install"
```

The installer sets up every component: "sing-box", "Xray-core", "wireproxy", "ByeDPI" (compiled once on the phone) and a free Cloudflare WARP account.

Install or repair a single component:

```sh
su -c 'sh /data/local/tmp/unblock.sh install singbox'
su -c 'sh /data/local/tmp/unblock.sh install xray'
su -c 'sh /data/local/tmp/unblock.sh install byedpi'
su -c 'sh /data/local/tmp/unblock.sh install wireproxy'
su -c 'sh /data/local/tmp/unblock.sh install warp'
```

### 2. WARP Only (Start / Stop)

- **Start WARP:**
```sh
su -c 'sh /data/local/tmp/unblock.sh warp on'
```
- **Stop WARP:**
```sh
su -c 'sh /data/local/tmp/unblock.sh warp off'
```

### 3. ByeDPI Anti-DPI (Start / Stop)

Bypasses ISP site blocking locally via ByeDPI packet fragmentation:
- **Start DPI Bypass:**
```sh
su -c 'sh /data/local/tmp/unblock.sh dpi on'
```
- **Stop DPI Bypass:**
```sh
su -c 'sh /data/local/tmp/unblock.sh dpi off'
```

Custom ByeDPI options (default: `--disorder 1 --auto=torst --tlsrec 1+s`):
```sh
su -c "DPI_ARGS='--split 1 --disorder 3+s --auto=torst --tlsrec 1+s' sh /data/local/tmp/unblock.sh dpi on"
```

### 4. WARP + Proxy Together (Start / Stop)

Traffic path: `device -> WARP -> proxy -> internet`.

- **Configure & Start Proxy + WARP:**
```sh
su -c 'sh /data/local/tmp/unblock.sh proxy set'
su -c 'sh /data/local/tmp/unblock.sh proxy on'
```
- **Stop Both:**
```sh
su -c 'sh /data/local/tmp/unblock.sh proxy off'
```

### 5. Xray-core (Start / Stop)

Traffic path: `device -> Xray-core -> your server -> internet`.

Supports `vless://`, `vmess://`, `trojan://` and `ss://` links (TCP, WebSocket, gRPC, HTTPUpgrade, XHTTP, TLS, REALITY), or your own Xray `.json` config.

- **Save your server link:**
```sh
su -c 'sh /data/local/tmp/unblock.sh xray set'
```
- **Start Xray:**
```sh
su -c 'sh /data/local/tmp/unblock.sh xray on'
```
- **Stop Xray:**
```sh
su -c 'sh /data/local/tmp/unblock.sh xray off'
```

### 6. wireproxy (Start / Stop)

WARP through a userspace WireGuard client: `device -> wireproxy -> WARP -> internet`.

- **Start wireproxy:**
```sh
su -c 'sh /data/local/tmp/unblock.sh wireproxy on'
```
- **Stop wireproxy:**
```sh
su -c 'sh /data/local/tmp/unblock.sh wireproxy off'
```

### 7. VPN App over WARP (Start / Stop)

Runs WARP first, then opens your VPN app (default: Mysterium) so that the app connects through WARP: `VPN app -> WARP -> internet`.

Only the VPN app's traffic is sent into WARP, so the other apps keep using the VPN normally.

- **Choose the VPN app (one-time, default is Mysterium):**
```sh
su -c 'sh /data/local/tmp/unblock.sh vpn set'
```
- **Start WARP + open the VPN app:**
```sh
su -c 'sh /data/local/tmp/unblock.sh vpn on'
```
Then press CONNECT inside the VPN app.

- **Stop (disconnect the VPN app first):**
```sh
su -c 'sh /data/local/tmp/unblock.sh vpn off'
```

The VPN app must be disconnected when you run `vpn on` (WARP has to start before the VPN). Use `VPN_STOP_APP=1` to also close the app on `vpn off`.

### 8. Stop Everything / Status / Diagnostics

```sh
su -c 'sh /data/local/tmp/unblock.sh stop'
su -c 'sh /data/local/tmp/unblock.sh status'
su -c 'sh /data/local/tmp/unblock.sh logs'
su -c 'sh /data/local/tmp/unblock.sh doctor'
```

`stop` also repairs a crashed tunnel and restores Private DNS and IPv6.

### 9. Shortcuts and Autostart

```sh
sh start.sh warp        # or: dpi | xray | wireproxy | vpn | proxy | all
sh stop.sh
su -c 'sh /data/local/tmp/unblock.sh autostart on dpi'
su -c 'sh /data/local/tmp/unblock.sh autostart off'
```

Autostart needs Magisk, KernelSU or APatch.

### 10. Options (environment variables)

Variable| Purpose
`GH_MIRROR`| Prefix put in front of every GitHub link (when GitHub is blocked)
`DPI_ARGS`| ByeDPI options
`XRAY_LINK` / `XRAY_CONFIG`| Xray server link / own config file
`WARP_ENDPOINT` / `WARP_PORT`| Pin a WARP endpoint (disables the automatic search)
`TUN_STACK`| `system` (default) or `gvisor`
`PRIVATE_DNS=keep`| Do not touch Android Private DNS
`BLOCK_IPV6=0`| Do not block IPv6
`BYEDPI_BIN` / `BYEDPI_URL`| Use a ready ciadpi binary instead of compiling it
`VPN_PKG`| Package name of the VPN app (default `network.mysterium.vpn`)
`VPN_STOP_APP=1`| Also close the VPN app on `vpn off`
`KEEP_ON_FAIL=1`| Keep a failed tunnel for debugging

Persistent settings can also be written to `/data/adb/unblock.conf`.

---

License

Distributed under the MIT License.

See the "LICENSE" file for details.

---

<p align="center">
  <b>Bypass-Blocking-Tool · v3.0</b><br>
  <sub>Android · Termux · Root Network Utility</sub>
</p>
