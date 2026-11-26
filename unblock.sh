#!/system/bin/sh
# Root Network Unblocker v3.0 - sing-box + Xray-core + ByeDPI + wireproxy + Cloudflare WARP for rooted Android
# Path: /data/local/tmp/unblock.sh
#
# Modes:    warp      = device -> WARP -> internet                 (sing-box, built-in WireGuard)
#           proxy     = device -> proxy -> internet                (socks5 / socks4 / http / https)
#           all       = device -> WARP -> proxy -> internet
#           dpi       = device -> ByeDPI -> internet               (local anti-DPI, no server needed)
#           xray      = device -> Xray-core -> your server         (vless / vmess / trojan / shadowsocks link)
#           wireproxy = device -> wireproxy (WARP, userspace) -> internet
#           vpn       = VPN app (e.g. Mysterium) -> WARP -> internet   (WARP starts first, then the VPN app is launched)
#
# Commands: install [all|singbox|xray|byedpi|wireproxy|warp] | start [--no-ask] | stop | restart
#           status | logs | doctor | renew
#           warp  on|off|status
#           proxy on|off|set|clear|status
#           all   on|off|status
#           dpi   on|off|status
#           xray  on|off|set|clear|status
#           wireproxy on|off|status
#           vpn   on|off|set|status
#           autostart on [mode]|off | uninstall | version | help
#
# Written for Android's mksh (/system/bin/sh): no bashisms, no "local", no awk.

VERSION="3.0"

export PATH="$PATH:/system/bin:/system/xbin:/data/data/com.termux/files/usr/bin"

SELF="/data/local/tmp/unblock.sh"
WORK_DIR="/data/local/tmp/unblocker"
SINGBOX_BIN="$WORK_DIR/sing-box"
XRAY_BIN="$WORK_DIR/xray"
DPI_BIN="$WORK_DIR/ciadpi"
WP_BIN="$WORK_DIR/wireproxy"
CONFIG_FILE="$WORK_DIR/config.json"
XRAY_CONF_OUT="$WORK_DIR/xray.json"
WP_CONF_OUT="$WORK_DIR/wireproxy.conf"
PID_FILE="$WORK_DIR/singbox.pid"
HELPER_PID_FILE="$WORK_DIR/helper.pid"
LOG_FILE="$WORK_DIR/sing-box.log"
HELPER_LOG="$WORK_DIR/helper.log"
STATE_FILE="$WORK_DIR/state.env"
ACTIVE_PROXY_FILE="$WORK_DIR/active.proxy"
MODE_FILE="$WORK_DIR/active.mode"
WARP_OK_FILE="$WORK_DIR/warp.ok"
CRED_FILE="/data/adb/warp.conf"
OLD_CRED_FILE="$WORK_DIR/warp_creds.env"
USER_CONF="/data/adb/unblock.conf"
PKG_LIST="/data/system/packages.list"     # Android keeps every installed app here: "package uid ..."
BOOT_HOOK="/data/adb/service.d/99-unblock.sh"
V6_CHAIN="UNBLOCK_V6"

GREEN='\033[0;32m'; RED='\033[0;31m'; YELLOW='\033[1;33m'; CYAN='\033[0;36m'; NC='\033[0m'

say()  { printf '%b\n' "$*"; }
info() { say "${CYAN}[*] $*${NC}"; }
warn() { say "${YELLOW}[!] $*${NC}"; }
ok()   { say "${GREEN}[+] $*${NC}"; }

# While a start is in progress, any fatal error first puts the phone's network back.
STARTING=""
die() {
  say "${RED}[x] $*${NC}"
  if [ -n "$STARTING" ]; then
    STARTING=""
    emergency_restore
    say "${YELLOW}[!] Network restored to previous settings.${NC}"
  fi
  exit 1
}

# ---------------------------------------------------------------- helpers

is_running() { [ -f "$PID_FILE" ] && kill -0 "$(cat "$PID_FILE" 2>/dev/null)" 2>/dev/null; }

# warp | proxy | both | dpi | xray | wireproxy  (empty when nothing is running)
current_mode() { is_running && cat "$MODE_FILE" 2>/dev/null; }

need_curl() { command -v curl >/dev/null 2>&1 || die "curl not found. In Termux run: pkg install curl"; }

json_esc() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

# Optional persistent settings (/data/adb/unblock.conf). Command-line env wins.
CONF_VARS="PROXY_TYPE PROXY_IP PROXY_PORT PROXY_USER PROXY_PASS PROXY_SNI PROXY_INSECURE WARP_ENDPOINT WARP_PORT TUN_STACK SB_VER BLOCK_IPV6 HIDE_PASS PRIVATE_DNS KEEP_ON_FAIL DNS_TRIES XRAY_LINK XRAY_CONFIG XRAY_PORT XRAY_VER DPI_ARGS DPI_PORT DPI_TEST_URL WP_PORT WP_VER BYEDPI_REF BYEDPI_URL BYEDPI_BIN SB_URL XRAY_URL WP_URL GH_MIRROR DOH_URL VPN_PKG VPN_UID VPN_STOP_APP SB_LOG"
load_user_conf() {
  [ -f "$USER_CONF" ] || return 0
  for v in $CONF_VARS; do
    eval "cli_$v=\"\$$v\""
  done
  . "$USER_CONF"
  for v in $CONF_VARS; do
    eval "[ -n \"\$cli_$v\" ] && $v=\"\$cli_$v\""
  done
}

# ---------------------------------------------------------------- interactive helpers

# ask VAR "prompt"          -> read a line into VAR
ask() {
  printf '%b' "${CYAN}$2${NC}"
  read -r _a || die "Input closed."
  _a=$(printf '%s' "$_a" | tr -d '\r')      # Termux/su can add a hidden CR
  eval "$1=\$_a"
}

# ask_secret VAR "prompt"   -> read a password.
# "stty -echo" freezes under "su -c" on many devices (SIGTTOU), so the password is
# visible while typing by default. Do not share screenshots of this step.
# Hidden input is optional: HIDE_PASS=1 (uses stty on /dev/tty with SIGTTOU ignored).
ask_secret() {
  if [ "$HIDE_PASS" = "1" ] && [ -r /dev/tty ]; then
    printf '%b' "${CYAN}$2${NC}"
    ( trap '' TTOU; stty -echo </dev/tty ) 2>/dev/null
    read -r _a </dev/tty || _a=""
    ( trap '' TTOU; stty echo </dev/tty ) 2>/dev/null
    printf '\n'
  else
    ask _a "$2(visible) "
  fi
  _a=$(printf '%s' "$_a" | tr -d '\r')
  eval "$1=\$_a"
}

# confirm "prompt" Y|N      -> returns 0 for yes
confirm() {
  while :; do
    if [ "$2" = "Y" ]; then printf '%b' "${CYAN}$1 [Y/n]: ${NC}"; else printf '%b' "${CYAN}$1 [y/N]: ${NC}"; fi
    read -r _a || die "Input closed."
    _a=$(printf '%s' "$_a" | tr -d '\r')
    [ -n "$_a" ] || _a="$2"
    case "$_a" in
      y|Y|yes|YES) return 0 ;;
      n|N|no|NO)   return 1 ;;
    esac
  done
}

is_ip()      { printf '%s' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$'; }
valid_host() { printf '%s' "$1" | grep -Eq '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$'; }
valid_port() { printf '%s' "$1" | grep -Eq '^[0-9]{1,5}$' && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }

# single-quote a value so it can be safely sourced from the config file
sq() { printf "'%s'" "$(printf '%s' "$1" | sed "s/'/'\\\\''/g")"; }

proxy_summary() {
  S="$PROXY_TYPE://$PROXY_IP:$PROXY_PORT"
  [ -n "$PROXY_USER" ] && S="$S (user: $PROXY_USER)"
  printf '%s' "$S"
}

clear_proxy_vars() { PROXY_TYPE=""; PROXY_IP=""; PROXY_PORT=""; PROXY_USER=""; PROXY_PASS=""; }

# ---- proxy wizard: type -> ip -> port -> optional user/pass
proxy_wizard() {
  say "${CYAN}--- Proxy setup ---${NC}"
  say "  1) socks5"
  say "  2) socks4"
  say "  3) http"
  say "  4) https"
  while :; do
    ask _c "Proxy type [1-4] (default 1): "
    case "$_c" in
      ""|1|socks5) PROXY_TYPE=socks5; break ;;
      2|socks4)    PROXY_TYPE=socks4; break ;;
      3|http)      PROXY_TYPE=http;   break ;;
      4|https)     PROXY_TYPE=https;  break ;;
      *) warn "Please choose 1, 2, 3 or 4." ;;
    esac
  done
  while :; do
    ask PROXY_IP "Proxy IP / host: "
    valid_host "$PROXY_IP" && break
    warn "Invalid IP / host."
  done
  while :; do
    ask PROXY_PORT "Proxy port: "
    valid_port "$PROXY_PORT" && break
    warn "Port must be a number between 1 and 65535."
  done
  PROXY_PASS=""
  ask PROXY_USER "Username (press Enter if none): "
  if [ -n "$PROXY_USER" ]; then
    if [ "$PROXY_TYPE" = "socks4" ]; then
      warn "SOCKS4 has no password support - only the user id is sent."
    else
      ask_secret PROXY_PASS "Password (press Enter if none): "
    fi
  fi
}

# ---- persistent settings file: delete / add lines (other settings are kept)
# conf_del 'NAME1|NAME2'   conf_put NAME value
conf_del() {
  [ -f "$USER_CONF" ] || return 0
  ( umask 077
    grep -Ev "^[[:space:]]*($1)=" "$USER_CONF" > "$USER_CONF.tmp"
    cat "$USER_CONF.tmp" > "$USER_CONF"
    rm -f "$USER_CONF.tmp" )
}

conf_put() {
  mkdir -p "$(dirname "$USER_CONF")"
  ( umask 077; printf '%s=%s\n' "$1" "$(sq "$2")" >> "$USER_CONF" )
  chmod 600 "$USER_CONF" 2>/dev/null
}

remove_proxy_conf() { conf_del 'PROXY_(TYPE|IP|PORT|USER|PASS)'; }

save_proxy_conf() {
  remove_proxy_conf
  conf_put PROXY_TYPE "$PROXY_TYPE"
  conf_put PROXY_IP   "$PROXY_IP"
  conf_put PROXY_PORT "$PROXY_PORT"
  [ -n "$PROXY_USER" ] && conf_put PROXY_USER "$PROXY_USER"
  [ -n "$PROXY_PASS" ] && conf_put PROXY_PASS "$PROXY_PASS"
  return 0
}

# Questions shown by plain "start" (auto mode; only on an interactive terminal and without --no-ask)
maybe_ask_proxy() {
  [ -n "$NOASK" ] && return 0
  [ -n "$PROXY_EXPLICIT" ] && return 0
  [ -t 0 ] || return 0
  if [ -n "$PROXY_IP" ]; then
    say "${CYAN}Saved proxy:${NC} $(proxy_summary)"
    say "  1) Use it"
    say "  2) Change it"
    say "  3) No proxy this time"
    ask _c "Choice [1]: "
    case "$_c" in
      2) proxy_wizard
         confirm "Save this proxy for next time?" Y && { save_proxy_conf; ok "Proxy saved."; } ;;
      3) clear_proxy_vars ;;
    esac
  else
    if confirm "Do you want to use a proxy (socks5 / socks4 / http / https)?" N; then
      proxy_wizard
      confirm "Save this proxy for next time?" Y && { save_proxy_conf; ok "Proxy saved."; }
    fi
  fi
}

# Used by the "proxy" and "all" modes: a proxy is required
ensure_proxy() {
  if [ -z "$PROXY_IP" ] || [ -z "$PROXY_PORT" ]; then
    [ -t 0 ] || die "No proxy saved. Run: su -c 'sh $SELF proxy set'"
    warn "No proxy saved yet - let's set one up."
    proxy_wizard
    confirm "Save this proxy for next time?" Y && { save_proxy_conf; ok "Proxy saved."; }
  fi
}

# ---------------------------------------------------------------- install (sing-box, Xray-core, ByeDPI, wireproxy, WARP account)

DEFAULT_DPI_ARGS="--disorder 1 --auto=torst --tlsrec 1+s"

# GH_MIRROR (optional): a prefix put in front of every GitHub URL, for networks where GitHub is blocked.
gh() { printf '%s%s' "$GH_MIRROR" "$1"; }

detect_arch() {
  case "$(uname -m)" in
    aarch64|arm64)     ARCH="arm64" ;;
    armv7*|armv8l|arm) ARCH="armv7" ;;
    x86_64)            ARCH="amd64" ;;
    i686|i386)         ARCH="386" ;;
    *) die "Unsupported architecture: $(uname -m)" ;;
  esac
}

# fetch URL OUTFILE
fetch() { curl -fL --retry 3 --connect-timeout 15 -o "$2" "$1"; }

unzip_cmd() {
  if command -v unzip >/dev/null 2>&1; then unzip "$@"
  elif command -v busybox >/dev/null 2>&1; then busybox unzip "$@"
  else return 127; fi
}

download_singbox() {
  need_curl; detect_arch
  mkdir -p "$WORK_DIR" && chmod 700 "$WORK_DIR"
  URL="${SB_URL:-$(gh "https://github.com/SagerNet/sing-box/releases/download/v${SB_VER}/sing-box-${SB_VER}-android-${ARCH}.tar.gz")}"
  info "Downloading sing-box ${SB_VER} (${ARCH})..."
  fetch "$URL" "$WORK_DIR/sb.tar.gz" || die "sing-box download failed. Check internet, or set SB_URL=<mirror link> / GH_MIRROR=<prefix>."
  tar -xzf "$WORK_DIR/sb.tar.gz" -C "$WORK_DIR" || die "sing-box extraction failed."
  mv "$WORK_DIR"/sing-box-*/sing-box "$SINGBOX_BIN" 2>/dev/null || die "sing-box binary not found in archive."
  rm -rf "$WORK_DIR"/sing-box-* "$WORK_DIR/sb.tar.gz"
  chmod 755 "$SINGBOX_BIN"
  "$SINGBOX_BIN" version >/dev/null 2>&1 || die "Downloaded sing-box does not run on this device."
  ok "sing-box installed: $("$SINGBOX_BIN" version 2>/dev/null | head -n1)"
}

download_xray() {
  need_curl; detect_arch
  mkdir -p "$WORK_DIR" && chmod 700 "$WORK_DIR"
  case "$ARCH" in
    arm64) XNAMES="Xray-android-arm64-v8a.zip Xray-linux-arm64-v8a.zip" ;;
    armv7) XNAMES="Xray-linux-arm32-v7a.zip" ;;
    amd64) XNAMES="Xray-android-amd64.zip Xray-linux-64.zip" ;;
    386)   XNAMES="Xray-linux-32.zip" ;;
  esac
  if [ -n "$XRAY_VER" ]; then XBASE="https://github.com/XTLS/Xray-core/releases/download/v${XRAY_VER#v}"
  else XBASE="https://github.com/XTLS/Xray-core/releases/latest/download"; fi
  rm -f "$WORK_DIR/xray.zip"
  _got=""
  if [ -n "$XRAY_URL" ]; then
    info "Downloading Xray-core from XRAY_URL..."
    fetch "$XRAY_URL" "$WORK_DIR/xray.zip" && _got=1
  else
    for _n in $XNAMES; do
      info "Downloading Xray-core ($_n)..."
      fetch "$(gh "$XBASE/$_n")" "$WORK_DIR/xray.zip" && { _got=1; break; }
    done
  fi
  [ -n "$_got" ] || { warn "Xray-core download failed. Check internet, or set XRAY_URL=<zip link> / GH_MIRROR=<prefix>."; return 1; }
  rm -rf "$WORK_DIR/xray.tmp"; mkdir -p "$WORK_DIR/xray.tmp"
  unzip_cmd -o -q "$WORK_DIR/xray.zip" xray -d "$WORK_DIR/xray.tmp" 2>/dev/null \
    || unzip_cmd -o "$WORK_DIR/xray.zip" xray -d "$WORK_DIR/xray.tmp" >/dev/null 2>&1 \
    || { warn "Could not unzip Xray-core (install unzip: pkg install unzip)."; rm -rf "$WORK_DIR/xray.tmp" "$WORK_DIR/xray.zip"; return 1; }
  [ -f "$WORK_DIR/xray.tmp/xray" ] || { warn "xray binary not found in the archive."; rm -rf "$WORK_DIR/xray.tmp" "$WORK_DIR/xray.zip"; return 1; }
  mv "$WORK_DIR/xray.tmp/xray" "$XRAY_BIN"
  rm -rf "$WORK_DIR/xray.tmp" "$WORK_DIR/xray.zip"
  chmod 755 "$XRAY_BIN"
  "$XRAY_BIN" version >/dev/null 2>&1 || { warn "Downloaded Xray-core does not run on this device."; rm -f "$XRAY_BIN"; return 1; }
  ok "Xray-core installed: $("$XRAY_BIN" version 2>/dev/null | head -n1)"
}

download_wireproxy() {
  need_curl; detect_arch
  mkdir -p "$WORK_DIR" && chmod 700 "$WORK_DIR"
  case "$ARCH" in
    arm64) WN="wireproxy_linux_arm64.tar.gz" ;;
    armv7) WN="wireproxy_linux_arm.tar.gz" ;;
    amd64) WN="wireproxy_linux_amd64.tar.gz" ;;
    386)   WN="wireproxy_linux_386.tar.gz" ;;
  esac
  URL="${WP_URL:-$(gh "https://github.com/pufferffish/wireproxy/releases/download/v${WP_VER}/$WN")}"
  info "Downloading wireproxy ${WP_VER} ($WN)..."
  fetch "$URL" "$WORK_DIR/wp.tar.gz" || { warn "wireproxy download failed. Check internet, or set WP_URL=<tar.gz link> / GH_MIRROR=<prefix>."; rm -f "$WORK_DIR/wp.tar.gz"; return 1; }
  rm -rf "$WORK_DIR/wp.tmp"; mkdir -p "$WORK_DIR/wp.tmp"
  tar -xzf "$WORK_DIR/wp.tar.gz" -C "$WORK_DIR/wp.tmp" 2>/dev/null || { warn "wireproxy extraction failed."; rm -rf "$WORK_DIR/wp.tmp" "$WORK_DIR/wp.tar.gz"; return 1; }
  _f=$(find "$WORK_DIR/wp.tmp" -type f -name wireproxy 2>/dev/null | head -n1)
  [ -n "$_f" ] || { warn "wireproxy binary not found in the archive."; rm -rf "$WORK_DIR/wp.tmp" "$WORK_DIR/wp.tar.gz"; return 1; }
  mv "$_f" "$WP_BIN"
  rm -rf "$WORK_DIR/wp.tmp" "$WORK_DIR/wp.tar.gz"
  chmod 755 "$WP_BIN"
  "$WP_BIN" -v >/dev/null 2>&1; [ $? -lt 126 ] || { warn "Downloaded wireproxy does not run on this device."; rm -f "$WP_BIN"; return 1; }
  ok "wireproxy installed: $WP_VER"
}

# ByeDPI ships no Android binary, so it is compiled once on the phone (needs: pkg install clang make).
# Alternatives: BYEDPI_BIN=/path/to/ciadpi  or  BYEDPI_URL=<tar.gz containing ciadpi>
install_byedpi() {
  mkdir -p "$WORK_DIR" && chmod 700 "$WORK_DIR"
  if [ -n "$BYEDPI_BIN" ]; then
    [ -f "$BYEDPI_BIN" ] || { warn "BYEDPI_BIN file not found: $BYEDPI_BIN"; return 1; }
    cp "$BYEDPI_BIN" "$DPI_BIN" && chmod 755 "$DPI_BIN"
  elif [ -n "$BYEDPI_URL" ]; then
    need_curl
    rm -rf "$WORK_DIR/dpi.tmp"; mkdir -p "$WORK_DIR/dpi.tmp"
    info "Downloading ByeDPI from BYEDPI_URL..."
    fetch "$BYEDPI_URL" "$WORK_DIR/dpi.tar.gz" && tar -xzf "$WORK_DIR/dpi.tar.gz" -C "$WORK_DIR/dpi.tmp" 2>/dev/null \
      || { warn "ByeDPI download / extraction failed."; rm -rf "$WORK_DIR/dpi.tmp" "$WORK_DIR/dpi.tar.gz"; return 1; }
    _f=$(find "$WORK_DIR/dpi.tmp" -type f -name ciadpi 2>/dev/null | head -n1)
    [ -n "$_f" ] || { warn "ciadpi not found in the archive."; rm -rf "$WORK_DIR/dpi.tmp" "$WORK_DIR/dpi.tar.gz"; return 1; }
    mv "$_f" "$DPI_BIN"; chmod 755 "$DPI_BIN"
    rm -rf "$WORK_DIR/dpi.tmp" "$WORK_DIR/dpi.tar.gz"
  elif command -v ciadpi >/dev/null 2>&1; then
    cp "$(command -v ciadpi)" "$DPI_BIN" && chmod 755 "$DPI_BIN"
    info "Using the ciadpi found in PATH."
  else
    need_curl
    _cc=""
    for _c in clang gcc cc; do command -v "$_c" >/dev/null 2>&1 && { _cc="$_c"; break; }; done
    if [ -z "$_cc" ] || ! command -v make >/dev/null 2>&1; then
      warn "ByeDPI is built on the phone, but no compiler was found."
      warn "In Termux run:  pkg install -y clang make   and then:  su -c 'sh $SELF install byedpi'"
      return 1
    fi
    _ref="${BYEDPI_REF:-main}"
    _b="$WORK_DIR/byedpi.build"
    rm -rf "$_b"; mkdir -p "$_b"
    info "Downloading ByeDPI source ($_ref)..."
    fetch "$(gh "https://github.com/hufrea/byedpi/archive/refs/heads/$_ref.tar.gz")" "$_b/src.tar.gz" \
      || fetch "$(gh "https://github.com/hufrea/byedpi/archive/refs/tags/$_ref.tar.gz")" "$_b/src.tar.gz" \
      || { warn "ByeDPI source download failed. Set GH_MIRROR=<prefix> or BYEDPI_URL / BYEDPI_BIN."; rm -rf "$_b"; return 1; }
    tar -xzf "$_b/src.tar.gz" -C "$_b" 2>/dev/null || { warn "ByeDPI source extraction failed."; rm -rf "$_b"; return 1; }
    _d=$(ls -d "$_b"/byedpi-*/ 2>/dev/null | head -n1)
    [ -n "$_d" ] && [ -f "${_d}Makefile" ] || { warn "ByeDPI source layout not recognised."; rm -rf "$_b"; return 1; }
    info "Compiling ByeDPI with $_cc (one-time, ~1 minute)..."
    ( cd "$_d" && TMPDIR="$_b" make CC="$_cc" >"$_b/make.log" 2>&1 )
    if [ ! -f "${_d}ciadpi" ]; then
      warn "ByeDPI build failed. Last lines:"; tail -n 8 "$_b/make.log" 2>/dev/null
      rm -rf "$_b"; return 1
    fi
    cp "${_d}ciadpi" "$DPI_BIN"; chmod 755 "$DPI_BIN"
    rm -rf "$_b"
  fi
  "$DPI_BIN" --help >/dev/null 2>&1; [ $? -lt 126 ] || { warn "ciadpi does not run on this device."; rm -f "$DPI_BIN"; return 1; }
  ok "ByeDPI installed: $DPI_BIN"
}

register_warp() {
  need_curl
  [ -x "$SINGBOX_BIN" ] || die "sing-box is needed to create the WARP keys. Run: su -c 'sh $SELF install singbox'"
  KEYS=$("$SINGBOX_BIN" generate wg-keypair 2>/dev/null)
  PRIV_KEY=$(printf '%s\n' "$KEYS" | sed -n 's/^PrivateKey:[[:space:]]*//p')
  PUB_KEY=$(printf '%s\n' "$KEYS" | sed -n 's/^PublicKey:[[:space:]]*//p')
  [ -n "$PRIV_KEY" ] && [ -n "$PUB_KEY" ] || die "Key generation failed."

  info "Registering a free Cloudflare WARP account..."
  TOS=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  BODY="{\"key\":\"$PUB_KEY\",\"install_id\":\"\",\"fcm_token\":\"\",\"tos\":\"$TOS\",\"type\":\"Android\",\"model\":\"PC\",\"locale\":\"en_US\"}"

  CLIENT_IPV4=""
  for V in v0a1922 v0a2158; do
    RES=$(curl -s --connect-timeout 10 --max-time 30 -X POST "https://api.cloudflareclient.com/$V/reg" \
      -H "Content-Type: application/json" \
      -H "User-Agent: okhttp/3.12.1" \
      -H "CF-Client-Version: a-6.3-1922" \
      -d "$BODY")
    CLIENT_IPV4=$(printf '%s' "$RES" | grep -o '"v4":"172\.[^"]*"' | head -n1 | cut -d'"' -f4)
    [ -n "$CLIENT_IPV4" ] && break
  done
  [ -n "$CLIENT_IPV4" ] || die "WARP registration failed (API unreachable or rate-limited). Try again later (or use Wi-Fi / another network)."

  PEER_PUB=$(printf '%s' "$RES" | grep -o '"public_key":"[^"]*"' | head -n1 | cut -d'"' -f4)
  CLIENT_ID=$(printf '%s' "$RES" | grep -o '"client_id":"[^"]*"' | head -n1 | cut -d'"' -f4)
  [ -n "$PEER_PUB" ] || die "Could not read WARP peer key from API response."

  # "reserved" bytes = first 3 bytes of client_id (needed on some networks)
  RESERVED=""
  if [ -n "$CLIENT_ID" ]; then
    R=$(printf '%s' "$CLIENT_ID" | base64 -d 2>/dev/null | od -An -tu1 2>/dev/null | tr -s ' ' ',' | sed 's/^,//; s/,$//')
    printf '%s' "$R" | grep -Eq '^[0-9]+,[0-9]+,[0-9]+$' && RESERVED="$R"
  fi

  mkdir -p "$(dirname "$CRED_FILE")"
  ( umask 077
    cat > "$CRED_FILE" <<EOF
PRIV_KEY="$PRIV_KEY"
CLIENT_IPV4="$CLIENT_IPV4"
PEER_PUB="$PEER_PUB"
RESERVED="$RESERVED"
EOF
  )
  chmod 600 "$CRED_FILE"
  ok "WARP account saved to $CRED_FILE (IP: $CLIENT_IPV4)"
}

migrate_creds() {
  if [ ! -f "$CRED_FILE" ] && [ -f "$OLD_CRED_FILE" ]; then
    mkdir -p "$(dirname "$CRED_FILE")"; cp "$OLD_CRED_FILE" "$CRED_FILE"; chmod 600 "$CRED_FILE"
    ok "Migrated old credentials to $CRED_FILE"
  fi
}

# install [all|singbox|xray|byedpi|wireproxy|warp]
install_cmd() {
  _what="${1:-all}"
  mkdir -p "$WORK_DIR" && chmod 700 "$WORK_DIR"
  info "Installing Root Network Unblocker v$VERSION ($_what)..."
  case "$_what" in
    all|"")
      [ -x "$SINGBOX_BIN" ] && [ -z "$FORCE" ] || download_singbox
      migrate_creds
      [ -f "$CRED_FILE" ] || register_warp
      if [ ! -x "$XRAY_BIN" ] || [ -n "$FORCE" ]; then download_xray || warn "Xray-core NOT installed - 'xray on' will not work until: su -c 'sh $SELF install xray'"; fi
      if [ ! -x "$WP_BIN" ] || [ -n "$FORCE" ]; then download_wireproxy || warn "wireproxy NOT installed - retry: su -c 'sh $SELF install wireproxy'"; fi
      if [ ! -x "$DPI_BIN" ] || [ -n "$FORCE" ]; then install_byedpi || warn "ByeDPI NOT installed - 'dpi on' will not work until: su -c 'sh $SELF install byedpi'"; fi
      ;;
    singbox|sing-box) download_singbox ;;
    xray)             download_xray || die "Xray-core installation failed." ;;
    byedpi|dpi)       install_byedpi || die "ByeDPI installation failed." ;;
    wireproxy|wp)     download_wireproxy || die "wireproxy installation failed." ;;
    warp)             migrate_creds
                      if [ -f "$CRED_FILE" ] && [ -z "$FORCE" ]; then ok "WARP account already exists (use 'renew' to create a new one)."; else register_warp; fi ;;
    *) die "Usage: install [all|singbox|xray|byedpi|wireproxy|warp]" ;;
  esac
  say ""
  say "${CYAN}Installed components:${NC}"
  for _p in "sing-box:$SINGBOX_BIN" "Xray-core:$XRAY_BIN" "ByeDPI:$DPI_BIN" "wireproxy:$WP_BIN"; do
    if [ -x "${_p#*:}" ]; then ok "${_p%%:*}"; else warn "${_p%%:*}  (not installed)"; fi
  done
  if [ -f "$CRED_FILE" ]; then ok "WARP account"; else warn "WARP account  (not created)"; fi
  info "Next: su -c 'sh $SELF warp on'  |  dpi on  |  xray set  |  proxy set  |  wireproxy on"
}

renew_warp() {
  [ -x "$SINGBOX_BIN" ] || die "sing-box is not installed. Run 'install' first."
  is_running && stop_bypass
  rm -f "$CRED_FILE" "$WARP_OK_FILE"
  register_warp
}

# make sure one component is present before it is used (installs it when missing)
ensure_bin() {
  case "$1" in
    singbox)   [ -x "$SINGBOX_BIN" ] || { warn "sing-box not installed yet - installing it first."; download_singbox; } ;;
    xray)      [ -x "$XRAY_BIN" ]    || { warn "Xray-core not installed yet - installing it first."; download_xray || die "Xray-core is required. Run: su -c 'sh $SELF install xray'"; } ;;
    wireproxy) [ -x "$WP_BIN" ]      || { warn "wireproxy not installed yet - installing it first."; download_wireproxy || die "wireproxy is required. Run: su -c 'sh $SELF install wireproxy'"; } ;;
    byedpi)    [ -x "$DPI_BIN" ]     || { warn "ByeDPI not installed yet - installing it first."; install_byedpi || die "ByeDPI is required. Run: su -c 'sh $SELF install byedpi'"; } ;;
  esac
}

# ---------------------------------------------------------------- WARP credentials

load_creds() {
  migrate_creds
  # first use of WARP on a device that only ran another mode so far: register now
  if [ ! -f "$CRED_FILE" ]; then
    info "No WARP account yet - registering one..."
    register_warp
  fi
  . "$CRED_FILE"
  # strip hidden \r / newlines / spaces that break the JSON
  PRIV_KEY=$(printf '%s' "$PRIV_KEY" | tr -cd 'A-Za-z0-9+/=')
  PEER_PUB=$(printf '%s' "$PEER_PUB" | tr -cd 'A-Za-z0-9+/=')
  CLIENT_IPV4=$(printf '%s' "$CLIENT_IPV4" | tr -cd '0-9.')
  RESERVED=$(printf '%s' "$RESERVED" | tr -cd '0-9,')
  [ "${#PRIV_KEY}" -eq 44 ] && [ "${#PEER_PUB}" -eq 44 ] \
    && printf '%s' "$CLIENT_IPV4" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' \
    || die "WARP credentials are corrupted. Run: su -c 'sh $SELF renew'"
  printf '%s' "$RESERVED" | grep -Eq '^[0-9]+,[0-9]+,[0-9]+$' || RESERVED=""
}

# ---------------------------------------------------------------- Xray-core: share link -> config

# %XX -> byte (no external tools, works in mksh)
urldecode() {
  _in="$1"; _out=""
  while [ -n "$_in" ]; do
    case "$_in" in
      %[0-9A-Fa-f][0-9A-Fa-f]*)
        _hex=${_in#%}; _hex=${_hex%"${_hex#??}"}
        _in=${_in#???}
        _out="$_out$(printf "\\$(printf '%03o' "$((0x$_hex))")")" ;;
      *) _ch=${_in%"${_in#?}"}; _out="$_out$_ch"; _in=${_in#?} ;;
    esac
  done
  printf '%s' "$_out"
}

# url-safe / unpadded base64 -> text
b64d() {
  _s=$(printf '%s' "$1" | tr '_-' '/+' | tr -d '=\r\n ')
  case $(( ${#_s} % 4 )) in 2) _s="$_s==" ;; 3) _s="$_s=" ;; esac
  printf '%s' "$_s" | base64 -d 2>/dev/null
}

qget()  { printf '%s' "$X_QUERY" | tr '&' '\n' | sed -n "s/^$1=//p" | head -n 1; }
qgetd() { urldecode "$(qget "$1")"; }
jget()  { printf '%s' "$_J" | grep -Eo "\"$1\"[[:space:]]*:[[:space:]]*(\"[^\"]*\"|[0-9]+)" | head -n 1 | sed 's/^[^:]*:[[:space:]]*//; s/^"//; s/"$//'; }

split_hostport() {
  case "$1" in
    \[*\]:*) X_HOST=${1%%\]*}; X_HOST=${X_HOST#\[}; X_PORT=${1##*:} ;;
    *)       X_HOST=${1%:*};   X_PORT=${1##*:} ;;
  esac
}

# parse_link <vless|vmess|trojan|ss link>  -> X_* variables. Returns 1 when it cannot be used.
parse_link() {
  X_PROTO=""; X_HOST=""; X_PORT=""; X_ID=""; X_NET="tcp"; X_SEC=""; X_SNI=""; X_FP=""; X_ALPN=""
  X_FLOW=""; X_PBK=""; X_SID=""; X_SPX=""; X_PATH=""; X_HOSTHDR=""; X_SVC=""; X_MODE=""; X_METHOD=""
  X_QUERY=""; X_NAME=""
  _l=$(printf '%s' "$1" | tr -d '\r\n ')
  X_PROTO=${_l%%://*}
  case "$X_PROTO" in vless|vmess|trojan|ss) ;; *) return 1 ;; esac
  _b=${_l#*://}
  case "$_b" in *#*) X_NAME=$(urldecode "${_b#*#}"); _b=${_b%%#*} ;; esac
  case "$X_PROTO" in
    vmess)
      _J=$(b64d "$_b")
      [ -n "$_J" ] || return 1
      X_HOST=$(jget add); X_PORT=$(jget port | tr -cd '0-9'); X_ID=$(jget id)
      X_NET=$(jget net); [ -n "$X_NET" ] || X_NET="tcp"
      X_HOSTHDR=$(jget host); X_PATH=$(jget path); X_SNI=$(jget sni); X_FP=$(jget fp); X_ALPN=$(jget alpn)
      case "$(jget tls)" in tls) X_SEC="tls" ;; *) X_SEC="none" ;; esac
      [ "$X_NET" = "grpc" ] && X_SVC="$X_PATH"
      ;;
    ss)
      case "$_b" in *\?*) X_QUERY=${_b#*\?}; _b=${_b%%\?*} ;; esac
      _b=${_b%/}
      case "$_b" in
        *@*) _ui=${_b%@*}; _hp=${_b##*@}
             case "$_ui" in *:*) _cred=$(urldecode "$_ui") ;; *) _cred=$(b64d "$_ui") ;; esac ;;
        *)   _dec=$(b64d "$_b"); _cred=${_dec%@*}; _hp=${_dec##*@} ;;
      esac
      X_METHOD=${_cred%%:*}; X_ID=${_cred#*:}
      split_hostport "$_hp"
      X_NET="tcp"; X_SEC="none"
      ;;
    vless|trojan)
      _ui=${_b%%@*}; _rest=${_b#*@}
      case "$_rest" in *\?*) X_QUERY=${_rest#*\?}; _rest=${_rest%%\?*} ;; esac
      _rest=${_rest%/}
      X_ID=$(urldecode "$_ui")
      split_hostport "$_rest"
      X_NET=$(qget type); [ -n "$X_NET" ] || X_NET="tcp"
      X_SEC=$(qget security)
      [ -n "$X_SEC" ] || { [ "$X_PROTO" = "trojan" ] && X_SEC="tls" || X_SEC="none"; }
      X_SNI=$(qgetd sni); [ -n "$X_SNI" ] || X_SNI=$(qgetd peer)
      X_FP=$(qget fp); X_ALPN=$(qgetd alpn); X_FLOW=$(qget flow)
      X_PBK=$(qgetd pbk); X_SID=$(qgetd sid); X_SPX=$(qgetd spx)
      X_PATH=$(qgetd path); X_HOSTHDR=$(qgetd host); X_SVC=$(qgetd serviceName); X_MODE=$(qget mode)
      ;;
  esac
  [ -n "$X_HOST" ] && [ -n "$X_ID" ] && valid_port "$X_PORT" || return 1
  printf '%s' "$X_HOST" | grep -Eq '^[A-Za-z0-9.:-]+$' || return 1
  [ "$X_PROTO" = "ss" ] && { [ -n "$X_METHOD" ] || return 1; }
  return 0
}

# first IPv4 of a host name, asked over DNS-over-HTTPS by IP (works even when the ISP poisons DNS)
doh_resolve() {
  for _u in "https://1.1.1.1/dns-query?name=$1&type=A" "https://8.8.8.8/resolve?name=$1&type=A"; do
    _r=$(curl -4 -s --connect-timeout 5 --max-time 8 -H 'accept: application/dns-json' "$_u" 2>/dev/null)
    _ip=$(printf '%s' "$_r" | grep -Eo '"data":"[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+"' | head -n1 | cut -d'"' -f4)
    [ -n "$_ip" ] && { printf '%s' "$_ip"; return 0; }
  done
  return 1
}

# xray_build_config: writes $XRAY_CONF_OUT, sets X_SERVER_IP (for the routing rule) and XRAY_PORT
xray_build_config() {
  X_SERVER_IP=""
  XRAY_PORT="${XRAY_PORT:-10808}"
  if [ -n "$XRAY_CONFIG" ]; then
    [ -f "$XRAY_CONFIG" ] || die "XRAY_CONFIG file not found: $XRAY_CONFIG"
    ( umask 077; cp "$XRAY_CONFIG" "$XRAY_CONF_OUT" )
    warn "Using your own Xray config: it must contain a SOCKS inbound on 127.0.0.1:$XRAY_PORT."
    return 0
  fi
  [ -n "$XRAY_LINK" ] || die "No Xray server saved. Run: su -c 'sh $SELF xray set'"
  parse_link "$XRAY_LINK" || die "The saved Xray link is not valid. Use vless:// vmess:// trojan:// or ss:// (run: xray set)."

  X_ORIG="$X_HOST"; X_ADDR="$X_HOST"; _sockopt=""
  if ! is_ip "$X_HOST" && ! printf '%s' "$X_HOST" | grep -q ':'; then
    if _ip=$(doh_resolve "$X_HOST"); then
      X_ADDR="$_ip"; X_SERVER_IP="$_ip"
      info "Server $X_HOST -> $_ip"
    else
      warn "Could not resolve $X_HOST in advance - Xray will resolve it itself."
      _sockopt=", \"sockopt\": { \"domainStrategy\": \"UseIPv4\" }"
    fi
  elif is_ip "$X_HOST"; then
    X_SERVER_IP="$X_HOST"
  fi

  # transport
  _ss="\"network\": \"$X_NET\""
  case "$X_NET" in
    tcp|raw) _ss="\"network\": \"tcp\"" ;;
    ws)  _h=""; [ -n "$X_HOSTHDR" ] && _h=", \"headers\": { \"Host\": \"$(json_esc "$X_HOSTHDR")\" }"
         _ss="$_ss, \"wsSettings\": { \"path\": \"$(json_esc "${X_PATH:-/}")\"$_h }" ;;
    grpc) _mm="false"; [ "$X_MODE" = "multi" ] && _mm="true"
          _ss="$_ss, \"grpcSettings\": { \"serviceName\": \"$(json_esc "$X_SVC")\", \"multiMode\": $_mm }" ;;
    httpupgrade) _ss="$_ss, \"httpupgradeSettings\": { \"path\": \"$(json_esc "${X_PATH:-/}")\", \"host\": \"$(json_esc "$X_HOSTHDR")\" }" ;;
    xhttp|splithttp) _ss="\"network\": \"xhttp\", \"xhttpSettings\": { \"path\": \"$(json_esc "${X_PATH:-/}")\", \"host\": \"$(json_esc "$X_HOSTHDR")\", \"mode\": \"${X_MODE:-auto}\" }" ;;
    *) die "Unsupported transport '$X_NET' (supported: tcp, ws, grpc, httpupgrade, xhttp)." ;;
  esac
  # security
  case "$X_SEC" in
    tls)
      [ -n "$X_SNI" ] || X_SNI="${X_HOSTHDR:-$X_ORIG}"
      _al=""
      [ -n "$X_ALPN" ] && _al=", \"alpn\": [$(printf '%s' "$X_ALPN" | sed 's/[^,][^,]*/"&"/g')]"
      _ss="$_ss, \"security\": \"tls\", \"tlsSettings\": { \"serverName\": \"$(json_esc "$X_SNI")\", \"fingerprint\": \"${X_FP:-chrome}\"$_al }" ;;
    reality)
      [ -n "$X_SNI" ] || X_SNI="$X_ORIG"
      [ -n "$X_PBK" ] || die "REALITY link without a public key (pbk)."
      _ss="$_ss, \"security\": \"reality\", \"realitySettings\": { \"serverName\": \"$(json_esc "$X_SNI")\", \"fingerprint\": \"${X_FP:-chrome}\", \"publicKey\": \"$(json_esc "$X_PBK")\", \"shortId\": \"$(json_esc "$X_SID")\", \"spiderX\": \"$(json_esc "$X_SPX")\" }" ;;
    none|"") _ss="$_ss, \"security\": \"none\"" ;;
    *) die "Unsupported security '$X_SEC' (supported: none, tls, reality)." ;;
  esac
  _ss="$_ss$_sockopt"

  # outbound
  _A=$(json_esc "$X_ADDR"); _I=$(json_esc "$X_ID")
  case "$X_PROTO" in
    vless)
      _fl=""; [ -n "$X_FLOW" ] && _fl=", \"flow\": \"$(json_esc "$X_FLOW")\""
      X_OUT="{ \"protocol\": \"vless\", \"tag\": \"proxy\", \"settings\": { \"vnext\": [ { \"address\": \"$_A\", \"port\": $X_PORT, \"users\": [ { \"id\": \"$_I\", \"encryption\": \"none\"$_fl } ] } ] }, \"streamSettings\": { $_ss } }" ;;
    vmess)
      X_OUT="{ \"protocol\": \"vmess\", \"tag\": \"proxy\", \"settings\": { \"vnext\": [ { \"address\": \"$_A\", \"port\": $X_PORT, \"users\": [ { \"id\": \"$_I\", \"alterId\": 0, \"security\": \"auto\" } ] } ] }, \"streamSettings\": { $_ss } }" ;;
    trojan)
      X_OUT="{ \"protocol\": \"trojan\", \"tag\": \"proxy\", \"settings\": { \"servers\": [ { \"address\": \"$_A\", \"port\": $X_PORT, \"password\": \"$_I\" } ] }, \"streamSettings\": { $_ss } }" ;;
    ss)
      X_OUT="{ \"protocol\": \"shadowsocks\", \"tag\": \"proxy\", \"settings\": { \"servers\": [ { \"address\": \"$_A\", \"port\": $X_PORT, \"method\": \"$(json_esc "$X_METHOD")\", \"password\": \"$_I\" } ] }, \"streamSettings\": { $_ss } }" ;;
  esac

  ( umask 077
    cat > "$XRAY_CONF_OUT" <<EOF
{
  "log": { "loglevel": "warning" },
  "dns": { "servers": [ "1.1.1.1", "8.8.8.8" ], "queryStrategy": "UseIPv4" },
  "inbounds": [
    {
      "tag": "socks-in",
      "listen": "127.0.0.1",
      "port": $XRAY_PORT,
      "protocol": "socks",
      "settings": { "auth": "noauth", "udp": true, "ip": "127.0.0.1" }
    }
  ],
  "outbounds": [
    $X_OUT,
    { "protocol": "freedom", "tag": "direct" }
  ]
}
EOF
  )
}

xray_summary() {
  if [ -n "$XRAY_CONFIG" ]; then printf 'config file %s' "$XRAY_CONFIG"; return 0; fi
  [ -n "$XRAY_LINK" ] || { printf 'none'; return 0; }
  if parse_link "$XRAY_LINK"; then
    printf '%s://%s:%s (%s%s)' "$X_PROTO" "$X_HOST" "$X_PORT" "$X_NET" "${X_SEC:+/$X_SEC}"
  else
    printf 'saved link is invalid'
  fi
}

# interactive: paste a link (or a path to an Xray .json) and save it
xray_wizard() {
  say "${CYAN}--- Xray-core server ---${NC}"
  say "Paste a vless:// vmess:// trojan:// ss:// link, or the full path of an Xray .json config."
  while :; do
    ask _x "Link / path: "
    [ -n "$_x" ] || { warn "Nothing entered."; continue; }
    if [ -f "$_x" ]; then
      conf_del 'XRAY_(LINK|CONFIG)'; conf_put XRAY_CONFIG "$_x"
      XRAY_CONFIG="$_x"; XRAY_LINK=""
      ok "Saved Xray config file: $_x"; return 0
    fi
    if parse_link "$_x"; then
      conf_del 'XRAY_(LINK|CONFIG)'; conf_put XRAY_LINK "$_x"
      XRAY_LINK="$_x"; XRAY_CONFIG=""
      ok "Saved: $(xray_summary)"; return 0
    fi
    warn "That is not a valid vless:// vmess:// trojan:// ss:// link (or the file does not exist)."
  done
}

# ---------------------------------------------------------------- wireproxy (WARP in userspace) config

wp_write_config() {
  load_creds
  ( umask 077
    cat > "$WP_CONF_OUT" <<EOF
[Interface]
Address = $CLIENT_IPV4/32
PrivateKey = $PRIV_KEY
DNS = 1.1.1.1
MTU = 1280

[Peer]
PublicKey = $PEER_PUB
Endpoint = $WARP_ENDPOINT:$WARP_PORT
AllowedIPs = 0.0.0.0/0
PersistentKeepalive = 25

[Socks5]
BindAddress = 127.0.0.1:$WP_PORT
EOF
  )
}

# ---------------------------------------------------------------- sing-box config

wg_outbound() {
  RES_LINE=""
  [ -n "$RESERVED" ] && RES_LINE="\"reserved\": [$RESERVED],"
  cat <<EOF
{
  "type": "wireguard",
  "tag": "warp-out",
  "server": "$WARP_ENDPOINT",
  "server_port": $WARP_PORT,
  "local_address": ["$CLIENT_IPV4/32"],
  "private_key": "$PRIV_KEY",
  "peer_public_key": "$PEER_PUB",
  $RES_LINE
  "mtu": 1280
}
EOF
}

proxy_outbound() {
  EXTRA=""
  case "$PROXY_TYPE" in
    socks5) P_TYPE="socks"; EXTRA='"version": "5",' ;;
    socks4) P_TYPE="socks"
            if is_ip "$PROXY_IP"; then SV="4"; else SV="4a"; fi
            EXTRA="\"version\": \"$SV\"," ;;
    http)   P_TYPE="http" ;;
    https)  P_TYPE="http"
            SNI="$PROXY_SNI"
            [ -z "$SNI" ] && ! is_ip "$PROXY_IP" && SNI="$PROXY_IP"
            SNI_JSON=""
            [ -n "$SNI" ] && SNI_JSON="\"server_name\": \"$(json_esc "$SNI")\","
            INS="false"; [ "$PROXY_INSECURE" = "1" ] && INS="true"
            EXTRA="\"tls\": { \"enabled\": true, $SNI_JSON \"insecure\": $INS }," ;;
  esac

  AUTH_JSON=""
  if [ -n "$PROXY_USER" ]; then
    AUTH_JSON="\"username\": \"$(json_esc "$PROXY_USER")\","
    if [ -n "$PROXY_PASS" ] && [ "$PROXY_TYPE" != "socks4" ]; then
      AUTH_JSON="$AUTH_JSON \"password\": \"$(json_esc "$PROXY_PASS")\","
    fi
  fi

  # chain through WARP only in "both" mode
  DETOUR_JSON=""
  [ "$MODE" = "both" ] && DETOUR_JSON='"detour": "warp-out",'

  cat <<EOF
{
  "type": "$P_TYPE",
  "tag": "proxy-out",
  $EXTRA
  $AUTH_JSON
  $DETOUR_JSON
  "server": "$(json_esc "$PROXY_IP")",
  "server_port": $PROXY_PORT
}
EOF
}

# local SOCKS5 server of ByeDPI / Xray-core / wireproxy; sing-box sends the whole tunnel into it
helper_outbound() {
  NET_LINE=""
  [ "$MODE" != "xray" ] && NET_LINE='"network": "tcp",'     # ByeDPI and wireproxy carry TCP only
  cat <<EOF
{
  "type": "socks",
  "tag": "helper-out",
  $NET_LINE
  "bind_interface": "lo",
  "server": "127.0.0.1",
  "server_port": $HELPER_PORT,
  "version": "5"
}
EOF
}

validate_proxy() {
  [ -n "$PROXY_IP" ] || [ -n "$PROXY_PORT" ] || return 1      # no proxy requested
  [ -n "$PROXY_IP" ] && [ -n "$PROXY_PORT" ] || die "Both proxy IP and port are required."
  [ -n "$PROXY_TYPE" ] || PROXY_TYPE="http"
  PROXY_TYPE=$(printf '%s' "$PROXY_TYPE" | tr 'A-Z' 'a-z')
  case "$PROXY_TYPE" in
    socks|socks5h) PROXY_TYPE="socks5" ;;
    socks4a)       PROXY_TYPE="socks4" ;;
  esac
  case "$PROXY_TYPE" in
    socks5|socks4|http|https) ;;
    *) die "Unknown proxy type '$PROXY_TYPE'. Use: socks5 | socks4 | http | https" ;;
  esac
  valid_host "$PROXY_IP"   || die "Invalid proxy IP / host."
  valid_port "$PROXY_PORT" || die "Proxy port must be a number between 1 and 65535."
  return 0
}

is_helper_mode() { case "$1" in dpi|xray|wireproxy) return 0 ;; esac; return 1; }

build_config() {
  DNS_RULES=""
  PRE_RULES=""
  POST_RULES=""
  FIND_PROC="false"
  TUN_EXTRA=""
  STRICT_ROUTE="true"
  ROUTE_IFACE='"auto_detect_interface": true,'
  case "$MODE" in
    warp|vpn)
      load_creds
      if [ "$MODE" = "vpn" ]; then
        # only the VPN app's traffic enters WARP; sing-box itself is pinned to the real interface (no loop through the VPN)
        TUN_EXTRA="\"include_uid\": [$VPN_UID], \"mtu\": 1280,"
        STRICT_ROUTE="false"
        POST_RULES=',
      { "port": 853, "outbound": "block" }'
        ROUTE_IFACE="\"auto_detect_interface\": false, \"default_interface\": \"$PHY_IFACE\","
      fi
      OUTBOUNDS="$(wg_outbound)"
      FINAL_TAG="warp-out"
      DNS_SERVER='{ "tag": "cf-dns", "address": "1.1.1.1", "detour": "warp-out" }'
      ;;
    both)
      load_creds
      validate_proxy || die "No proxy configured. Run: su -c 'sh $SELF proxy set'"
      OUTBOUNDS="$(proxy_outbound),
    $(wg_outbound)"
      FINAL_TAG="proxy-out"
      DNS_SERVER='{ "tag": "cf-dns", "address": "1.1.1.1", "detour": "warp-out" }'
      ;;
    proxy)
      validate_proxy || die "No proxy configured. Run: su -c 'sh $SELF proxy set'"
      OUTBOUNDS="$(proxy_outbound)"
      FINAL_TAG="proxy-out"
      # DNS over TCP, because HTTP proxies cannot carry UDP
      DNS_SERVER='{ "tag": "cf-dns", "address": "tcp://1.1.1.1", "detour": "proxy-out" }'
      if ! is_ip "$PROXY_IP"; then
        # The proxy's own host name must be resolved WITHOUT the proxy, otherwise
        # DNS waits for the proxy and the proxy waits for DNS (deadlock).
        DNS_SERVER="$DNS_SERVER,
      { \"tag\": \"boot-dns\", \"address\": \"1.1.1.1\" }"
        DNS_RULES="\"rules\": [ { \"domain\": [\"$(json_esc "$PROXY_IP")\"], \"server\": \"boot-dns\" } ],"
      fi
      ;;
    dpi|xray|wireproxy)
      OUTBOUNDS="$(helper_outbound)"
      FINAL_TAG="helper-out"
      FIND_PROC="true"
      # The helper's OWN connections must leave directly, otherwise they would loop back into the tunnel.
      PRE_RULES='{ "process_name": ["ciadpi", "xray", "wireproxy"], "outbound": "direct" },
      '
      case "$MODE" in
        dpi)
          # DNS over HTTPS through ByeDPI (ISPs often poison plain DNS); QUIC is blocked so apps fall back to TCP
          DNS_SERVER="{ \"tag\": \"cf-dns\", \"address\": \"${DOH_URL:-https://1.1.1.1/dns-query}\", \"detour\": \"helper-out\" }"
          POST_RULES=',
      { "network": "udp", "port": 443, "outbound": "block" },
      { "network": "udp", "outbound": "direct" }'
          ;;
        wireproxy)
          DNS_SERVER='{ "tag": "cf-dns", "address": "tcp://1.1.1.1", "detour": "helper-out" }'
          POST_RULES=',
      { "network": "udp", "port": 443, "outbound": "block" },
      { "network": "udp", "outbound": "direct" }'
          ;;
        xray)
          DNS_SERVER='{ "tag": "cf-dns", "address": "tcp://1.1.1.1", "detour": "helper-out" }'
          if [ -n "$X_SERVER_IP" ]; then
            PRE_RULES="$PRE_RULES{ \"ip_cidr\": [\"$X_SERVER_IP/32\"], \"outbound\": \"direct\" },
      "
          fi
          ;;
      esac
      ;;
    *) die "Internal error: unknown mode '$MODE'." ;;
  esac

  ( umask 077
    cat > "$CONFIG_FILE" <<EOF
{
  "log": { "level": "${SB_LOG:-warn}", "output": "$LOG_FILE" },
  "dns": {
    "servers": [ $DNS_SERVER ],
    $DNS_RULES
    "strategy": "ipv4_only"
  },
  "inbounds": [
    {
      "type": "tun",
      "tag": "tun-in",
      "interface_name": "tun0",
      "inet4_address": "172.19.0.1/30",
      "auto_route": true,
      $TUN_EXTRA
      "strict_route": $STRICT_ROUTE,
      "stack": "$TUN_STACK",
      "sniff": true
    }
  ],
  "outbounds": [
    $OUTBOUNDS,
    { "type": "direct", "tag": "direct" },
    { "type": "block", "tag": "block" },
    { "type": "dns", "tag": "dns-out" }
  ],
  "route": {
    $ROUTE_IFACE
    "find_process": $FIND_PROC,
    "final": "$FINAL_TAG",
    "rules": [
      $PRE_RULES{ "protocol": "dns", "outbound": "dns-out" },
      { "port": 53, "outbound": "dns-out" },
      { "ip_is_private": true, "outbound": "direct" }$POST_RULES
    ]
  }
}
EOF
  )
}

# ---------------------------------------------------------------- system state (IPv6 / Private DNS)

# Android's settings service rejects uid 0 on many ROMs -> run as shell (2000)
# Returns 1 (and prints nothing) when the settings service fails ("Failed transaction").
asettings() {
  _r=$(su 2000 -c "settings $*" 2>&1 </dev/null)
  case "$_r" in *Failure*|*Exception*|*"Error"*|*"not found"*)
    _r=$(settings "$@" 2>&1 </dev/null) ;;
  esac
  case "$_r" in *Failure*|*Exception*|*"Error"*|*"not found"*) return 1 ;; esac
  [ -n "$_r" ] && printf '%s\n' "$_r"
  return 0
}

save_state() {
  [ -f "$STATE_FILE" ] && return 0   # keep the ORIGINAL state across restarts
  PD_OK=1
  PD_MODE=$(asettings get global private_dns_mode) || PD_OK=0
  PD_SPEC=$(asettings get global private_dns_specifier) || PD_OK=0
  # only trust values Android can really have, so a garbage answer is never "restored"
  case "$PD_MODE" in off|opportunistic|hostname|null) ;; *) PD_OK=0 ;; esac
  [ "$PD_OK" = "1" ] || { PD_MODE=""; PD_SPEC=""; }
  V6_IN=$(ip6tables -S INPUT 2>/dev/null | sed -n 's/^-P INPUT //p')
  V6_OUT=$(ip6tables -S OUTPUT 2>/dev/null | sed -n 's/^-P OUTPUT //p')
  ( umask 077
    cat > "$STATE_FILE" <<EOF
PD_OK='$PD_OK'
PD_MODE='$PD_MODE'
PD_SPEC='$PD_SPEC'
V6_IN='${V6_IN:-ACCEPT}'
V6_OUT='${V6_OUT:-ACCEPT}'
EOF
  )
}

# Private DNS is only touched when we could READ the original value (so we can restore it).
pd_usable() { [ -f "$STATE_FILE" ] && grep -q "^PD_OK='1'" "$STATE_FILE"; }

# Private DNS (DoT) is switched OFF while the tunnel runs. Plain DNS is then captured by the
# tunnel and answered through WARP / the proxy. A strict Private DNS host name can leave ALL
# lookups failing while Android is still validating it. PRIVATE_DNS=keep leaves it untouched.
apply_private_dns() {
  [ "$PRIVATE_DNS" = "keep" ] && return 0
  if pd_usable; then
    asettings put global private_dns_mode off || warn "Could not switch Private DNS off."
  else
    warn "Could not access Android settings - Private DNS left unchanged (harmless)."
  fi
}

# IPv6 is not carried by the tunnel, so it is rejected (instead of silently dropped):
# an immediate refusal lets Android fall back to IPv4 at once, a DROP makes every
# lookup wait for a timeout. Uses its own chain, so cleanup never touches other rules.
unblock_v6_rules() {
  command -v ip6tables >/dev/null 2>&1 || return 0
  _t=0
  while [ $_t -lt 5 ] && ip6tables -D OUTPUT -j "$V6_CHAIN" 2>/dev/null; do _t=$((_t + 1)); done
  ip6tables -F "$V6_CHAIN" 2>/dev/null
  ip6tables -X "$V6_CHAIN" 2>/dev/null
  return 0
}

block_ipv6() {
  [ "$BLOCK_IPV6" = "0" ] && { warn "IPv6 blocking disabled (BLOCK_IPV6=0)."; return 0; }
  if ip link show 2>/dev/null | grep -Eq '^[0-9]+: (v4-|clat)'; then
    warn "IPv6-only mobile network (464XLAT) detected - IPv6 is NOT blocked, otherwise data would die."
    return 0
  fi
  command -v ip6tables >/dev/null 2>&1 || { warn "ip6tables not found - IPv6 is not blocked."; return 0; }
  unblock_v6_rules
  ip6tables -N "$V6_CHAIN" 2>/dev/null
  ip6tables -A "$V6_CHAIN" -o lo -j RETURN 2>/dev/null
  if [ "$MODE" = "vpn" ]; then
    # only the VPN app is tunnelled, so only ITS IPv6 is refused (other apps keep IPv6)
    ip6tables -A "$V6_CHAIN" -m owner --uid-owner "$VPN_UID" -j REJECT 2>/dev/null \
      || warn "ip6tables owner match is not available - the VPN app's IPv6 is not blocked (it may bypass WARP over IPv6)."
  else
    ip6tables -A "$V6_CHAIN" -j REJECT 2>/dev/null || ip6tables -A "$V6_CHAIN" -j DROP 2>/dev/null
  fi
  ip6tables -I OUTPUT 1 -j "$V6_CHAIN" 2>/dev/null || warn "Could not install the IPv6 block rule."
}

restore_system() {
  unblock_v6_rules
  PD_OK=0; PD_MODE=""; PD_SPEC=""; V6_IN=""; V6_OUT=""
  if [ -f "$STATE_FILE" ]; then
    . "$STATE_FILE"
    # (policies are not changed any more; this only repairs a leftover from v2.4)
    [ -n "$V6_IN" ]  && ip6tables -P INPUT  "$V6_IN"  2>/dev/null
    [ -n "$V6_OUT" ] && ip6tables -P OUTPUT "$V6_OUT" 2>/dev/null
    if [ "$PD_OK" = "1" ]; then
      if [ -z "$PD_MODE" ] || [ "$PD_MODE" = "null" ]; then
        asettings delete global private_dns_mode
      else
        asettings put global private_dns_mode "$PD_MODE"
      fi
      if [ -z "$PD_SPEC" ] || [ "$PD_SPEC" = "null" ]; then
        asettings delete global private_dns_specifier
      else
        asettings put global private_dns_specifier "$PD_SPEC"
      fi
    fi
    rm -f "$STATE_FILE"
  fi
  return 0
}

# If sing-box was killed hard it can leave tun0 and its ip rules behind, which blackholes the
# whole network. Only things that are provably ours (172.19.0.1 / table 2022) are removed.
cleanup_leftovers() {
  _ours=0
  ip addr show tun0 2>/dev/null | grep -q '172\.19\.0\.1' && _ours=1
  ip rule show 2>/dev/null | grep -q 'lookup 2022' && _ours=1
  [ $_ours -eq 1 ] || return 0
  if ip addr show tun0 2>/dev/null | grep -q '172\.19\.0\.1'; then ip link del tun0 2>/dev/null; fi
  for _fam in -4 -6; do
    _p=9000
    while [ $_p -le 9010 ]; do
      _t=0
      while [ $_t -lt 8 ] && ip $_fam rule del priority $_p 2>/dev/null; do _t=$((_t + 1)); done
      _p=$((_p + 1))
    done
  done
  ip route flush table 2022 2>/dev/null
  ip -6 route flush table 2022 2>/dev/null
  return 0
}

# ---------------------------------------------------------------- core + helper processes

# Many ISPs block UDP 2408 or some Cloudflare IPs. We try several endpoint:port pairs and keep the first
# one that really passes traffic through WARP (checked with warp=on in Cloudflare's trace).
WARP_CANDIDATES="162.159.192.1:2408 162.159.192.1:500 162.159.192.1:4500 162.159.192.1:1701 162.159.193.1:2408 162.159.195.1:500 188.114.97.1:2408 188.114.96.1:500 188.114.98.1:4500 188.114.99.1:1701 162.159.192.1:854 162.159.192.1:880 162.159.192.1:1180"

# kill_by_path <binary path>: only processes started from OUR copy (never another app's sing-box, Xray...)
kill_by_path() {
  for _p in $(pidof "${1##*/}" 2>/dev/null); do
    if [ "$(readlink "/proc/$_p/exe" 2>/dev/null)" = "$1" ]; then
      kill "$_p" 2>/dev/null; sleep 1; kill -9 "$_p" 2>/dev/null
    fi
  done
}

kill_stale() { kill_by_path "$SINGBOX_BIN"; }

kill_core() {
  if [ -f "$PID_FILE" ]; then
    P=$(cat "$PID_FILE" 2>/dev/null)
    if [ -n "$P" ]; then
      kill "$P" 2>/dev/null
      i=0; while [ $i -lt 5 ] && kill -0 "$P" 2>/dev/null; do sleep 1; i=$((i + 1)); done
      kill -0 "$P" 2>/dev/null && kill -9 "$P" 2>/dev/null
    fi
    rm -f "$PID_FILE"
  fi
  kill_stale
  sleep 1
}

kill_helper() {
  if [ -f "$HELPER_PID_FILE" ]; then
    P=$(cat "$HELPER_PID_FILE" 2>/dev/null)
    if [ -n "$P" ]; then
      kill "$P" 2>/dev/null
      i=0; while [ $i -lt 4 ] && kill -0 "$P" 2>/dev/null; do sleep 1; i=$((i + 1)); done
      kill -0 "$P" 2>/dev/null && kill -9 "$P" 2>/dev/null
    fi
    rm -f "$HELPER_PID_FILE"
  fi
  kill_by_path "$XRAY_BIN"; kill_by_path "$DPI_BIN"; kill_by_path "$WP_BIN"
}

helper_alive() { [ -f "$HELPER_PID_FILE" ] && kill -0 "$(cat "$HELPER_PID_FILE" 2>/dev/null)" 2>/dev/null; }

emergency_restore() {
  kill_core
  kill_helper
  cleanup_leftovers
  restore_system
  rm -f "$ACTIVE_PROXY_FILE" "$MODE_FILE"
}

# start_helper dpi|xray|wireproxy   (config for it must already exist) -> 0 when the process is alive
start_helper() {
  kill_helper
  : > "$HELPER_LOG"
  case "$1" in
    dpi)
      set -f
      # shellcheck disable=SC2086
      nohup "$DPI_BIN" --ip 127.0.0.1 --port "$DPI_PORT" ${DPI_ARGS:-$DEFAULT_DPI_ARGS} >>"$HELPER_LOG" 2>&1 &
      echo $! > "$HELPER_PID_FILE"
      set +f ;;
    xray)
      nohup "$XRAY_BIN" run -c "$XRAY_CONF_OUT" >>"$HELPER_LOG" 2>&1 &
      echo $! > "$HELPER_PID_FILE" ;;
    wireproxy)
      nohup "$WP_BIN" -s -c "$WP_CONF_OUT" >>"$HELPER_LOG" 2>&1 &
      echo $! > "$HELPER_PID_FILE" ;;
  esac
  sleep 2
  helper_alive
}

# 0 when traffic really flows through the helper's local SOCKS5 port (tunnel is still OFF here, so
# a failure cannot cut the phone's network).  Sets HP_TRACE.   probe_helper PORT [tries]
probe_helper() {
  _hp="$1"; _tries="${2:-3}"
  _urls="${DPI_TEST_URL:+$DPI_TEST_URL }https://1.1.1.1/cdn-cgi/trace https://www.cloudflare.com/cdn-cgi/trace"
  _n=0
  while [ $_n -lt "$_tries" ]; do
    for _u in $_urls; do
      HP_TRACE=$(curl -4 -s --connect-timeout 6 --max-time 12 -x "socks5h://127.0.0.1:$_hp" "$_u" 2>/dev/null)
      if [ "$_u" = "$DPI_TEST_URL" ]; then
        [ -n "$HP_TRACE" ] && return 0
      else
        case "$HP_TRACE" in *ip=*) return 0 ;; esac
      fi
    done
    helper_alive || return 1
    _n=$((_n + 1)); sleep 2
  done
  return 1
}

# build config + start sing-box + wait for tun0. returns 0 when the process is alive.
launch_core() {
  build_config
  CHK=$("$SINGBOX_BIN" check -c "$CONFIG_FILE" 2>&1) || { say "$CHK"; die "Config is invalid."; }
  : > "$LOG_FILE"
  nohup "$SINGBOX_BIN" run -c "$CONFIG_FILE" >>"$LOG_FILE" 2>&1 &
  echo $! > "$PID_FILE"
  i=0
  while [ $i -lt 10 ]; do
    is_running || break
    ip link show tun0 >/dev/null 2>&1 && break
    sleep 1; i=$((i + 1))
  done
  is_running
}

# 0 when traffic really leaves through WARP (no DNS needed: uses the IP 1.1.1.1, IPv4 only)
probe_warp() {
  i=0
  while [ $i -lt 2 ]; do
    T=$(curl -4 -s --connect-timeout 4 --max-time 6 https://1.1.1.1/cdn-cgi/trace 2>/dev/null)
    case "$T" in *warp=on*|*warp=plus*) return 0 ;; esac
    i=$((i + 1))
  done
  return 1
}

# WARP endpoint search through sing-box's built-in WireGuard (warp / both modes)
find_warp_endpoint() {
  info "Searching for a WARP endpoint that works on your network (one-time, ~10 s per try)..."
  _keep_mode="$MODE"; MODE="warp"
  LAST=""; [ -s "$WARP_OK_FILE" ] && LAST=$(cat "$WARP_OK_FILE" 2>/dev/null)
  for c in $LAST $WARP_CANDIDATES; do
    WARP_ENDPOINT="${c%:*}"; WARP_PORT="${c##*:}"
    info "  trying $WARP_ENDPOINT:$WARP_PORT ..."
    if launch_core && probe_warp; then
      ok "WARP works via $WARP_ENDPOINT:$WARP_PORT"
      printf '%s' "$c" > "$WARP_OK_FILE"
      kill_core
      MODE="$_keep_mode"
      return 0
    fi
    kill_core
  done
  MODE="$_keep_mode"
  return 1
}

# WARP endpoint search for wireproxy: no tunnel is needed, the phone's network is never touched
find_wp_endpoint() {
  info "Searching for a WARP endpoint that works with wireproxy (the network is not touched)..."
  LAST=""; [ -s "$WARP_OK_FILE" ] && LAST=$(cat "$WARP_OK_FILE" 2>/dev/null)
  if [ -n "$WARP_FIXED" ]; then _list="$WARP_ENDPOINT:$WARP_PORT"; else _list="$LAST $WARP_CANDIDATES"; fi
  for c in $_list; do
    WARP_ENDPOINT="${c%:*}"; WARP_PORT="${c##*:}"
    info "  trying $WARP_ENDPOINT:$WARP_PORT ..."
    wp_write_config
    if start_helper wireproxy && probe_helper "$WP_PORT" 1; then
      case "$HP_TRACE" in
        *warp=on*|*warp=plus*) ok "WARP works via $WARP_ENDPOINT:$WARP_PORT"; printf '%s' "$c" > "$WARP_OK_FILE"; return 0 ;;
      esac
    fi
    kill_helper
  done
  return 1
}

# ---------------------------------------------------------------- VPN app on top of WARP (e.g. Mysterium)

DEFAULT_VPN_PKG="network.mysterium.vpn"

# Termux exports LD_PRELOAD / LD_LIBRARY_PATH, which break Android's own tools (pm, am, cmd...) when run through su.
sysrun() { env -u LD_PRELOAD -u LD_LIBRARY_PATH "$@"; }

# Installed apps are read straight from Android's own list (a plain file, no Android tool needed).
# Prints "package uid" lines; falls back to pm / the app folders when the file cannot be read.
pkg_lines() {
  if [ -r "$PKG_LIST" ] && [ -s "$PKG_LIST" ]; then
    while read -r _n _u _r; do printf '%s %s\n' "$_n" "$_u"; done < "$PKG_LIST"
    return 0
  fi
  _o=$(sysrun pm list packages -U 2>/dev/null | sed -n 's/^package:\([^ ]*\) uid:\([0-9]*\).*/\1 \2/p')
  if [ -n "$_o" ]; then printf '%s\n' "$_o"; return 0; fi
  for _d in /data/data/* /data/user/0/*; do
    [ -d "$_d" ] || continue
    _n=${_d##*/}; _u=$(stat -c %u "$_d" 2>/dev/null)
    printf '%s %s\n' "$_n" "${_u:-0}"
  done
}

pkg_uid() {
  _u=$(pkg_lines | while read -r _n _x; do [ "$_n" = "$1" ] && { printf '%s' "$_x"; break; }; done)
  case "$_u" in ""|*[!0-9]*) return 1 ;; esac
  printf '%s' "$_u"
}

pkg_installed() { pkg_uid "$1" >/dev/null; }

# list installed packages whose name contains $1
pkg_search() { pkg_lines | while read -r _n _x; do case "$_n" in *"$1"*) printf '%s (uid %s)\n' "$_n" "$_x" ;; esac; done | head -n 25; }

# the real (non-VPN) network interface the phone uses right now
phy_iface() {
  _d=$(ip route get 1.1.1.1 2>/dev/null | sed -n 's/.* dev \([^ ]*\).*/\1/p' | head -n1)
  [ -n "$_d" ] || return 1
  printf '%s' "$_d"
}

is_vpn_iface() { case "$1" in tun*|ppp*|wg*|tap*|ipsec*|utun*) return 0 ;; esac; return 1; }

# checks before the network is touched: app installed, its uid, the real interface
prepare_vpn() {
  VPN_PKG="${VPN_PKG:-$DEFAULT_VPN_PKG}"
  if [ -z "$VPN_UID" ]; then
    VPN_UID=$(pkg_uid "$VPN_PKG") || die "VPN app '$VPN_PKG' was not found. Run: su -c 'sh $SELF vpn scan'  (or choose another app: vpn set)"
  fi
  printf '%s' "$VPN_UID" | grep -Eq '^[0-9]+$' || die "VPN_UID must be a number."
  PHY_IFACE=$(phy_iface) || die "Could not detect the phone's network interface (is the internet connected?)."
  if is_vpn_iface "$PHY_IFACE"; then
    die "A VPN is already connected ($PHY_IFACE). Disconnect the VPN app first, then run 'vpn on' again (WARP must start BEFORE the VPN)."
  fi
  info "VPN app: $VPN_PKG (uid $VPN_UID) | network: $PHY_IFACE"
}

# opens the VPN app; tries several ways (monkey, am with the resolved activity, am with the launcher intent, dumpsys)
# LAUNCH_ERR keeps the last error text when all of them fail
launch_vpn_app() {
  LAUNCH_ERR=""
  _bad() { case "$1" in *"No activities found"*|*"rror"*|*"xception"*|*"not found"*|*"denied"*) return 0 ;; esac; return 1; }
  for _w in sysrun ""; do
    _o=$($_w monkey -p "$VPN_PKG" -c android.intent.category.LAUNCHER 1 2>&1); _r=$?
    if [ $_r -eq 0 ] && ! _bad "$_o"; then return 0; fi
    LAUNCH_ERR="$_o"
    _c=$($_w cmd package resolve-activity --brief -c android.intent.category.LAUNCHER "$VPN_PKG" 2>/dev/null | tail -n1)
    case "$_c" in */*)
      _o=$($_w am start --user 0 -n "$_c" 2>&1); _r=$?
      if [ $_r -eq 0 ] && ! _bad "$_o"; then return 0; fi
      LAUNCH_ERR="$_o" ;;
    esac
    _o=$($_w am start --user 0 -a android.intent.action.MAIN -c android.intent.category.LAUNCHER -p "$VPN_PKG" 2>&1); _r=$?
    if [ $_r -eq 0 ] && ! _bad "$_o"; then return 0; fi
    LAUNCH_ERR="$_o"
    _c=$($_w dumpsys package "$VPN_PKG" 2>/dev/null | grep -A4 'android.intent.action.MAIN' | grep -o "$VPN_PKG/[A-Za-z0-9_.$]*" | head -n1)
    if [ -n "$_c" ]; then
      _o=$($_w am start --user 0 -n "$_c" 2>&1); _r=$?
      if [ $_r -eq 0 ] && ! _bad "$_o"; then return 0; fi
      LAUNCH_ERR="$_o"
    fi
  done
  return 1
}

# the WARP tunnel is up and carries ONLY the VPN app; now start the app
finish_vpn_start() {
  if ! ip link show tun0 >/dev/null 2>&1; then
    warn "The WARP tunnel did not come up."
    rollback_start
    return 1
  fi
  ok "WARP tunnel is up for $VPN_PKG (uid $VPN_UID). Everything the VPN app sends now goes through WARP."
  if launch_vpn_app; then ok "VPN app launched. Press CONNECT inside the app."
  else
    warn "Could not open the app automatically - the WARP tunnel IS ready: open the app yourself and press CONNECT."
    [ -n "$LAUNCH_ERR" ] && warn "(reason: $(printf '%s' "$LAUNCH_ERR" | head -n 2 | tr '\n' ' '))"
  fi
  info "Path: other apps -> VPN app -> WARP -> internet.  Check your IP in a browser once the VPN is connected."
  info "Stop everything with: su -c 'sh $SELF vpn off'   (disconnect the VPN app first, or use VPN_STOP_APP=1)"
  return 0
}

vpn_wizard() {
  say "${CYAN}--- VPN app ---${NC}"
  say "  1) Mysterium  ($DEFAULT_VPN_PKG)"
  say "  2) Another VPN app (type its package name)"
  say "  3) Search my installed apps by name"
  while :; do
    ask _c "Choice [1]: "
    case "$_c" in
      ""|1) _pk="$DEFAULT_VPN_PKG"; break ;;
      2)    ask _pk "Package name (e.g. com.example.vpn): "
            printf '%s' "$_pk" | grep -Eq '^[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9_]+)+$' && break
            warn "That is not a valid package name." ;;
      3)    ask _kw "Part of the app/package name (e.g. myst or vpn): "
            _found=$(pkg_search "$_kw")
            if [ -n "$_found" ]; then say "${GREEN}Found:${NC}"; printf '%s\n' "$_found" | sed 's/^/   /'; else warn "Nothing found for '$_kw' (the match is on the PACKAGE name, e.g. 'myst' or 'vpn'). Try: vpn scan"; fi ;;
      *) warn "Please choose 1, 2 or 3." ;;
    esac
  done
  pkg_installed "$_pk" || warn "$_pk was not found on this phone (it is saved anyway; if the name is wrong choose 3 to search)."
  conf_del 'VPN_PKG'; conf_put VPN_PKG "$_pk"; VPN_PKG="$_pk"
  ok "VPN app saved: $_pk"
}

# vpn scan [word]: shows what the script can see (to find out why an app is not detected)
vpn_scan() {
  say "${CYAN}--- vpn scan ---${NC}"
  say "id            : $(id 2>/dev/null)"
  if [ -r "$PKG_LIST" ]; then say "packages.list : readable, $(grep -c '' "$PKG_LIST") apps"; else say "packages.list : NOT readable ($PKG_LIST)"; fi
  say "app folders   : $(ls /data/data 2>/dev/null | grep -c '') in /data/data, $(ls /data/user/0 2>/dev/null | grep -c '') in /data/user/0"
  say "pm            : $(sysrun pm list packages 2>&1 | head -n 2 | tr '\n' ' ')"
  say "users         : $(ls /data/user 2>/dev/null | tr '\n' ' ')"
  _w="${1:-vpn}"
  say "${CYAN}Apps matching '$_w':${NC}"
  _f=$(pkg_search "$_w"); if [ -n "$_f" ]; then printf '%s\n' "$_f" | sed 's/^/   /'; else say "   (none)"; fi
  say "Saved VPN app : ${VPN_PKG:-$DEFAULT_VPN_PKG}"
  say "${CYAN}If the app is not listed, tell me what is printed above. You can also bypass detection: VPN_PKG=<package> VPN_UID=<uid> sh $SELF vpn on${NC}"
}

vpn_cmd() {
  case "$1" in
    scan) vpn_scan "$2" ;;
    on)  switch_mode vpn ;;
    off|stop)
      if [ "$(current_mode)" = "vpn" ]; then stop_bypass
      else warn "VPN mode is not running. (To repair a crashed tunnel use: su -c 'sh $SELF stop')"; fi ;;
    set)
      [ -t 0 ] || die "'vpn set' needs an interactive terminal (or set VPN_PKG in $USER_CONF)."
      vpn_wizard ;;
    status|"")
      info "VPN app: ${VPN_PKG:-$DEFAULT_VPN_PKG}"
      if [ "$(current_mode)" = "vpn" ]; then check_status; fi ;;
    *) die "Usage: vpn on | vpn off | vpn set | vpn scan [word] | vpn status" ;;
  esac
}


# ---------------------------------------------------------------- health checks

# 0 and sets T_IP / T_LOC / T_WARP when traffic passes through the tunnel (uses IPs first, no DNS needed)
verify_tunnel() {
  _i=0
  while [ $_i -lt 3 ]; do
    case $((_i % 3)) in 0) _h="1.1.1.1" ;; 1) _h="1.0.0.1" ;; *) _h="www.cloudflare.com" ;; esac
    TRACE=$(curl -4 -s --connect-timeout 6 --max-time 10 "https://$_h/cdn-cgi/trace" 2>/dev/null)
    case "$TRACE" in
      *ip=*)
        T_IP=$(printf '%s\n' "$TRACE" | sed -n 's/^ip=//p')
        T_LOC=$(printf '%s\n' "$TRACE" | sed -n 's/^loc=//p')
        T_WARP=$(printf '%s\n' "$TRACE" | sed -n 's/^warp=//p')
        return 0 ;;
    esac
    _i=$((_i + 1)); sleep 2
  done
  return 1
}

# 0 when host NAMES resolve through the tunnel (retries: Android needs a moment after the switch).
# On failure DNS_RC holds curl's exit code (6 = could not resolve host).
dns_ready() {
  DNS_RC=0
  _n=0
  while [ $_n -lt "${DNS_TRIES:-3}" ]; do
    curl -4 -s -o /dev/null --connect-timeout 5 --max-time 8 https://www.cloudflare.com 2>/dev/null
    DNS_RC=$?
    [ $DNS_RC -eq 0 ] && return 0
    _n=$((_n + 1))
    [ $_n -lt "${DNS_TRIES:-3}" ] && sleep 2
  done
  return 1
}

# Can the saved proxy be used straight from this network (tunnel OFF)?  Sets PROBE_RC (curl exit code).
probe_proxy_direct() {
  PROBE_RC=1
  case "$PROXY_TYPE" in
    socks5) _sch="socks5h" ;;
    socks4) if is_ip "$PROXY_IP"; then _sch="socks4"; else _sch="socks4a"; fi ;;
    *)      _sch="$PROXY_TYPE" ;;
  esac
  set -- -4 -s --connect-timeout 8 --max-time 15 -x "$_sch://$PROXY_IP:$PROXY_PORT"
  if [ -n "$PROXY_USER" ]; then
    if [ "$PROXY_TYPE" = "socks4" ]; then set -- "$@" --proxy-user "$PROXY_USER:"
    else set -- "$@" --proxy-user "$PROXY_USER:$PROXY_PASS"; fi
  fi
  [ "$PROXY_INSECURE" = "1" ] && set -- "$@" --proxy-insecure
  T=$(curl "$@" https://1.1.1.1/cdn-cgi/trace 2>/dev/null); PROBE_RC=$?
  case "$T" in *ip=*) return 0 ;; esac
  return 1
}

proxy_probe_reason() {
  case "$PROBE_RC" in
    5|6|7|28) printf '%s' "cannot connect to it from this network (blocked by the ISP, or the proxy is down)" ;;
    97)       printf '%s' "it answered but rejected the handshake (wrong type, user or password?)" ;;
    56|52|55) printf '%s' "the connection was cut during the handshake (ISP/DPI block, or wrong type)" ;;
    *)        printf '%s' "curl exit code $PROBE_RC" ;;
  esac
}

# DNS servers Android currently hands out (one per line)
dns_servers() {
  dumpsys connectivity 2>/dev/null | grep -o 'DnsAddresses: \[[^]]*\]' \
    | sed 's/DnsAddresses: \[//; s/\]//; s#/##g; s/,/ /g' | tr -s ' ' '\n' | sed '/^$/d' | sort -u
}

# ---------------------------------------------------------------- start / stop / status

# Failure path: leave the phone online again (unless KEEP_ON_FAIL=1 asks to keep the tunnel for debugging)
rollback_start() {
  if [ "$KEEP_ON_FAIL" = "1" ]; then
    warn "KEEP_ON_FAIL=1: tunnel left running for debugging. See: logs | doctor | stop"
    return 1
  fi
  say "--- last log lines ---"; tail -n 15 "$LOG_FILE" 2>/dev/null
  is_helper_mode "$MODE" && { say "--- helper log ---"; tail -n 10 "$HELPER_LOG" 2>/dev/null; }
  stop_bypass
  warn "Start failed - your normal network is back. For details run: su -c 'sh $SELF doctor'"
  return 1
}

# The tunnel is up but no traffic passes. Try the sensible fallback, otherwise roll back.
handle_no_traffic() {
  case "$MODE" in
    both)
      warn "WARP works, but nothing passes through the proxy (down, blocked, or wrong type/credentials)."
      _fb=""
      if [ -z "$NOASK" ] && [ -t 0 ]; then
        confirm "Continue WITHOUT the proxy (WARP only)?" Y && _fb=1
      else
        info "Non-interactive start: falling back to WARP only."
        _fb=1
      fi
      if [ -n "$_fb" ]; then
        stop_bypass
        clear_proxy_vars
        NOASK=1
        MODE="warp"
        start_bypass; _rc=$?
        info "Your proxy is still saved. Retry later with: su -c 'sh $SELF all on'"
        return $_rc
      fi
      ;;
    proxy)
      warn "Nothing passes through the proxy (down, blocked, or wrong type/credentials)."
      if [ -z "$CHAIN_OFFERED" ] && [ -z "$NOASK" ] && [ -t 0 ]; then
        CHAIN_OFFERED=1
        if confirm "Try reaching the proxy THROUGH WARP instead (device -> WARP -> proxy)?" Y; then
          stop_bypass
          MODE="both"
          start_bypass
          return $?
        fi
      fi
      ;;
    dpi|xray|wireproxy)
      warn "The helper works on its own, but nothing passes once the whole device is routed into it."
      warn "Most likely the helper's own traffic loops back into the tunnel (process matching). Run: su -c 'sh $SELF doctor'"
      ;;
    *) warn "No traffic passes through WARP." ;;
  esac
  rollback_start
}

# prepare the local helper (ByeDPI / Xray-core / wireproxy) BEFORE the network is touched
prepare_helper() {
  case "$MODE" in
    dpi)
      ensure_bin byedpi
      HELPER_PORT="$DPI_PORT"
      STARTING=1; trap 'die "Interrupted."' INT TERM
      info "Starting ByeDPI (${DPI_ARGS:-$DEFAULT_DPI_ARGS})..."
      start_helper dpi || { tail -n 8 "$HELPER_LOG" 2>/dev/null; die "ByeDPI did not start."; }
      info "Checking that traffic passes through ByeDPI..."
      probe_helper "$HELPER_PORT" 3 || { tail -n 8 "$HELPER_LOG" 2>/dev/null; die "ByeDPI runs but no traffic passes (is the internet up? try another DPI_ARGS)."; }
      ok "ByeDPI works."
      ;;
    xray)
      ensure_bin xray
      XRAY_PORT="${XRAY_PORT:-10808}"
      HELPER_PORT="$XRAY_PORT"
      xray_build_config
      _t=$("$XRAY_BIN" run -test -c "$XRAY_CONF_OUT" 2>&1) || {
        case "$_t" in *"not defined"*|*"unknown"*) ;; *) say "$_t"; die "Xray-core rejected the config." ;; esac
      }
      STARTING=1; trap 'die "Interrupted."' INT TERM
      info "Starting Xray-core: $(xray_summary)"
      start_helper xray || { tail -n 8 "$HELPER_LOG" 2>/dev/null; die "Xray-core did not start."; }
      info "Checking that traffic passes through your server..."
      probe_helper "$HELPER_PORT" 3 || { tail -n 8 "$HELPER_LOG" 2>/dev/null; die "Xray-core runs but no traffic passes (server down / blocked / wrong link)."; }
      ok "Xray-core works."
      ;;
    wireproxy)
      ensure_bin wireproxy
      HELPER_PORT="$WP_PORT"
      STARTING=1; trap 'die "Interrupted."' INT TERM
      find_wp_endpoint || { tail -n 8 "$HELPER_LOG" 2>/dev/null; die "No WARP endpoint works from this network (WARP may be blocked by your ISP). Try Wi-Fi instead of mobile data (or the reverse), 'renew', or the 'warp' / 'dpi' modes."; }
      ;;
  esac
}

# MODE: warp | proxy | both | dpi | xray | wireproxy | "" (auto: plain 'start' -> asks about a proxy)
start_bypass() {
  ensure_bin singbox
  if is_running; then warn "Already running (mode: $(current_mode)). Use 'warp|proxy|all|dpi|xray|wireproxy on' to switch, or 'stop'."; return 0; fi

  case "$MODE" in
    warp|dpi|xray|wireproxy|vpn) clear_proxy_vars ;;
    proxy|both)              ensure_proxy ;;
    *)                       maybe_ask_proxy
                             if [ -n "$PROXY_IP" ]; then MODE="both"; else MODE="warp"; fi ;;
  esac
  case "$MODE" in
    proxy|both) validate_proxy || die "No proxy configured. Run: su -c 'sh $SELF proxy set'" ;;
  esac

  # Proxy-only: check BEFORE touching the network whether the proxy answers directly.
  # (Some ISPs block the direct connection, while the same proxy works through WARP.)
  if [ "$MODE" = "proxy" ]; then
    info "Checking that the proxy answers from this network..."
    if probe_proxy_direct; then
      ok "Proxy answers."
    else
      warn "The proxy does not answer directly: $(proxy_probe_reason)."
      if [ -z "$NOASK" ] && [ -t 0 ]; then
        CHAIN_OFFERED=1
        if confirm "Reach the proxy THROUGH WARP instead (device -> WARP -> proxy)?" Y; then MODE="both"; fi
      fi
    fi
  fi

  if is_helper_mode "$MODE"; then
    prepare_helper
  fi
  [ "$MODE" = "vpn" ] && prepare_vpn
  STARTING=1; trap 'die "Interrupted."' INT TERM

  build_config
  info "Validating config..."
  CHK=$("$SINGBOX_BIN" check -c "$CONFIG_FILE" 2>&1) || { say "$CHK"; die "Config is invalid."; }

  save_state
  block_ipv6

  case "$MODE" in warp|both|vpn)
    if [ -z "$WARP_FIXED" ]; then
      if ! find_warp_endpoint; then
        say "--- last log lines ---"; tail -n 15 "$LOG_FILE" 2>/dev/null
        die "No WARP endpoint is reachable from this network (WARP may be blocked by your ISP).
    Try: Wi-Fi instead of mobile data (or the reverse), 'renew', TUN_STACK=gvisor, or the proxy / dpi modes."
      fi
      [ -f "$WARP_OK_FILE" ] && { c=$(cat "$WARP_OK_FILE"); WARP_ENDPOINT="${c%:*}"; WARP_PORT="${c##*:}"; }
    fi ;;
  esac

  case "$MODE" in
    warp)      info "Starting tunnel: device -> WARP -> internet" ;;
    proxy)     info "Starting tunnel: device -> proxy -> internet" ;;
    both)      info "Starting tunnel: device -> WARP -> proxy -> internet" ;;
    dpi)       info "Starting tunnel: device -> ByeDPI -> internet" ;;
    xray)      info "Starting tunnel: device -> Xray-core -> internet" ;;
    wireproxy) info "Starting tunnel: device -> wireproxy (WARP) -> internet" ;;
    vpn)       info "Starting tunnel: VPN app ($VPN_PKG) -> WARP -> internet" ;;
  esac
  launch_core

  if ! is_running; then
    say "--- last log lines ---"; tail -n 15 "$LOG_FILE" 2>/dev/null
    die "sing-box failed to start."
  fi

  apply_private_dns

  printf '%s' "$MODE" > "$MODE_FILE"
  if [ "$MODE" = "proxy" ] || [ "$MODE" = "both" ]; then proxy_summary > "$ACTIVE_PROXY_FILE"; else rm -f "$ACTIVE_PROXY_FILE"; fi

  if [ "$MODE" = "vpn" ]; then
    STARTING=""; trap - INT TERM
    finish_vpn_start
    return $?
  fi

  if ! verify_tunnel; then
    STARTING=""; trap - INT TERM
    handle_no_traffic
    return $?
  fi
  STARTING=""; trap - INT TERM

  case "$MODE" in
    warp) ok "Tunnel is up (mode: warp). IP: $T_IP  Country: $T_LOC  WARP: $T_WARP" ;;
    wireproxy) ok "Tunnel is up (mode: wireproxy). IP: $T_IP  Country: $T_LOC  WARP: $T_WARP" ;;
    dpi)  ok "Tunnel is up (mode: dpi). IP: $T_IP  Country: $T_LOC  (your own IP - ByeDPI only defeats the ISP block, it does not hide you)" ;;
    xray) ok "Tunnel is up (mode: xray). Exit IP: $T_IP  Country: $T_LOC" ;;
    *)    ok "Tunnel is up (mode: $MODE). Exit IP: $T_IP  Country: $T_LOC  (WARP: $T_WARP - 'off' is expected here, the exit is the proxy)" ;;
  esac
  [ "$MODE" = "both" ]  && ok "Chain: device -> WARP -> $(proxy_summary)"
  [ "$MODE" = "proxy" ] && ok "Path: device -> $(proxy_summary)"
  [ "$MODE" = "xray" ]  && ok "Path: device -> $(xray_summary)"
  [ "$MODE" = "dpi" ]   && info "UDP (except QUIC) goes out directly; QUIC is blocked so browsers fall back to TCP."
  [ "$MODE" = "wireproxy" ] && info "wireproxy carries TCP only: UDP (except QUIC) goes out directly, outside WARP."

  if dns_ready; then
    ok "DNS works: names resolve through the tunnel."
  else
    warn "Traffic passes, but host NAMES do not resolve (curl exit ${DNS_RC:-?}) - browsers and apps will fail."
    warn "Wait ~20 s and retry. If it stays: su -c 'sh $SELF doctor'  (IPv6-only DNS on mobile data? try BLOCK_IPV6=0)"
  fi
  return 0
}

stop_bypass() {
  info "Stopping tunnel..."
  if [ "$VPN_STOP_APP" = "1" ] && [ "$(cat "$MODE_FILE" 2>/dev/null)" = "vpn" ]; then
    sysrun am force-stop "${VPN_PKG:-$DEFAULT_VPN_PKG}" >/dev/null 2>&1 && info "VPN app stopped."
  fi
  kill_core
  kill_helper
  cleanup_leftovers
  restore_system
  rm -f "$ACTIVE_PROXY_FILE" "$MODE_FILE"
  say "${RED}[-] Stopped. Network restored to previous settings.${NC}"
}

# switch_mode warp|proxy|both|dpi|xray|wireproxy : start it, or restart if another mode is running
switch_mode() {
  NEW="$1"
  if is_running; then
    if [ "$(current_mode)" = "$NEW" ]; then warn "Already running in '$NEW' mode."; return 0; fi
    stop_bypass
  fi
  MODE="$NEW"
  start_bypass
}

mode_label() {
  case "$1" in
    warp) printf 'WARP only' ;; proxy) printf 'proxy only' ;; both) printf 'WARP + proxy' ;;
    dpi) printf 'ByeDPI (anti-DPI)' ;; vpn) printf 'VPN app over WARP' ;; xray) printf 'Xray-core' ;; wireproxy) printf 'wireproxy (WARP, userspace)' ;;
    *) printf 'unknown' ;;
  esac
}

check_status() {
  if is_running; then
    ok "Status: RUNNING (PID $(cat "$PID_FILE"))"
    _m=$(current_mode)
    info "Mode      : $(mode_label "$_m")"
    if is_helper_mode "$_m"; then
      if helper_alive; then info "Helper    : running (PID $(cat "$HELPER_PID_FILE"))"
      else warn "Helper    : NOT running - traffic is blocked. Run: su -c 'sh $SELF restart'"; fi
    fi
    if [ "$_m" = "vpn" ]; then
      info "VPN app  : ${VPN_PKG:-$DEFAULT_VPN_PKG} (only this app is tunnelled through WARP)"
      info "Note     : this shell is NOT tunnelled, so check the IP from inside a browser while the VPN is connected."
      return 0
    fi
    TRACE=$(curl -4 -s --connect-timeout 6 --max-time 10 https://1.1.1.1/cdn-cgi/trace 2>/dev/null)
    [ -n "$TRACE" ] || TRACE=$(curl -4 -s --connect-timeout 6 --max-time 10 https://www.cloudflare.com/cdn-cgi/trace 2>/dev/null)
    if [ -n "$TRACE" ]; then
      info "Public IP : $(printf '%s\n' "$TRACE" | sed -n 's/^ip=//p')"
      info "Country   : $(printf '%s\n' "$TRACE" | sed -n 's/^loc=//p')"
      info "WARP      : $(printf '%s\n' "$TRACE" | sed -n 's/^warp=//p')  (on/plus = WARP is the exit; off is normal with a proxy / Xray / ByeDPI)"
      [ -s "$ACTIVE_PROXY_FILE" ] && info "Proxy     : $(cat "$ACTIVE_PROXY_FILE")" || info "Proxy     : none"
      [ "$_m" = "xray" ] && info "Xray      : $(xray_summary)"
      DNS_TRIES=1
      if dns_ready; then info "DNS       : names resolve"; else warn "DNS       : names do NOT resolve (curl exit $DNS_RC)"; fi
    else
      warn "Could not reach Cloudflare through the tunnel."
    fi
  else
    say "${RED}[-] Status: STOPPED${NC}"
  fi
}

show_logs() {
  _n="${1:-40}"; case "$_n" in ""|*[!0-9]*) _n=40 ;; esac
  [ -f "$LOG_FILE" ] && { say "${CYAN}--- sing-box (last $_n lines) ---${NC}"; tail -n "$_n" "$LOG_FILE"; } || warn "No sing-box log yet."
  [ -s "$HELPER_LOG" ] && { say "${CYAN}--- helper (ByeDPI / Xray-core / wireproxy) ---${NC}"; tail -n 30 "$HELPER_LOG"; }
  return 0
}

# Everything needed to find a problem. Prints no passwords or keys.
doctor() {
  say "${CYAN}=== Root Network Unblocker v$VERSION - diagnostics ===${NC}"
  say "Device       : $(getprop ro.product.manufacturer 2>/dev/null) $(getprop ro.product.model 2>/dev/null) | Android $(getprop ro.build.version.release 2>/dev/null) | $(uname -m) | kernel $(uname -r)"
  say "Root         : $(id 2>/dev/null)"
  if [ -x "$SINGBOX_BIN" ]; then say "sing-box     : $("$SINGBOX_BIN" version 2>/dev/null | head -n1)"; else say "sing-box     : NOT installed (run: install)"; fi
  if [ -x "$XRAY_BIN" ]; then say "Xray-core    : $("$XRAY_BIN" version 2>/dev/null | head -n1)"; else say "Xray-core    : NOT installed (run: install xray)"; fi
  if [ -x "$DPI_BIN" ]; then say "ByeDPI       : installed"; else say "ByeDPI       : NOT installed (run: install byedpi)"; fi
  if [ -x "$WP_BIN" ]; then say "wireproxy    : installed"; else say "wireproxy    : NOT installed (run: install wireproxy)"; fi
  if [ -f "$CRED_FILE" ]; then say "WARP account : present"; else say "WARP account : missing (run: install / renew)"; fi
  say "WARP endpoint: $(cat "$WARP_OK_FILE" 2>/dev/null || echo 'not searched yet')"
  if [ -n "$PROXY_IP" ]; then
    _auth="no"; [ -n "$PROXY_USER" ] && _auth="yes"
    say "Saved proxy  : ${PROXY_TYPE:-?}://$PROXY_IP:$PROXY_PORT (auth: $_auth)"
  else
    say "Saved proxy  : none"
  fi
  say "Saved Xray   : $(xray_summary)"
  say "VPN app      : ${VPN_PKG:-$DEFAULT_VPN_PKG} $(pkg_installed "${VPN_PKG:-$DEFAULT_VPN_PKG}" && echo '(installed)' || echo '(not installed)')"
  if is_running; then say "Tunnel       : RUNNING, mode $(current_mode), PID $(cat "$PID_FILE")"; else say "Tunnel       : stopped"; fi
  if helper_alive; then say "Helper       : running, PID $(cat "$HELPER_PID_FILE")"; else say "Helper       : not running"; fi
  say "tun0         : $(ip addr show tun0 2>/dev/null | grep 'inet ' | tr -s ' ' | head -n1)"
  say "Private DNS  : mode=$(asettings get global private_dns_mode 2>/dev/null) host=$(asettings get global private_dns_specifier 2>/dev/null)"
  _ds=$(dns_servers | tr '\n' ' ')
  say "System DNS   : ${_ds:-unknown}"
  if [ -n "$_ds" ] && ! printf '%s' "$_ds" | grep -Eq '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+'; then
    warn "All system DNS servers are IPv6. With IPv6 blocked, lookups fail: try BLOCK_IPV6=0"
  fi
  say "IPv6 block   : $(ip6tables -S "$V6_CHAIN" 2>/dev/null | grep -c '^-A') rule(s) in chain $V6_CHAIN"
  say "ip rules     :"; ip rule show 2>/dev/null | head -n 14 | sed 's/^/   /'
  say "${CYAN}--- tests ---${NC}"
  TRACE=$(curl -4 -s --connect-timeout 6 --max-time 10 https://1.1.1.1/cdn-cgi/trace 2>/dev/null); _rc=$?
  if printf '%s' "$TRACE" | grep -q '^ip='; then
    say "IP traffic   : OK  (ip=$(printf '%s\n' "$TRACE" | sed -n 's/^ip=//p') loc=$(printf '%s\n' "$TRACE" | sed -n 's/^loc=//p') warp=$(printf '%s\n' "$TRACE" | sed -n 's/^warp=//p'))"
  else
    say "IP traffic   : FAILED (curl exit $_rc)"
  fi
  curl -4 -s -o /dev/null --connect-timeout 5 --max-time 8 https://www.cloudflare.com 2>/dev/null; _rc=$?
  if [ $_rc -eq 0 ]; then say "Name lookup  : OK"; else say "Name lookup  : FAILED (curl exit $_rc; 6 = DNS lookup failed, 28 = timeout)"; fi
  if is_running && is_helper_mode "$(current_mode)"; then
    if grep -qi 'process' "$LOG_FILE" 2>/dev/null; then say "Process match: sing-box logged a process-search message - see the log below"; fi
    say "Process match: the helper's own traffic is excluded by process name (needs /proc access as root)"
  fi
  if [ -n "$PROXY_IP" ] && [ -n "$PROXY_PORT" ]; then
    if is_running; then
      say "Proxy direct : skipped while the tunnel is running (run 'stop' first to test it)"
    else
      [ -n "$PROXY_TYPE" ] || PROXY_TYPE="http"
      if probe_proxy_direct; then say "Proxy direct : OK (reachable from this network)"; else say "Proxy direct : FAILED - $(proxy_probe_reason). Try: all on"; fi
    fi
  fi
  say "${CYAN}--- last sing-box log lines ---${NC}"
  tail -n 15 "$LOG_FILE" 2>/dev/null
  if [ -s "$HELPER_LOG" ]; then say "${CYAN}--- last helper log lines ---${NC}"; tail -n 10 "$HELPER_LOG" 2>/dev/null; fi
  say "${CYAN}Paste this output when asking for help (it contains no passwords).${NC}"
}

# ---------------------------------------------------------------- warp / proxy / all / dpi / xray / wireproxy commands

# mode_cmd MODE "label" ACTION   (on | off | status)
mode_cmd() {
  case "$3" in
    on)  switch_mode "$1" ;;
    off|stop)
      if [ "$(current_mode)" = "$1" ]; then stop_bypass
      else warn "$2 is not running. (To repair a crashed tunnel use: su -c 'sh $SELF stop')"; fi ;;
    status|"") check_status ;;
    *) die "Usage: $2 on | off | status" ;;
  esac
}

warp_cmd() {
  case "$1" in
    on)  switch_mode warp ;;
    off)
      case "$(current_mode)" in
        warp) stop_bypass ;;
        both) info "Turning WARP off, keeping the proxy..."; switch_mode proxy ;;
        *)    warn "WARP is not running." ;;
      esac ;;
    status|"") check_status ;;
    *) die "Usage: warp on | warp off | warp status" ;;
  esac
}

proxy_cmd() {
  case "$1" in
    on)  switch_mode proxy ;;
    off|stop)
      case "$(current_mode)" in
        proxy) stop_bypass ;;
        both)  info "Turning the proxy off, keeping WARP..."; switch_mode warp ;;
        *)     warn "The proxy is not running." ;;
      esac ;;
    set)
      [ -t 0 ] || die "'proxy set' needs an interactive terminal (or edit $USER_CONF)."
      proxy_wizard
      save_proxy_conf
      ok "Proxy saved: $(proxy_summary)"
      CM=$(current_mode)
      case "$CM" in
        proxy|both)
          confirm "Tunnel is running. Restart now to apply the new proxy?" Y && { stop_bypass; MODE="$CM"; start_bypass; } ;;
        warp) info "Use 'proxy on' (proxy only) or 'all on' (WARP + proxy) to start it." ;;
        *)    info "Start it with: proxy on   |   all on" ;;
      esac
      ;;
    clear|remove)
      remove_proxy_conf
      clear_proxy_vars
      ok "Saved proxy removed."
      case "$(current_mode)" in
        proxy) stop_bypass ;;
        both)  info "Restarting with WARP only..."; switch_mode warp ;;
      esac
      ;;
    status|"")
      if [ -n "$PROXY_IP" ]; then info "Saved proxy  : $(proxy_summary)"; else info "Saved proxy  : none"; fi
      if is_running && [ -s "$ACTIVE_PROXY_FILE" ]; then info "Active proxy : $(cat "$ACTIVE_PROXY_FILE")"; else info "Active proxy : none"; fi
      ;;
    *) die "Usage: proxy on | proxy off | proxy set | proxy clear | proxy status" ;;
  esac
}

all_cmd() {
  case "$1" in
    on)  switch_mode both ;;
    off|stop)
      # also cleans up after a crashed / killed tunnel (stale tun0, ip rules, IPv6 rule, Private DNS, helper)
      if is_running || [ -f "$STATE_FILE" ] || [ -f "$HELPER_PID_FILE" ] || ip link show tun0 >/dev/null 2>&1; then stop_bypass; else warn "Nothing is running."; fi ;;
    status|"") check_status ;;
    *) die "Usage: all on | all off | all status" ;;
  esac
}

xray_cmd() {
  case "$1" in
    on|off|stop) mode_cmd xray "Xray-core" "$1" ;;
    status|"")
      info "Saved Xray server: $(xray_summary)"
      if is_running && [ "$(current_mode)" = "xray" ]; then check_status; fi ;;
    set)
      [ -t 0 ] || die "'xray set' needs an interactive terminal (or set XRAY_LINK in $USER_CONF)."
      xray_wizard
      if [ "$(current_mode)" = "xray" ]; then
        confirm "Tunnel is running. Restart now to apply the new server?" Y && { stop_bypass; MODE="xray"; start_bypass; }
      else
        info "Start it with: xray on"
      fi ;;
    clear|remove)
      conf_del 'XRAY_(LINK|CONFIG)'; XRAY_LINK=""; XRAY_CONFIG=""
      ok "Saved Xray server removed."
      if [ "$(current_mode)" = "xray" ]; then stop_bypass; fi ;;
    *) die "Usage: xray on | xray off | xray set | xray clear | xray status" ;;
  esac
}

# ---------------------------------------------------------------- autostart / uninstall

# autostart on [warp|proxy|all|dpi|xray|wireproxy]   (no mode = same as plain 'start --no-ask')
autostart() {
  case "$1" in
    on)
      case "$2" in
        "")                          _cmd="start" ;;
        warp|proxy|dpi|xray|wireproxy|vpn) _cmd="$2 on" ;;
        all|both)                    _cmd="all on" ;;
        *) die "Usage: autostart on [warp|proxy|all|dpi|xray|wireproxy|vpn] | autostart off" ;;
      esac
      [ -d /data/adb/service.d ] || mkdir -p /data/adb/service.d
      cat > "$BOOT_HOOK" <<EOF
#!/system/bin/sh
until [ "\$(getprop sys.boot_completed)" = "1" ]; do sleep 5; done
sleep 20
sh $SELF $_cmd --no-ask >> $WORK_DIR/boot.log 2>&1
EOF
      chmod 755 "$BOOT_HOOK"
      ok "Autostart enabled ($BOOT_HOOK): $_cmd. Needs Magisk / KernelSU / APatch."
      [ -z "$2" ] && info "At boot: WARP + proxy if a proxy is saved in $USER_CONF (falls back to WARP only if the proxy fails), otherwise WARP only."
      ;;
    off) rm -f "$BOOT_HOOK"; ok "Autostart disabled." ;;
    *) die "Usage: autostart on [mode] | autostart off" ;;
  esac
}

uninstall_all() {
  is_running && stop_bypass
  kill_helper
  rm -f "$BOOT_HOOK"
  rm -rf "$WORK_DIR"
  [ -n "$PURGE" ] && rm -f "$CRED_FILE" "$USER_CONF"
  ok "Uninstalled. (WARP account and saved settings kept in /data/adb; use PURGE=1 to delete them too.)"
}

usage() {
  say "${CYAN}Root Network Unblocker v$VERSION${NC}  (sing-box + Xray-core + ByeDPI + wireproxy + WARP, all device traffic)"
  say ""
  say "${CYAN}WARP only${NC}  (device -> WARP)"
  say "  su -c 'sh $SELF warp on'"
  say "  su -c 'sh $SELF warp off'"
  say "${CYAN}ByeDPI anti-DPI${NC} (device -> ByeDPI; unblocks ISP-blocked sites locally)"
  say "  su -c 'sh $SELF dpi on'"
  say "  su -c 'sh $SELF dpi off'"
  say "${CYAN}Xray-core${NC}  (device -> your server; vless:// vmess:// trojan:// ss:// link)"
  say "  su -c 'sh $SELF xray set'       ${YELLOW}# paste the link (or the path of an Xray .json)${NC}"
  say "  su -c 'sh $SELF xray on'"
  say "  su -c 'sh $SELF xray off'"
  say "${CYAN}wireproxy${NC} (device -> WARP in userspace -> internet)"
  say "  su -c 'sh $SELF wireproxy on'"
  say "  su -c 'sh $SELF wireproxy off'"
  say "${CYAN}VPN app over WARP${NC} (e.g. Mysterium: WARP starts first, then the VPN app opens and connects through it)"
  say "  su -c 'sh $SELF vpn set'        ${YELLOW}# choose the VPN app (default: Mysterium)${NC}"
  say "  su -c 'sh $SELF vpn scan [word]'  ${YELLOW}# shows which apps the script can see${NC}"
  say "  su -c 'sh $SELF vpn on'"
  say "  su -c 'sh $SELF vpn off'"
  say "${CYAN}Proxy only${NC} (device -> proxy)"
  say "  su -c 'sh $SELF proxy set'      ${YELLOW}# socks5 | socks4 | http | https, ip, port, user/pass${NC}"
  say "  su -c 'sh $SELF proxy on'"
  say "  su -c 'sh $SELF proxy off'"
  say "  su -c 'sh $SELF proxy clear'    ${YELLOW}# forget the saved proxy${NC}"
  say "${CYAN}WARP + proxy together${NC} (device -> WARP -> proxy)"
  say "  su -c 'sh $SELF all on'         ${GREEN}# start both${NC}"
  say "  su -c 'sh $SELF all off'        ${RED}# stop both, restore the network${NC}"
  say ""
  say "  su -c 'sh $SELF install [all|singbox|xray|byedpi|wireproxy|warp]'"
  say "  su -c 'sh $SELF status|doctor|renew|restart'   |   logs [lines]"
  say "  Debug a hanging app: su -c 'SB_LOG=info sh $SELF vpn on'  then open the app and run: logs 80"
  say "  su -c 'sh $SELF start [--no-ask]'   ${YELLOW}# classic: asks about a proxy${NC}"
  say "  su -c 'sh $SELF stop'               ${YELLOW}# stops everything (also repairs a crashed tunnel)${NC}"
  say "  su -c 'sh $SELF autostart on [warp|proxy|all|dpi|xray|wireproxy|vpn]'   |   autostart off"
  say "  su -c 'sh $SELF uninstall'"
  say "Env: PROXY_TYPE PROXY_IP PROXY_PORT PROXY_USER PROXY_PASS PROXY_SNI PROXY_INSECURE=1"
  say "     XRAY_LINK  XRAY_CONFIG  XRAY_PORT  DPI_ARGS  DPI_PORT  DPI_TEST_URL  WP_PORT  VPN_PKG  VPN_STOP_APP=1"
  say "     BLOCK_IPV6=0 (do not block IPv6)  HIDE_PASS=1 (hide password while typing)"
  say "     PRIVATE_DNS=keep (do not touch Android Private DNS)  KEEP_ON_FAIL=1 (keep a failed tunnel for debugging)"
  say "     WARP_PORT (2408|500|1701|4500)  WARP_ENDPOINT  TUN_STACK (system|gvisor)  FORCE=1"
  say "     SB_VER SB_URL  XRAY_VER XRAY_URL  WP_VER WP_URL  BYEDPI_REF BYEDPI_URL BYEDPI_BIN  GH_MIRROR=<prefix for GitHub links>"
}

# ---- main ----
case "$1" in
  ""|help|-h|--help) usage; exit 0 ;;
  version|-v|--version) say "Root Network Unblocker v$VERSION"; exit 0 ;;
esac

[ "$(id -u)" -eq 0 ] || die "Root access required. Run with: su -c 'sh $SELF $1'"

PROXY_EXPLICIT=""; [ -n "$PROXY_IP" ] && PROXY_EXPLICIT=1   # proxy given on the command line
load_user_conf
WARP_FIXED=""; [ -n "$WARP_ENDPOINT$WARP_PORT" ] && WARP_FIXED=1   # user pinned an endpoint/port -> no auto-search
SB_VER="${SB_VER:-1.10.1}"
WP_VER="${WP_VER:-1.0.9}"
WARP_ENDPOINT="${WARP_ENDPOINT:-162.159.192.1}"
WARP_PORT="${WARP_PORT:-2408}"
TUN_STACK="${TUN_STACK:-system}"
PRIVATE_DNS="${PRIVATE_DNS:-off}"
XRAY_PORT="${XRAY_PORT:-10808}"
DPI_PORT="${DPI_PORT:-10801}"
WP_PORT="${WP_PORT:-40000}"
MODE=""
CHAIN_OFFERED=""

for _arg in "$@"; do
  case "$_arg" in --no-ask|--yes|-y) NOASK=1 ;; esac
done

case "$1" in
  install)        install_cmd "$2" ;;
  start)          start_bypass ;;
  stop)           all_cmd off ;;
  restart)        NOASK=1; MODE="$(current_mode)"; is_running && stop_bypass; start_bypass ;;
  status)         check_status ;;
  logs)           show_logs "$2" ;;
  doctor)         doctor ;;
  renew)          renew_warp ;;
  warp)           warp_cmd "$2" ;;
  proxy)          proxy_cmd "$2" ;;
  all|both)       all_cmd "$2" ;;
  dpi|byedpi)     mode_cmd dpi "ByeDPI" "$2" ;;
  xray)           xray_cmd "$2" ;;
  wireproxy|wp)   mode_cmd wireproxy "wireproxy" "$2" ;;
  vpn)            vpn_cmd "$2" "$3" ;;
  autostart)      autostart "$2" "$3" ;;
  uninstall)      uninstall_all ;;
  *)              usage; exit 1 ;;
esac
