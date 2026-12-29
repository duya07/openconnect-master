#!/bin/bash
# =================================================================
#   OpenConnect Master Manager - v8.3.0
#   - New: systemd management (ocm.service). openconnect now runs in the foreground and is reconnected
#     automatically according to why it exited (server session expiry / network error / auth failure are handled separately); netns and proxies stay up while reconnecting;
#     closing SSH no longer affects the VPN.
#   - New: built-in long-term diagnostic log (ocm-watch.service): periodic samples, events, incident snapshots, reports.
#   - New: 🔧 Settings menu + /etc/oc-master/settings.conf - every tunable has a description and choices;
#     a summary is shown before starting: start directly / change settings first / override for this run only.
#   - New: command-line interface (ocm -h): start / stop / restart / status / log / heal / config / accounts.
#   - Changed: netns mode no longer enables host-wide IPv6 forwarding by default (can be enabled in settings); the VPN password is no longer exported
#     into child process environments; the account list and status area no longer show passwords in clear text.
#   - Kept: Default global / ocproxy / Netns modes; SSH protection routes; socat / iptables forwarding backends.
# =================================================================
set -euo pipefail

# --- Global Configuration ---
VERSION="8.3.0"
VR_TAG="OC-Master-v${VERSION}"
SCRIPT_PATH="$(readlink -f "$0")"
PID_FILE="/var/run/oc_manager.pid"
GOST_PID_FILE="/var/run/oc_gost.pid"
SOCAT_PID_FILE="/var/run/oc_socat.pid"
SOCAT_PID_FILE_V6="${SOCAT_PID_FILE}.v6"
STATE_FILE="/var/run/oc_manager.state"
# setup_netns turns the kernel forwarding switches on; the previous values are recorded here and cleanup_netns restores them
SYSCTL_STATE_FILE="/var/run/oc_manager.sysctl"
ACCOUNTS_FILE="/root/.vpn_accounts.env"
SHORTCUT_PATH="/usr/local/bin/ocm"
# Dependency marker: records only dependencies "installed by this script" (uninstall uses it to choose remove-by-default vs keep-by-default)
DEPS_STATE_DIR="/var/lib/oc-master"
DEPS_MARK_FILE="${DEPS_STATE_DIR}/installed-deps"
HOSTNET_SAVED="${DEPS_STATE_DIR}/host-net.saved" # default route and DNS as they were before Default mode changed them (600); deleted once restored

# --- v8: settings / runtime / logs ---
CONF_DIR="/etc/oc-master"
SETTINGS_FILE="${CONF_DIR}/settings.conf"
PROXIES_FILE="${CONF_DIR}/proxies.conf"  # fallback proxy list (600, contains plaintext passwords; used when kill switch = proxy)
RUN_DIR="/run/oc-master"
RUN_PROFILE="${RUN_DIR}/run.conf"        # effective settings of the current start (600; no VPN password)
WATCH_VER_FILE="${RUN_DIR}/watch.version" # version of the running watch service; no such file = an older version
PHASE_FILE="${RUN_DIR}/phase"            # supervisor phase: starting/connecting/up/reconnecting/stopping/stopped/failed:<reason>
RESTART_REQ="${RUN_DIR}/restart-request" # watch process requests a soft reconnect
PLANNED_REQ="${RUN_DIR}/planned-restart" # planned restart started by the supervisor itself (vs. server termination / soft reconnect)
FB_STATE_FILE="${RUN_DIR}/fallback"          # exists while falling back: start-time IP:port display-name
FB_GOST_PID_FILE="${RUN_DIR}/fallback-gost.pid"
EGRESS_BAD="${RUN_DIR}/egress-bad"           # present while logged in without internet access: time and reason. The supervisor then uses a fallback proxy
FB_YAML="${RUN_DIR}/fallback-gost.yaml"      # config of the fallback gost (600, contains proxy passwords; deleted as soon as gost has started)
MAIN_YAML="${RUN_DIR}/main-gost.yaml"        # config of the main gost (600, contains the SOCKS5 password; deleted once gost has started)
FAILSAFE_JOB="${RUN_DIR}/failsafe.job"   # number of the Default mode failsafe job (at) (600)
SESSION_LOG="${RUN_DIR}/oc-session.log"  # output of the current openconnect run (used to classify the exit reason)
LOG_DIR="/var/log/oc-master"
EVENTS="${LOG_DIR}/events.log"
SAMPLES="${LOG_DIR}/samples.log"
OCLOG="${LOG_DIR}/openconnect.log"
INC_DIR="${LOG_DIR}/incidents"
LAUNCH_DIR="${LOG_DIR}/launch"
WATCH_LIB="${DEPS_STATE_DIR}/watch"
SVC_MAIN="ocm.service"
SVC_WATCH="ocm-watch.service"
UNIT_DIR="/etc/systemd/system"
START_TIMEOUT=90                         # max time (seconds) ocm start waits for the tunnel to come up
NOTIFY_AFTER_MIN=180                     # minimum for NOTIFY_AFTER (seconds): starting and planned restarts can take over a minute, anything shorter would cause false alarms
SESSION_RESTART_MIN=600                  # shortest session length (seconds) for planned restarts, so a tiny value cannot cause repeated logins
STABLE_SECS=300                          # once a tunnel has been up this long (seconds), reconnect backoff starts over
OC_TUN_DEFAULT="ocmtun0"                 # tunnel interface name in Default global mode (in netns mode it lives in the namespace and is still tun0)

# --- Routing & Network Config ---
RT4_ID=100; RT4_NAME="vps_return4"
RT6_ID=101; RT6_NAME="vps_return6"
NETNS_NAME="ocm_vpn_space"
VETH_HOST="veth_ocm_h"
VETH_NS="veth_ocm_ns"
VETH_HOST_IP="192.168.200.1"
VETH_NS_IP="192.168.200.2"
VETH_SUBNET="192.168.200.0/24"

# --- Command Paths ---
IP_CMD="$(command -v ip || echo /sbin/ip)"
IPTABLES_CMD="$(command -v iptables || echo /sbin/iptables)"
CURL_CMD="$(command -v curl || echo /usr/bin/curl)"

# --- Styles & Logging ---
C_RESET='\033[0m'; C_BOLD='\033[1m'; C_GREY='\033[90m'
C_RED='\033[31m'; C_GREEN='\033[32m'; C_YELLOW='\033[33m'; C_CYAN='\033[36m'
# No color codes when not on a terminal (systemd / pipes), so log files stay clean
if [ ! -t 1 ]; then C_RESET=''; C_BOLD=''; C_GREY=''; C_RED=''; C_GREEN=''; C_YELLOW=''; C_CYAN=''; fi
log()      { echo -e "${C_GREEN}✅ [$VR_TAG] $1${C_RESET}"; }
log_err()  { echo -e "${C_RED}❌ [$VR_TAG] $1${C_RESET}" >&2; }
log_info() { echo -e "${C_CYAN}ℹ️  [$VR_TAG] $1${C_RESET}"; }
log_warn() { echo -e "${C_YELLOW}⚠️  [$VR_TAG] $1${C_RESET}"; }
title()    { echo -e "${C_BOLD}$1${C_RESET}"; }
sep()      { echo -e "${C_GREY}--------------------------------------------------------${C_RESET}"; }
check_root(){ [ "$EUID" -eq 0 ] || { log_err "Please run as root"; exit 1; }; }

# Event log: one event per line, time taken with builtins only (on stop SIGTERM goes to the whole cgroup, so $(...) would race)
ev() {
  local _t _e
  printf -v _t '%(%Y-%m-%dT%H:%M:%S%z)T' -1; printf -v _e '%(%s)T' -1
  mkdir -p "$LOG_DIR" 2>/dev/null || true
  printf '%s e=%s %s\n' "$_t" "$_e" "$*" >> "$EVENTS" 2>/dev/null || true
  return 0
}
now_s() { printf '%(%s)T' -1; }
# Seconds since boot: not affected by clock adjustments
up_s() { local u; read -r u _ < /proc/uptime; echo "${u%%.*}"; }
fmt_dur() { # seconds -> 1d02h03m / 1h02m03s / 2m03s / 5s
  local s=${1:-0} d h m; [[ "$s" =~ ^[0-9]+$ ]] || { echo "$s"; return; }
  d=$((s/86400)); h=$((s%86400/3600)); m=$((s%3600/60)); s=$((s%60))
  if [ $d -gt 0 ]; then printf '%dd%02dh%02dm' $d $h $m
  elif [ $h -gt 0 ]; then printf '%dh%02dm%02ds' $h $m $s
  elif [ $m -gt 0 ]; then printf '%dm%02ds' $m $s
  else printf '%ds' $s; fi
}
# Redaction: passwords/passphrases/cookies/session tokens are always replaced (openconnect HTTP exchanges may contain DSID etc.)
redact() {
  sed -E 's/((proxy-)?authorization[[:space:]]*[:=][[:space:]]*).*/\1<redacted>/I; s/((set-)?cookie:[[:space:]]*).*/\1<redacted>/I; s/((pass(word|wd)?|cookie|DSID|DSFirstAccess|DSLastAccess|DSSignInURL|token|secret|authorization|SOCKS_PASS)[[:space:]]*[:=][[:space:]]*)[^[:space:];&]+/\1<redacted>/Ig'
}
# Mask process arguments: user:pass@ and everything after ? in URLs, and openconnect options that carry credentials.
# $1=oc: the whole text is openconnect arguments (display of extra args); otherwise (snapshots) -p / -C / -F are masked only on openconnect command lines, so the -p of other commands stays
_redact_args() {
  local at='\#(^|[[:space:]/])openconnect[[:space:]]|--oc-args#'; [ "${1:-}" != oc ] || at=""
  sed -E 's#://[^/[:space:]]*@#://<redacted>@#g; s#(://[^[:space:]?]*\?)[^[:space:]]+#\1<redacted>#g; s/(--(token-secret|cookie|passwd|password|key-password|mca-key-password|form-entry|proxy-user))([= ]+)[^[:space:]]+/\1\3<redacted>/g
    '"$at"'s/((^|[[:space:]])-[bdDhlqSvV]*[pCF][[:space:]]*)[^[:space:]]+/\1<redacted>/g'
}
# For showing the extra probe URL: whatever follows ? may be a token, so it is always masked
_redact_url() { sed -E 's/\?.+/?<redacted>/' | _redact_args; }
# Config-change event: keys that may carry credentials only say "changed", others log old and new values. $1=key $2=old $3=new
_cfg_ev() {
  case "$1" in
    SOCKS_USER|SOCKS_PASS|SOCKS_AUTH|OC_EXTRA|EXTRA_PROBE_URL|NOTIFY_CMD) ev "CONFIG $1 changed" ;;
    *) ev "CONFIG $1: $2 -> $3" ;;
  esac
}

# --- ocm shortcut command ---
# A symlink rather than a copy: the script resolves its real path with readlink -f "$0", so
# calling it via /usr/local/bin/ocm behaves exactly the same (menu, ocm stop, _internal_* all work).
# Only links that "already point to this script" are taken over; a real file with the same name is never overwritten.
install_shortcut() {
  local quiet="${1:-}"
  local current=""
  if [ -L "$SHORTCUT_PATH" ]; then
    current="$(readlink -f "$SHORTCUT_PATH" 2>/dev/null || true)"
    if [ "$current" = "$SCRIPT_PATH" ]; then
      [ -n "$quiet" ] || log "Shortcut command is already in place: ${SHORTCUT_PATH}"
      return 0
    fi
    log_err "${SHORTCUT_PATH} is a symlink pointing elsewhere (${current:-unknown}), refusing to overwrite."
    return 1
  fi
  if [ -e "$SHORTCUT_PATH" ]; then
    log_err "${SHORTCUT_PATH} already exists and is not a symlink, refusing to overwrite."
    return 1
  fi
  # A symlink requires the target itself to be executable. The normal install flow already does chmod +x, but if the script was
  # started as `bash oc_master.sh`, the exec bit may still be missing, so add it here.
  [ -x "$SCRIPT_PATH" ] || chmod +x "$SCRIPT_PATH" 2>/dev/null || true
  if [ ! -x "$SCRIPT_PATH" ]; then
    log_err "The script is not executable, so the shortcut would not work: ${SCRIPT_PATH}"
    return 1
  fi
  ln -s "$SCRIPT_PATH" "$SHORTCUT_PATH" || { log_err "Failed to create shortcut command: ${SHORTCUT_PATH}"; return 1; }
  log "Shortcut command installed: ${SHORTCUT_PATH} -> ${SCRIPT_PATH}"
  log_info "From now on you can simply run: ocm   or   ocm stop"
}

remove_shortcut() {
  local current=""
  [ -L "$SHORTCUT_PATH" ] || return 0
  current="$(readlink -f "$SHORTCUT_PATH" 2>/dev/null || true)"
  [ "$current" = "$SCRIPT_PATH" ] && { rm -f "$SHORTCUT_PATH"; log "Removed shortcut command ${SHORTCUT_PATH}"; }
  return 0
}

# Make sure the shortcut exists whenever the script starts (it no longer takes a menu item). Left alone in these cases:
#   - the script itself lives in /tmp or another temp dir (just downloaded, or under test) -> no link to a temp file
#   - a real file with the same name, or a symlink pointing elsewhere -> may belong to another program, never overwritten
# Only a "dangling link" is taken over: that is debris left after this script was moved/deleted.
_ensure_shortcut() {
  local tgt=""
  case "$SCRIPT_PATH" in /tmp/*|/var/tmp/*) return 0 ;; esac
  if [ -L "$SHORTCUT_PATH" ]; then
    tgt="$(readlink -f "$SHORTCUT_PATH" 2>/dev/null || true)"
    [ -n "$tgt" ] && return 0
    rm -f "$SHORTCUT_PATH" 2>/dev/null || return 0
  elif [ -e "$SHORTCUT_PATH" ]; then
    return 0
  fi
  install_shortcut quiet >/dev/null 2>&1 || true
  return 0
}

# One-line summary for the main menu status area (plain text, the caller adds color)
_shortcut_state() {
  local tgt="" base=""
  if [ -L "$SHORTCUT_PATH" ]; then
    tgt="$(readlink -f "$SHORTCUT_PATH" 2>/dev/null || true)"
    if [ "$tgt" = "$SCRIPT_PATH" ]; then echo "ocm ✓"
    elif [ -n "$tgt" ]; then base="$(basename "$tgt")"; echo "ocm → ${base}"
    else echo "ocm dangling link"; fi
  elif [ -e "$SHORTCUT_PATH" ]; then
    echo "ocm not linked to this script"
  else
    echo "ocm not installed"
  fi
  return 0
}

# --- Dependency check ---
_mark_dep_installed() {
  local name="$1"
  mkdir -p "$DEPS_STATE_DIR" 2>/dev/null || return 0
  if ! grep -qxF "$name" "$DEPS_MARK_FILE" 2>/dev/null; then
    echo "$name" >> "$DEPS_MARK_FILE" 2>/dev/null || true
  fi
  return 0
}
# 0 = this dependency was installed by this script; non-0 = it was already there (or the marker file does not exist)
_dep_installed_by_us() { grep -qxF "$1" "$DEPS_MARK_FILE" 2>/dev/null; }

# Removable dependencies: marker name|command|purpose. iptables/iproute2 are system basics and not listed.
_DEPS_LIST=(
  "openconnect|openconnect|VPN client (needed by all three modes)"
  "ocproxy|ocproxy|ocproxy mode"
  "gost|gost|SOCKS5 server for Netns mode"
  "socat|socat|port forwarding for Netns mode (preferred, provides both IPv4/IPv6 entry points; without it menu 3 cannot start, use the kernel forwarding of menu 4 instead)"
)

# Menu 8: scan the current state first, then decide what to install
show_deps() {
  local entry name cmd desc state
  title "📦 Dependency status:"
  for entry in "${_DEPS_LIST[@]}"; do
    IFS='|' read -r name cmd desc <<< "$entry"
    if command -v "$cmd" &>/dev/null; then
      if _dep_installed_by_us "$name"; then
        state="${C_GREEN}✔ installed${C_RESET} ${C_GREY}(installed by this script, safe to remove on uninstall)${C_RESET}"
      else
        state="${C_GREEN}✔ installed${C_RESET} ${C_YELLOW}(installed by you, kept by default on uninstall)${C_RESET}"
      fi
    else
      state="${C_RED}✘ missing${C_RESET}"
    fi
    # Note the echo -e: the color variables hold a literal \033[...m, and printf %s does not interpret escapes
    printf '  %-12s ' "$name"
    echo -e "${desc}  ${state}"
  done
  sep
}
manage_deps() {
  show_deps
  local entry name cmd desc todo=() ans
  for entry in "${_DEPS_LIST[@]}"; do
    IFS='|' read -r name cmd desc <<< "$entry"
    command -v "$cmd" &>/dev/null || todo+=("$entry")
  done
  if [ ${#todo[@]} -eq 0 ]; then log "All dependencies are present, nothing to install."; return 0; fi
  log_warn "${#todo[@]} dependenc(ies) missing."
  read -rp "Install the missing dependencies now? [Y/n]: " ans || ans=""
  [[ "$ans" =~ ^[nN]$ ]] && { log_info "Installation skipped."; return 0; }
  for entry in "${todo[@]}"; do
    IFS='|' read -r name cmd desc <<< "$entry"
    if [ "$name" = "gost" ]; then
      _install_gost_now || true
    else
      _pkg_install "$name"
      if command -v "$cmd" &>/dev/null; then _mark_dep_installed "$name"; log "$name installed."
      else log_err "Failed to install $name, please install it manually."; fi
    fi
  done
  sep; show_deps
}

_pkg_install() {
  local pkg="$1"
  log_info "Installing $pkg..."
  if command -v apt-get &>/dev/null; then
    DEBIAN_FRONTEND=noninteractive apt-get update -yq >/dev/null && DEBIAN_FRONTEND=noninteractive apt-get install -yq "$pkg" >/dev/null || true
  elif command -v yum &>/dev/null; then
    yum install -y "$pkg" >/dev/null || true
  elif command -v dnf &>/dev/null; then
    dnf install -y "$pkg" >/dev/null || true
  fi
}
ensure_pkg_openconnect() { command -v openconnect &>/dev/null || { _pkg_install openconnect; command -v openconnect &>/dev/null || { log_err "Failed to install openconnect"; exit 1; }; _mark_dep_installed openconnect; log "OpenConnect installed (marked as installed by this script)"; }; }
ensure_pkg_ocproxy()     { command -v ocproxy     &>/dev/null || { _pkg_install ocproxy; command -v ocproxy &>/dev/null || { log_err "Failed to install ocproxy"; exit 1; }; _mark_dep_installed ocproxy; log "ocproxy installed (marked as installed by this script)"; }; }
ensure_pkg_iptables()    { command -v iptables    &>/dev/null || { _pkg_install iptables; command -v iptables &>/dev/null || { log_err "Failed to install iptables"; exit 1; }; log "iptables is ready"; }; }
ensure_cmd_ss()          { command -v ss &>/dev/null || { _pkg_install iproute2 || _pkg_install iproute; log "iproute2 is ready"; }; }
# Pinned gost version: download this architecture's package from the GitHub release and install it only if the sha256 (from that release's checksums.txt) matches
GOST_VER=3.2.6
_install_gost_now() { # only installs, does not ask (the caller asks, to avoid asking twice)
  local arch="" sum="" dir="" base="https://github.com/go-gost/gost/releases"
  case "$(uname -m)" in
    x86_64|amd64)  arch=amd64; sum=b39037b0380ea001fb3c0c28441c2e10bfc694f90682739a65b53e55dce5238b ;;
    aarch64|arm64) arch=arm64; sum=f674c8f4a033dc1dfd4f0d5e9602fbe5b0d0f81307bf3794f44b5b5d6d622eae ;;
    armv7*|armv8l) arch=armv7; sum=d0a2c0c3c8ac9ef0a7f8fc0fb1f75d1b5dec98c17d5d8680380d270f6358176e ;;
    i[3-6]86)      arch=386;   sum=864245010eff01d509b70ddd4d13cfcd44bdb683bd09f64bb294dcf4f02724df ;;
    *) log_err "No gost package for this architecture ($(uname -m)). Download it from ${base} manually and put it at /usr/local/bin/gost."; return 1 ;;
  esac
  log_info "Downloading gost v${GOST_VER} (${arch})..."
  if ! command -v curl &>/dev/null; then _pkg_install curl; fi
  dir=$(mktemp -d) || { log_err "Cannot create a temporary directory."; return 1; }
  if ! "$CURL_CMD" -fsSL "${base}/download/v${GOST_VER}/gost_${GOST_VER}_linux_${arch}.tar.gz" -o "$dir/gost.tgz"; then
    log_err "Failed to download gost (network/proxy). Check the network, or download it from ${base} manually and put it at /usr/local/bin/gost."
    rm -rf "$dir"; return 1
  fi
  if ! echo "$sum  $dir/gost.tgz" | sha256sum -c --status; then
    log_err "The gost package failed verification (it differs from the official release). Nothing was installed."
    rm -rf "$dir"; return 1
  fi
  if ! { tar -xzf "$dir/gost.tgz" -C "$dir" gost && mkdir -p /usr/local/bin && install -m 755 "$dir/gost" /usr/local/bin/gost; }; then
    log_err "Failed to unpack or install gost."; rm -rf "$dir"; return 1
  fi
  rm -rf "$dir"; hash -r
  if ! command -v gost &>/dev/null; then
    log_err "gost is in /usr/local/bin, but PATH does not find it."
    return 1
  fi
  _mark_dep_installed gost
  log "gost has been successfully installed."
  return 0
}
ensure_cmd_gost() {
  command -v gost &>/dev/null && return 0
  log_warn "Netns mode requires 'gost' as a SOCKS5 server."
  local yn=""
  read -rp "Install gost v${GOST_VER}? [Y/n]: " yn || yn=""
  [[ "$yn" =~ ^[nN]$ ]] && { log_err "User cancelled installation. Netns mode cannot be started."; return 1; }
  _install_gost_now
}
ensure_cmd_socat() {
  command -v socat &>/dev/null && return 0
  log_warn "Netns mode prefers 'socat' for port forwarding (menu 3 needs it; install it, or pick menu 4 for the kernel path)."
  local yn=""
  read -rp "Install socat now? [Y/n]: " yn || yn=""
  [[ "$yn" =~ ^[nN]$ ]] && { log_info "Cancelled: menu 3 needs socat; use menu 4 for the kernel path."; return 1; }
  _pkg_install socat
  command -v socat &>/dev/null || { log_warn "socat installation failed: menu 3 cannot start, use menu 4 for the kernel path."; return 1; }
  _mark_dep_installed socat
  log "socat has been installed."
  return 0
}
check_atd() { if ! command -v at &>/dev/null || ! systemctl is-active --quiet atd; then log_warn "at/atd is missing or not running, attempting to install and start..."; _pkg_install at; systemctl enable --now atd 2>/dev/null || log_err "Failed to start atd automatically"; fi; }

# Same usage as `grep -q`, but safe at the end of a pipeline under `set -o pipefail`.
# Pitfall: in `cmd | grep -q PAT` grep exits on the first match, the rest of cmd's output hits SIGPIPE (exit code 141),
# and pipefail then marks the whole pipeline as failed - a match is treated as "no match".
# Measured: `ip netns exec NS ip link show | grep -q 'tun.*UP'` returned non-0 in 262/1500 (about 17%) of runs:
# so Netns mode occasionally logged "TUN ready" immediately followed by "start failed" (the tunnel was actually fine).
# `grep -c` must read all input before printing, so it never interrupts the upstream; the verdict is the same as -q.
_gq() { grep -c "$@" >/dev/null; }

# Wait for a process to exit, at most 10 seconds; SIGKILL only if it is still alive.
# Used in netns mode: killing openconnect and immediately running cleanup_netns tears down the
# veth->NAT path it logs out over, so openconnect just hangs on a TLS timeout (measured 80+ seconds),
# the previous session is not cleanly gone and the next connection fights with it.
_wait_pid_gone() {
  local pid="$1" i=0
  [[ "$pid" =~ ^[0-9]+$ ]] || return 0
  while [ "$i" -lt 20 ]; do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.5; i=$((i + 1))
  done
  kill -9 "$pid" 2>/dev/null || true
}

# --- Public IP lookup ---
# With a single provider (formerly ip.p3terx.com), once it went down the whole status area just showed "lookup failed" -
# measured: ip.p3terx.com is completely unreachable (80/443 both Failed to connect, 0 of 10 attempts succeeded),
# so we now fall back through several providers in order, the first being the most reliable in tests.
_PUB_PROVIDERS4=("https://api.ipify.org" "https://ifconfig.me/ip" "https://ip.p3terx.com")
# IPv6 is usually unavailable, so fail fast: few candidates, short timeouts, so the status area does not hang for ten-plus seconds.
_PUB_PROVIDERS6=("https://api64.ipify.org" "https://ifconfig.me/ip")
# $1=-4/-6; $2=optional SOCKS5 proxy (address:port), $3 $4=its username and password. Prints the address and returns 0 on success, 1 if all fail.
_pub_ip() {
  local fam="$1" at="${2:-}" url out
  local list=("${_PUB_PROVIDERS4[@]}")
  local tmo=(-s -A "Mozilla/5.0" --connect-timeout 4 --max-time 8)
  if [ "$fam" = "-6" ]; then
    list=("${_PUB_PROVIDERS6[@]}")
    tmo=(-s -A "Mozilla/5.0" --connect-timeout 3 --max-time 5)
  fi
  [ -n "$at" ] && tmo=(-s -A "Mozilla/5.0" --connect-timeout 6 --max-time 12)
  for url in "${list[@]}"; do
    out=$(_curl_socks "$at" "${3:-}" "${4:-}" "$fam" "${tmo[@]}" "$url" 2>/dev/null | head -n1 | tr -d '\r\n[:space:]')
    [ -n "$out" ] && { echo "$out"; return 0; }
  done
  return 1
}
# Run curl. Target URL, proxy address and password all go in via stdin (-K -), never as process arguments. $1=proxy address:port (empty = direct) $2=user $3=password, then curl options, the target URL last
_curl_socks() {
  local at="$1" u="$2" p="$3" url="${*: -1}"; set -- "${@:4:$#-4}"
  # curl decodes the credentials in a proxy URL once, so encode them first
  if [ -n "$u" ]; then u="$(_pct_enc "$u"):$(_pct_enc "$p")@"; fi
  url=${url//\\/\\\\}; url=${url//\"/\\\"}
  { [ -z "$at" ] || printf 'proxy = "socks5h://%s%s"\n' "$u" "$at"; printf 'url = "%s"\n' "$url"; } |
    if [ -n "${CURL_NS:-}" ]; then "$IP_CMD" netns exec "$NETNS_NAME" "$CURL_CMD" -K - "$@"; else "$CURL_CMD" -K - "$@"; fi
}

# Decide whether the netns-mode VPN actually works - the criterion is "the real egress inside netns != the host's egress",
# not "is tun0 there" or "does ping work" (both give false positives, see _start_netns_logic).
# Returns 0 = works; 1 = definitely not working; 2 = cannot tell (even the host egress cannot be looked up, e.g. restricted network).
# The start flow and the guard task share this function so the two criteria never drift apart.
# The netns egress address found by the probe (lets callers print real information; the probe's return value is still tri-state)
_NS_PROBE_IP=""
_netns_vpn_probe() {
  local host_ip ns_ip
  _NS_PROBE_IP=""
  host_ip="$(_pub_ip -4 2>/dev/null || true)"
  [ -n "$host_ip" ] || return 2
  ns_ip="$("$IP_CMD" netns exec "${NETNS_NAME}" "$CURL_CMD" -4 -s --max-time 6 "${_PUB_PROVIDERS4[0]}" 2>/dev/null | head -n1 || true)"
  if [ -n "$ns_ip" ] && [ "$ns_ip" != "$host_ip" ]; then _NS_PROBE_IP="$ns_ip"; return 0; fi
  return 1
}

# --- Egress check (shared by ocm start and the watch service) ---
PROBE_URL=http://www.gstatic.com/generate_204; PROBE_URL2=http://cp.cloudflare.com/generate_204
# Does the default route go through the tunnel? $1=run mode
_tun_default() {
  case "$1" in
    netns)   "$IP_CMD" -n "$NETNS_NAME" -4 route show default 2>/dev/null | _gq 'dev tun' ;;
    default) "$IP_CMD" -4 route show default 2>/dev/null | _gq "dev $OC_TUN_DEFAULT" ;;
    *) return 1 ;;
  esac
}
# Is there any route through the tunnel in the netns? The connected route of the interface's own subnet does not count: vpnc-script adds that one too, without the proto kernel mark,
# so it is recognised as the most specific route containing the tunnel's own address. A larger pushed network (e.g. 10.0.0.0/8) that contains it still counts
_tun_any() {
  local own; own=$("$IP_CMD" -n "$NETNS_NAME" -4 -o addr show 2>/dev/null | awk '$2 ~ /^tun/ {split($4, a, "/"); print a[1]; exit}')
  "$IP_CMD" -n "$NETNS_NAME" -4 route show 2>/dev/null | awk -v own="$own" '
    function num(s,  a) { split(s, a, "."); return ((a[1]*256+a[2])*256+a[3])*256+a[4] }
    / dev tun/ && !/ proto kernel/ {
      if ($1 == "default") { n++; next }
      sz = 2 ^ (32 - (split($1, p, "/") > 1 ? p[2] : 32))
      if (own != "" && int(num(own)/sz) == int(num(p[1])/sz)) m++; else n++
    }
    END { exit !(n > 0 || m > 1) }'
}
# How to check the egress this time: public (public test address) / extra (extra probe URL) / none. $1=run mode $2=default route through the tunnel (1/0)
egress_kind() {
  local x=none; [ -z "${CFG[EXTRA_PROBE_URL]:-}" ] || x=extra
  case "${CFG[EGRESS_CHECK]:-auto}" in
    off)   echo none ;;
    extra) echo "$x" ;;
    *)     if [ "$1" = ocproxy ] || [ "$2" = 1 ]; then echo public; else echo "$x"; fi ;;
  esac
}
# Probe once. Public requires 204 (captive pages usually answer 200) from either of two addresses; extra requires 2xx / 3xx. Status code and milliseconds go into EG_CODE / EG_MS
# $1=public|extra $2=SOCKS5 address:port (empty = directly from this host) $3 $4=username, password $5=max seconds per address $6=deadline (optional)
EG_CODE=""; EG_MS=0; EG_KIND=""
egress_probe() {
  local u out m r; local -a us=("$PROBE_URL" "$PROBE_URL2")
  [ "$1" = extra ] && us=("${CFG[EXTRA_PROBE_URL]}")
  EG_CODE=000; EG_MS=0
  for u in "${us[@]}"; do
    m=$5; if [ -n "${6:-}" ]; then r=$(( $6 - $(now_s) )); [ "$r" -gt 0 ] || return 1; [ "$r" -ge "$m" ] || m=$r; fi
    out=$(_curl_socks "$2" "$3" "$4" -s -o /dev/null -w '%{http_code} %{time_total}' --connect-timeout 5 --max-time "$m" "$u" 2>/dev/null || true)
    EG_CODE=${out%% *}; EG_CODE=${EG_CODE:-000}; EG_MS=$(awk -v t="${out##* }" 'BEGIN{printf "%d", t*1000}')
    case "$1:$EG_CODE" in public:204|extra:[23]??) return 0 ;; esac
  done
  return 1
}
# Does the VPN itself work? Same arguments as egress_probe. While a fallback proxy is in use, the host-side port is redirected to it and would show its egress;
# connect to the main proxy from inside the netns instead: no PREROUTING there, so it always takes the tunnel. If the fallback came up during the test, a success does not count and is tested again
vpn_probe() {
  if [ -z "$2" ] || [ ! -f "$FB_STATE_FILE" ]; then
    egress_probe "$@" || return 1
    [ -n "$2" ] && [ -f "$FB_STATE_FILE" ] || return 0
  fi
  vprobe "$1" "${2##*:}" "${@:3}"
}
# One request through the main proxy from inside the netns: this measures the VPN itself. $1=public|extra $2=proxy port, the rest as in egress_probe
vprobe() { local CURL_NS=1; egress_probe "$1" "$VETH_NS_IP:$2" "${@:3}"; }

# --- IPv6 connectivity test ---
test_netns_ipv6() {
  local test_passed=0
  log_info "Testing IPv6 connectivity inside Netns..."
  if ! "$IP_CMD" netns list | _gq "${NETNS_NAME}"; then log_err "Netns ${NETNS_NAME} does not exist, cannot perform test."; return 1; fi
  
  # Test 1: check for an IPv6 address
  if "$IP_CMD" netns exec "${NETNS_NAME}" ip -6 addr show 2>/dev/null | _gq "inet6.*scope global"; then
    log "✓ Global IPv6 address exists in Netns"
    test_passed=$((test_passed + 1))
  else
    log_warn "✗ No global IPv6 address found in Netns"
  fi
  
  # Test 2: Ping IPv6 DNS
  if "$IP_CMD" netns exec "${NETNS_NAME}" ping -6 -c 1 -W 3 2001:4860:4860::8888 >/dev/null 2>&1; then
    log "✓ Can ping Google's IPv6 DNS from within Netns"
    test_passed=$((test_passed + 1))
  else
    log_warn "✗ Cannot ping IPv6 addresses from within Netns"
  fi
  
  # Test 3: HTTP IPv6 request
  if "$IP_CMD" netns exec "${NETNS_NAME}" curl -6 -s --connect-timeout 5 --max-time 10 https://ipv6.google.com >/dev/null 2>&1; then
    log "✓ Can access the internet via IPv6 from within Netns"
    test_passed=$((test_passed + 1))
  else
    log_warn "✗ Cannot access the internet via IPv6 from within Netns"
  fi
  
  if [ $test_passed -ge 2 ]; then
    log "IPv6 functionality test passed ($test_passed/3)"
    return 0
  else
    log_warn "IPv6 functionality test partially failed ($test_passed/3), but this will not affect IPv4 functionality"
    return 1
  fi
}

# --- Core network functions ---
check_rt_conflict() {
  local id="$1" name="$2"
  [ -d /etc/iproute2 ] || mkdir -p /etc/iproute2
  [ -f /etc/iproute2/rt_tables ] || touch /etc/iproute2/rt_tables
  if grep -qsE "^\s*$id\s" /etc/iproute2/rt_tables && ! grep -qsE "^\s*$id\s+$name\s*$" /etc/iproute2/rt_tables; then
    log_err "Routing table conflict: ID $id is already in use but the name is not $name"; exit 1
  fi
  grep -qxF "$id $name" /etc/iproute2/rt_tables || echo "$id $name" >> /etc/iproute2/rt_tables
}
is_vpn_running() { [ -f "$PID_FILE" ] || return 1; local pid; pid="$(cat "$PID_FILE" 2>/dev/null || echo "")"; [[ "$pid" =~ ^[0-9]+$ ]] || { rm -f "$PID_FILE"; return 1; }; ps -p "$pid" -o comm= 2>/dev/null | grep -q "^openconnect$"; }
_check_port_free() { local port="$1"; ensure_cmd_ss || true; if command -v ss &>/dev/null && ss -lntup 2>/dev/null | _gq ":${port} "; then return 1; fi; return 0; }
# For the preflight: a port is usable if it is free, or if it is held by this tool's own running session (a restart stops that first)
_port_usable() {
  if { svc_active || is_vpn_running; } && [ "$(sed -n 's/^SOCKS_PORT=//p' "$STATE_FILE" 2>/dev/null)" = "$1" ]; then
    local p; for p in $(ss -Hlntp "sport = :$1" 2>/dev/null | grep -o 'pid=[0-9]*' | cut -d= -f2 | sort -u); do
      case "$(cat "/proc/$p/comm" 2>/dev/null)" in ""|ocproxy) ;; *) { _is_socat "$p" && grep -qE "^$p( |\$)" "$SOCAT_PID_FILE" "$SOCAT_PID_FILE_V6" 2>/dev/null; } || return 1 ;; esac
    done; return 0
  fi
  _check_port_free "$1"
}

# --- SSH protection routes (used by Default mode) ---
setup_ssh_protect_routes() {
  local gw_dev="" gw4="" vps4="" default_ipv6_route="" vps6="" gw6_addr="" gw6_if="" onlink_flag=""
  gw_dev=$("$IP_CMD" route | awk '/^default/ {print $5; exit}')
  gw4=$("$IP_CMD" route | awk '/^default/ {print $3; exit}')
  vps4=$("$IP_CMD" -4 -o addr show dev "$gw_dev" | awk '{print $4}' | cut -d/ -f1 | head -n1)
  # All three values are required: if any fails to parse, the `ip route replace default via '' dev ''` and
  # `ip rule add from '' ...` below both fail; and since this function is called inside an if condition, set -e is
  # suppressed there - the failure does not abort, the script carries on "without SSH protection" and brings the global VPN up,
  # cutting exactly the SSH connection the user is working over. So fail right here and let the caller take the failure branch (stop_vpn + cancel the fallback job).
  [ -n "$gw_dev" ] && [ -n "$gw4" ] && [ -n "$vps4" ] || { log_err "Cannot parse default route / local address (dev='$gw_dev' via='$gw4' addr='$vps4'); aborting so the SSH connection survives"; return 1; }

  check_rt_conflict "$RT4_ID" "$RT4_NAME"
  log "Configuring IPv4 policy routing (for SSH protection)..."
  # This step must be checked: if the protection table has no default route but the from rule below is still added, traffic
  # from the local address is sent into an empty table and becomes unreachable (SSH drops at once). Better to refuse to start than to be "half configured".
  "$IP_CMD" route replace default via "$gw4" dev "$gw_dev" table "$RT4_ID" \
    || { log_err "Failed to write the IPv4 protection route (table $RT4_ID); aborting so the SSH connection survives"; return 1; }
  "$IP_CMD" rule del from "$vps4" table "$RT4_ID" priority 500 2>/dev/null || true
  "$IP_CMD" rule add from "$vps4" table "$RT4_ID" priority 500
  log "IPv4 OK (from $vps4)"

  default_ipv6_route=$("$IP_CMD" -6 route | awk '/^default/ && $0 !~ /tun/ {print; exit}' || true)
  vps6=$("$IP_CMD" -6 -o addr show dev "$gw_dev" scope global | awk '{print $4; exit}' | cut -d/ -f1 || true)
  # The default route may be multipath: the first line is only "default proto static metric N pref medium",
  # and gateway and device are on the following indented "nexthop via X dev Y" lines. Taking fixed columns $3/$5 yields
  # "static"/"1024", and `ip -6 route replace` fails with inet6 address is expected - but the script
  # would still add a rule pointing at the empty table 101, blackholing the host's outgoing IPv6 traffic (SSH over IPv6
  # drops), while printing "IPv6 OK" (reproducible on every host whose IPv6 default route is in multi-hop nexthop form).
  # So fields are now taken by the via/dev keywords (independent of column position) and validated before use; if not found, skip.
  local v6line="" v6_ok=""
  v6line=$("$IP_CMD" -6 route | awk '
    /^default/ { inblk=1; if ($0 !~ /tun/ && $0 ~ / via /) { print; exit } ; next }
    inblk && /^[[:space:]]/ { if ($0 !~ /tun/ && $0 ~ / via /) { print; exit } ; next }
    { inblk=0 }' || true)
  if [ -n "$v6line" ]; then
    gw6_addr=$(printf '%s\n' "$v6line" | awk '{for(i=1;i<NF;i++) if($i=="via"){print $(i+1); exit}}')
    gw6_if=$(printf '%s\n' "$v6line" | awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1); exit}}')
    case "$v6line" in *" onlink "*|*" onlink") onlink_flag="onlink" ;; esac
  fi
  # Validation: the gateway must look like an IPv6 address (contains a colon), the device must really exist, and it must be the same
  # device as the IPv4 default route - the protection table's default route must leave via the NIC holding the local address, otherwise source address and egress device do not match.
  [ -n "$gw6_addr" ] && [ -n "$gw6_if" ] && [ "${gw6_addr#*:}" != "$gw6_addr" ] \
    && [ "$gw6_if" = "$gw_dev" ] \
    && "$IP_CMD" link show dev "$gw6_if" >/dev/null 2>&1 && v6_ok=1
  if [ -n "$default_ipv6_route" ] && [ -n "$vps6" ] && [ -n "$v6_ok" ]; then
    check_rt_conflict "$RT6_ID" "$RT6_NAME"
    log "Configuring IPv6 policy routing (for SSH protection)..."
    if "$IP_CMD" -6 route replace default via "$gw6_addr" dev "$gw6_if" $onlink_flag table "$RT6_ID"; then
      "$IP_CMD" -6 rule del from "$vps6" table "$RT6_ID" priority 500 2>/dev/null || true
      "$IP_CMD" -6 rule add from "$vps6" table "$RT6_ID" priority 500
      log "IPv6 OK (from $vps6)"
    else
      # Same as IPv4: if the protection table cannot be written, never add the rule (otherwise IPv6 traffic is sent to an empty table).
      log_warn "Failed to write the IPv6 protection route; skipping IPv6 protection (IPv4 protection is unaffected)"
    fi
  else
    if [ -n "$default_ipv6_route" ] && [ -n "$vps6" ]; then
      log_warn "IPv6 default route has no resolvable gateway (multipath/nexthop form?); skipping IPv6 protection"
    else
      log_info "No available IPv6 default route or address, skipping IPv6 setup"
    fi
    vps6="" # make sure vps6 is empty
  fi

  { echo "VPS4=${vps4:-}"; echo "VPS6=${vps6:-}"; } > "$STATE_FILE"
}

# --- Network Namespace management ---
# Write the netns resolv.conf. The netns has its own loopback, so the host's 127.0.0.53 (systemd-resolved) or 127.0.0.11 (Docker) is unreachable from inside;
# loopback servers are dropped. If none is left, use the real upstreams recorded by systemd-resolved, and 8.8.8.8 only as the last resort. search / options lines are kept. $1=target file
netns_write_resolv() {
  local out="$1" f body; local -a fs=()
  for f in /etc/resolv.conf /run/systemd/resolve/resolv.conf; do [ ! -r "$f" ] || fs+=("$f"); done
  # search / domain / options come from the host's /etc/resolv.conf; only what it lacks is taken from the upstream file
  body=$(awk '
      FNR==1 && NR>1 && n { exit }
      $1=="nameserver" { a=$2; gsub(/[][]/, "", a); if (a=="" || a ~ /^127\./ || a ~ /^::1(%|$)/) next; n++; print "nameserver " a; next }
      $1=="search" || $1=="domain" || $1=="options" { k=($1=="options"); if (!(k in from)) from[k]=FILENAME; if (from[k]==FILENAME) print }
      END { exit !n }' "${fs[@]}" /dev/null) && { printf '%s\n' "$body" > "$out"; return; }
  { [ -z "$body" ] || printf '%s\n' "$body"; echo "nameserver 8.8.8.8"; } > "$out"
  ev "SUP netns-dns fallback=8.8.8.8 (no usable nameserver on host)"
}
# With a DROP policy on the host FORWARD chain (common with Docker / ufw) the netns cannot get out, so allow the veth explicitly: all outbound, inbound only for established connections.
# Tagged ocm-netns and deleted before being inserted, so repeated starts do not pile up; cleanup_netns removes them. IPv4 only
_ns_forward() { # add|del
  local -a r_out=(-i "$VETH_HOST" -m comment --comment ocm-netns -j ACCEPT)
  local -a r_back=(-o "$VETH_HOST" -m conntrack --ctstate "ESTABLISHED,RELATED" -m comment --comment ocm-netns -j ACCEPT)
  local l
  while IFS= read -r l; do eval "\"\$IPTABLES_CMD\" -w -D ${l#-A }" 2>/dev/null || true; done < <("$IPTABLES_CMD" -w -S FORWARD 2>/dev/null | grep -E -- '--comment "?ocm-netns"?( |$)')
  [ "$1" = add ] || return 0
  "$IPTABLES_CMD" -w -I FORWARD 1 "${r_out[@]}" && "$IPTABLES_CMD" -w -I FORWARD 1 "${r_back[@]}" && return 0
  ev "SUP netns-forward rule-failed"; return 0
}
setup_netns() {
  ensure_pkg_iptables
  log_info "Configuring Network Namespace: ${NETNS_NAME}..."
  
  "$IP_CMD" link del "${VETH_HOST}" 2>/dev/null || true
  "$IP_CMD" netns del "${NETNS_NAME}" 2>/dev/null || true
  
  "$IP_CMD" netns add "${NETNS_NAME}"
  
  log_info "Configuring DNS for Netns..."
  local netns_dir="/etc/netns/${NETNS_NAME}"
  mkdir -p "$netns_dir"
  netns_write_resolv "$netns_dir/resolv.conf"
  
  "$IP_CMD" link add "${VETH_HOST}" type veth peer name "${VETH_NS}"
  "$IP_CMD" link set "${VETH_HOST}" up
  "$IP_CMD" link set "${VETH_NS}" netns "${NETNS_NAME}"
  "$IP_CMD" addr add "${VETH_HOST_IP}/24" dev "${VETH_HOST}"
  
  "$IP_CMD" netns exec "${NETNS_NAME}" "$IP_CMD" link set lo up
  "$IP_CMD" netns exec "${NETNS_NAME}" "$IP_CMD" link set "${VETH_NS}" up
  "$IP_CMD" netns exec "${NETNS_NAME}" "$IP_CMD" addr add "${VETH_NS_IP}/24" dev "${VETH_NS}"
  "$IP_CMD" netns exec "${NETNS_NAME}" "$IP_CMD" route add default via "${VETH_HOST_IP}"
  
  # Record the values before changing them: cleanup only restores switches that "were off and turned on by us", so other programs
  # on the machine that really rely on forwarding=1 (container runtimes, forwarding services, etc.) are not affected.
  printf 'SYSCTL_IPFWD_ORIG=%s\nSYSCTL_V6FWD_ORIG=%s\n' \
    "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo unknown)" \
    "$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null || echo unknown)" \
    > "$SYSCTL_STATE_FILE" 2>/dev/null || true
  log_info "Enabling kernel IP forwarding..."
  sysctl -w net.ipv4.ip_forward=1 >/dev/null
  # v8: IPv6 forwarding is off by default (not needed when netns has no IPv6 egress, and enabling it globally may stop the host accepting RA); only enabled with IPV6_FORWARD=on
  if [ "${OCM_IPV6_FORWARD:-0}" = 1 ]; then sysctl -w net.ipv6.conf.all.forwarding=1 >/dev/null; fi

  log_info "Configuring MASQUERADE for Netns egress traffic..."
  local gw_dev; gw_dev=$("$IP_CMD" route | awk '/^default/ {print $5; exit}')
  if [ -n "$gw_dev" ]; then
    local MASQUERADE_RULE="-s ${VETH_SUBNET} ! -o ${VETH_HOST} -j MASQUERADE"
    "$IPTABLES_CMD" -t nat -D POSTROUTING ${MASQUERADE_RULE} 2>/dev/null || true
    "$IPTABLES_CMD" -t nat -A POSTROUTING ${MASQUERADE_RULE}
  else
    log_warn "Could not find default gateway device, may not be able to configure egress NAT for Netns"
  fi
  
  _ns_forward add
  log "Netns environment is ready."
}
cleanup_netns() {
  log_info "Cleaning up Network Namespace base configuration..."
  
  local MASQUERADE_RULE="-s ${VETH_SUBNET} ! -o ${VETH_HOST} -j MASQUERADE"
  "$IPTABLES_CMD" -t nat -D POSTROUTING ${MASQUERADE_RULE} 2>/dev/null || true
  _ns_forward del
  
  "$IP_CMD" netns del "${NETNS_NAME}" 2>/dev/null || true
  "$IP_CMD" link del "${VETH_HOST}" 2>/dev/null || true
  # setup_netns puts a resolv.conf into /etc/netns/<name>/ (ip netns exec
  # bind-mounts it over /etc/resolv.conf). Remove it here too, otherwise every Netns-mode run leaves
  # a directory on the system that survives even after the script is uninstalled.
  rm -rf "/etc/netns/${NETNS_NAME}" 2>/dev/null || true
  # Restore the forwarding switches: only restore to 0 if the original value was 0 (i.e. turned on by this script); otherwise leave it alone.
  if [ -f "$SYSCTL_STATE_FILE" ]; then
    local _ipfwd_orig="" _v6fwd_orig=""
    _ipfwd_orig=$(grep '^SYSCTL_IPFWD_ORIG=' "$SYSCTL_STATE_FILE" 2>/dev/null | cut -d'=' -f2 || true)
    _v6fwd_orig=$(grep '^SYSCTL_V6FWD_ORIG=' "$SYSCTL_STATE_FILE" 2>/dev/null | cut -d'=' -f2 || true)
    if [ "$_ipfwd_orig" = "0" ]; then
      sysctl -w net.ipv4.ip_forward=0 >/dev/null 2>&1 || true
      log_info "Restored net.ipv4.ip_forward to 0 (it was 0 before the script started)"
    fi
    if [ "$_v6fwd_orig" = "0" ]; then
      sysctl -w net.ipv6.conf.all.forwarding=0 >/dev/null 2>&1 || true
      log_info "Restored net.ipv6.conf.all.forwarding to 0 (it was 0 before the script started)"
    fi
    rm -f "$SYSCTL_STATE_FILE" 2>/dev/null || true
  fi
  log "Netns base environment has been cleaned up."
}

# --- Account management ---
manage_accounts() {
  [ -f "$ACCOUNTS_FILE" ] || { tee "$ACCOUNTS_FILE" >/dev/null <<'EOT'
# Format: DisplayName|Username|Password|VPNHost|AuthGroup(optional)|Protocol(optional)
EOT
    chmod 600 "$ACCOUNTS_FILE" || true; }
  # c must be local: otherwise the submenu overwrites the main menu's choice variable with its own choice, and after returning
  # the "press any key?" check (end of main_menu) uses the wrong value, showing up as an extra
  # "Press any key to return to the main menu" pause out of nowhere - which also swallows the next typed option.
  local c
  while true; do
    clear 2>/dev/null || true; title "🔐 Manage VPN Accounts ($ACCOUNTS_FILE)"; sep
    accounts_list
    sep; echo "  1) Add  2) Edit  3) Set default"; echo "  4) Delete  0) Back"
    read -rp "Select [0-4]: " c || { echo; log_info "Standard input ended, returning."; return 0; }
    case "$c" in
      1) read -rp "Display name: " d; read -rp "Username: " u; IFS= read -rsp "Password: " p; echo; read -rp "Host: " h; read -rp "Auth group (optional): " g; read -rp "Protocol (optional, empty = global protocol from settings; anyconnect/pulse/nc/gp/fortinet/array): " pr
         case "${pr:-}" in ""|anyconnect|pulse|nc|gp|fortinet|array) ;; *) log_err "Unknown protocol: $pr"; _pause "Press any key to continue"; continue;; esac
         [ -z "$d" ] || [ -z "$u" ] || [ -z "$p" ] || [ -z "$h" ] && { log_err "Required fields cannot be empty"; _pause "Press any key to continue"; continue; }
         # The accounts file separates fields with | (cut -d'|'); any field containing | shifts the fields (password pa|ss would be read as pa)
         case "$d$u$p$h$g$pr" in *"|"*) log_err "No field may contain the | character"; _pause "Press any key to continue"; continue;; esac
         # Add the missing newline at the end first, or the new account would be glued to the last line
         { [ -z "$(tail -c 1 "$ACCOUNTS_FILE")" ] || echo; echo "$d|$u|$p|$h|$g${pr:+|$pr}"; } >> "$ACCOUNTS_FILE"; chmod 600 "$ACCOUNTS_FILE" || true; log "Added $d"; _pause "Press any key to continue";;
      2) _account_pick "Number to edit (Enter = back): " || continue
         account_edit "$ACC_PICK" || true; _pause "Press any key to continue";;
      3) _account_pick "Number to make default (Enter = back): " || continue
         account_set_default "$ACC_PICK"; _pause "Press any key to continue";;
      4) # Deleting while running shifts the indexes: a restart after a crash reloads by index and would use the wrong account
         if svc_active || is_vpn_running; then log_err "The VPN is running. Stop it before deleting an account."; _pause "Press any key to continue"; continue; fi
         _account_pick "Number to delete (Enter = back): " || continue
         if _account_rewrite "$ACC_PICK"; then log "Deleted"; _account_after_delete "$ACC_PICK"
         else log_err "Delete failed: cannot write the temporary file."; fi; _pause "Press any key to continue";;
      0) break;;
      *) log_err "Invalid option"; sleep 1;;
    esac
  done
}
# Let the user pick an account -> ACC_PICK; returns 1 with no accounts, on a bare Enter or a wrong number. $1=prompt
_account_pick() {
  local n; n=$(accounts_count); ACC_PICK=""
  [ "$n" -gt 0 ] || { log_info "No accounts found"; sleep 1; return 1; }
  read -rp "$1" ACC_PICK || return 1
  [ -n "$ACC_PICK" ] || return 1
  [[ "$ACC_PICK" =~ ^[1-9][0-9]{0,5}$ ]] && [ "$ACC_PICK" -le "$n" ] || { log_err "Invalid number"; _pause "Press any key to continue"; return 1; }
}
# Replace the line of account $1 with $2; without $2 it is deleted. Other lines stay byte for byte, and a trailing carriage return on the target line is kept
# Written to a 600 temporary file in the same directory, then swapped in. The content is not passed to awk / sed: the password would show up in process arguments
_account_rewrite() {
  local LC_ALL=C k=0 ok=1 l nl cr tmp f
  # The accounts file may be a symlink: edit the real file and keep the link; a broken link counts as a write failure
  f=$(readlink -e "$ACCOUNTS_FILE") && tmp=$(mktemp "$f.XXXXXX") || return 1
  while :; do
    nl=$'\n'; IFS= read -r l || { [ -n "$l" ] || break; nl=""; }
    if ! [[ "$l" =~ ^[[:space:]]*(#|$) ]]; then
      k=$((k+1))
      if [ "$k" = "$1" ]; then
        [ $# -ge 2 ] || continue
        cr=""; [[ "$l" != *$'\r' ]] || cr=$'\r'
        l="$2$cr"
      fi
    fi
    printf '%s%s' "$l" "$nl" 2>/dev/null || { ok=0; break; }
  done < "$f" > "$tmp"
  if [ $ok = 1 ] && chmod 600 "$tmp" && mv -f "$tmp" "$f"; then return 0; fi
  rm -f "$tmp"; return 1
}
# Ask with the current value shown -> ASK. Enter = unchanged; with $3=1 a - clears it, otherwise - is refused. $1=label $2=current value
_ask_keep() {
  while :; do
    read -rp "$1 [${2:-empty}]: " ASK || { echo; return 1; }
    case "$ASK" in
      "") ASK=$2 ;;
      -) [ "${3:-0}" = 1 ] || { log_err "This field cannot be cleared."; continue; }; ASK="" ;;
    esac
    return 0
  done
}
account_edit() {
  local n="$1" d u p h g pr nd nu np="" nh ng npr use
  IFS='|' read -r d u p h g pr < <(_accounts_lines | sed -n "${n}p") || true
  echo "Enter = keep; - clears group or protocol."
  _ask_keep "Display name" "$d" || return 1; nd=$ASK
  _ask_keep "Username" "$u" || return 1; nu=$ASK
  while :; do
    IFS= read -rsp "Password (unchanged): " np || { echo; return 1; }
    echo; [ "$np" = - ] || break; log_err "This field cannot be cleared."
  done
  np=${np:-$p}
  _ask_keep "Host" "$h" || return 1; nh=$ASK
  _ask_keep "Auth group" "$g" 1 || return 1; ng=$ASK
  _ask_keep "Protocol" "$pr" 1 || return 1; npr=$ASK
  if [ "$nd|$nu|$np|$nh|$ng|$npr" = "$d|$u|$p|$h|$g|$pr" ]; then echo "Nothing changed."; return 0; fi
  case "$npr" in ""|anyconnect|pulse|nc|gp|fortinet|array) ;; *) log_err "Unknown protocol: $npr"; echo "   Use: anyconnect pulse nc gp fortinet array"; return 1 ;; esac
  [ -n "$nd" ] && [ -n "$nu" ] && [ -n "$np" ] && [ -n "$nh" ] || { log_err "Required fields cannot be empty"; return 1; }
  case "$nd$nu$np$nh$ng" in *"|"*) log_err "No field may contain the | character"; return 1 ;; esac
  _account_rewrite "$n" "$nd|$nu|$np|$nh|$ng${npr:+|$npr}" || { log_err "Edit failed: cannot write the temporary file."; return 1; }
  log "Changed: $nd"
  svc_active || is_vpn_running || return 0
  use=$(sed -n 's/^ACCOUNT_INDEX=//p' "$STATE_FILE" 2>/dev/null || true)
  if ! [[ "$use" =~ ^[0-9]+$ ]] || [ $((use + 1)) = "$n" ]; then echo "Takes effect after a restart (ocm restart)."; fi
}
account_set_default() {
  local old; settings_load; old=${CFG[ACCOUNT]}
  if [ "$old" != "$1" ]; then CFG[ACCOUNT]=$1; settings_save; _cfg_ev ACCOUNT "$old" "$1"; fi
  log "Default account: $(account_field "$1" 1)"
  [ "$old" != "$1" ] && { svc_active || is_vpn_running; } || return 0
  echo "Takes effect after a restart (ocm restart)."
}
# After deleting account $1, keep the default pointing at the same account; if the default itself was deleted, use the first
_account_after_delete() {
  local old; settings_load; old=${CFG[ACCOUNT]}
  [[ "$old" =~ ^[0-9]+$ ]] || old=1
  if [ "$1" -lt "$old" ]; then CFG[ACCOUNT]=$((old-1)); elif [ "$1" -eq "$old" ]; then CFG[ACCOUNT]=1; else return 0; fi
  if [ "${CFG[ACCOUNT]}" != "$old" ]; then settings_save; ev "CONFIG ACCOUNT: $old -> ${CFG[ACCOUNT]} (account $1 deleted)"; fi
  if [ "$1" -eq "$old" ] && [ "$(accounts_count)" -gt 0 ]; then log_warn "Default account is now: $(account_field 1 1)"; fi
  return 0
}

# ============================================================================
#  Settings (/etc/oc-master/settings.conf, 600)
# ----------------------------------------------------------------------------
#  Each registry row: KEY|type|default|choices|title|group
#    type: choice (only the listed choices), int (number; choices are just common presets), text (free text,
#          choices are presets), account (account index), auth (SOCKS username+password)
#    choices: comma-separated value:description
#  The description texts live in _set_help, shared by the menu and `ocm config list -v`.
# ============================================================================
SET_REGISTRY=(
  "ACCOUNT|account|1||VPN account|Connection"
  "MODE|choice|netns|netns:Netns isolated proxy (recommended),default:Default global mode,ocproxy:ocproxy user-space proxy|Run mode|Connection"
  "PROTOCOL|choice|anyconnect|anyconnect:Cisco AnyConnect,pulse:Pulse / Ivanti Secure Access,nc:Juniper Network Connect,gp:Palo Alto GlobalProtect,fortinet:Fortinet SSL VPN,array:Array Networks|VPN protocol|Connection"
  "DATA_CHANNEL|choice|dtls|dtls:ESP/DTLS (UDP; openconnect default),tls:TLS only (--no-dtls)|Data channel|Connection"
  "RECONNECT_TIMEOUT|int|300|60:1 minute,300:5 minutes (openconnect default),900:15 minutes|Reconnect timeout on network loss (s)|Connection"
  "MTU|text|auto|auto:Auto,1400:1400,1300:1300,1200:1200|Tunnel MTU|Connection"
  "OC_EXTRA|text|||Extra openconnect arguments|Connection"
  "SOCKS_PORT|int|1080|1080:1080,8585:8585|Proxy port|Proxy"
  "LISTEN|listen|127.0.0.1|127.0.0.1:Local only (access via SSH tunnel),0.0.0.0:All interfaces (publicly exposed)|Listen scope|Proxy"
  "SOCKS_AUTH|auth|||Proxy authentication|Proxy"
  "FORWARDER|choice|socat|socat:socat process relay (IPv4+IPv6 entry),iptables:iptables double NAT (IPv4 entry only)|Port forwarding method|Proxy"
  "KILL_SWITCH|choice|off|off:Off (proxy uses the VPS egress while the VPN is down),on:On (proxy fails outright while the VPN is down),proxy:Fallback proxy (use the given proxies while the VPN fails; fail if none is reachable)|Kill switch|Security"
  "FALLBACK_PROXY|text|auto|auto:Auto (first reachable one in list order)|Fallback proxy choice|Security"
  "DNS_FAST|choice|off|off:System default (waits 5 s each time),on:Fast retry (1 s × 3 attempts; rotating servers)|DNS timeout policy|Network"
  "IPV6_FORWARD|choice|off|off:Off,on:On|Host IPv6 forwarding|Network"
  "AUTO_RECONNECT|choice|on|on:On,off:Off|Auto reconnect|Supervisor"
  "BACKOFF|text|5 30 60 120 300 600 900|5 30 60 120 300 600 900:Default,10 60 300 900:Conservative|Reconnect backoff (s)|Supervisor"
  "MAX_PER_HOUR|int|12|6:6 times,12:12 times,30:30 times|Max reconnects per hour|Supervisor"
  "AUTH_FAIL_PAUSE|int|3|1:1 time,3:3 times,5:5 times|Auth failure pause threshold|Supervisor"
  "DEGRADED_WAIT|int|90|30:30 s,60:60 s,90:90 s,180:180 s|Soft reconnect after tunnel is unusable for|Supervisor"
  "EGRESS_CHECK|choice|auto|auto:Automatic,extra:Extra probe URL only,off:Do not check|Egress check|Guard"
  "SESSION_RESTART|text|off|off:Off,110m:110 minutes (recommended for 2-hour session limits),100m:100 minutes,90m:90 minutes|Planned restart (reconnect after this session length)|Supervisor"
  "AUTOSTART|choice|off|off:Off,on:On|Connect automatically at boot|Supervisor"
  "WATCH|choice|on|on:On,off:Off|Diagnostic log|Logging"
  "SAMPLE_INTERVAL|int|30|15:15 s,30:30 s,60:60 s|Sample interval (s)|Logging"
  "LOG_MAX_MB|int|300|100:100 MB,300:300 MB,1000:1 GB|Total log size limit (MB)|Logging"
  "EXTRA_PROBE_URL|text|||Extra probe URL|Logging"
  "NOTIFY_CMD|text|||Notify command (empty = off)|Notifications"
  "NOTIFY_AFTER|text|10m|10m:10 minutes,30m:30 minutes,1h:1 hour|Notify after an outage of|Notifications"
)
# Storage keys (SOCKS_AUTH combines two items; actually stored as SOCKS_USER / SOCKS_PASS)
declare -A CFG=() SET_TYPE=() SET_DEF=() SET_CHOICES=() SET_TITLE=() SET_GROUP=()
SET_KEYS=()
for _e in "${SET_REGISTRY[@]}"; do
  IFS='|' read -r _k _t _d _c _ti _g <<<"$_e"
  SET_KEYS+=("$_k"); SET_TYPE[$_k]=$_t; SET_DEF[$_k]=$_d; SET_CHOICES[$_k]=$_c; SET_TITLE[$_k]=$_ti; SET_GROUP[$_k]=$_g
done
unset _e _k _t _d _c _ti _g
# Keys that need a VPN restart to take effect after a change (supervisor/logging keys are read live while running)
SET_NEEDS_RESTART=" ACCOUNT MODE PROTOCOL DATA_CHANNEL RECONNECT_TIMEOUT MTU OC_EXTRA SOCKS_PORT LISTEN SOCKS_AUTH FORWARDER KILL_SWITCH FALLBACK_PROXY DNS_FAST IPV6_FORWARD "

_set_help() {
  case "$1" in
    ACCOUNT) echo "Which account in the accounts file (${ACCOUNTS_FILE}) to use. Accounts are added, edited and removed via [Manage VPN accounts] in the main menu.";;
    MODE) cat <<'EOT'
netns   : the VPN is confined to a separate network namespace and exposed as a SOCKS5 / HTTP proxy; local SSH and other services are completely unaffected.
          Suits "only some programs should go through the school/company network". Needs gost (SOCKS5 server) plus socat or iptables.
default : all host traffic goes through the VPN (SSH protection routes are set up automatically so you are not locked out). Changes the egress of every service on this host;
          the first start comes with a 3-minute automatic fallback rollback.
ocproxy : user-space SOCKS5 (no kernel tun), IPv4 only, no auth, listens locally only; the lightest option.
EOT
;;
    PROTOCOL) echo "Type of the VPN server; must match the server (if unsure, check your school/company VPN help page or client name).
An individual account can set its own protocol in column 6 of the accounts file, which overrides this global value.";;
    DATA_CHANNEL) echo "dtls: connects over TLS first, after about 1 minute data moves to UDP (ESP/DTLS) - lower latency, higher throughput;
      but less stable on lossy networks or networks that restrict UDP.
tls : all traffic goes through the TLS/TCP tunnel (--no-dtls). Slightly more overhead, usually more stable on lossy networks.
      Measured: on a Juniper gateway with heavy daytime UDP loss, switching to tls halved the proxy failure rate.";;
    RECONNECT_TIMEOUT) echo "How long openconnect itself keeps trying to resume after a network blip before giving up (--reconnect-timeout).
Note: when the server ends the session (e.g. session expiry) openconnect exits immediately; this value does not apply, [Auto reconnect] below handles it.";;
    MTU) echo "Maximum tunnel packet size. auto lets openconnect negotiate with the server; if pages load but large files/some sites stall, try 1400 or 1300.";;
    OC_EXTRA) echo "Arguments appended verbatim to openconnect (space-separated), e.g. --useragent=xxx or --os=win.
Leave empty for none. Advanced option: wrong values will make the connection fail.
Do not enter options that carry secrets (such as --token-secret) here, they would show up in the process arguments:
put them in a file with mode 600 and enter --config=FILE. One option per line without the leading --, e.g. token-secret=base32:SECRET";;
    SOCKS_PORT) echo "Proxy listen port (netns / ocproxy mode). Must not be in use.
In netns mode SOCKS5 and HTTP share this one port (with gost v2 only SOCKS5 works); ocproxy offers SOCKS5 only.";;
    LISTEN) echo "127.0.0.1: only this host can connect; from your own computer use an SSH tunnel: ssh -L port:127.0.0.1:port your-VPS.
0.0.0.0  : anyone can reach this port - be sure to enable proxy authentication as well and restrict sources with a firewall.
your own : listens only on the local addresses you enter, separated by commas, e.g. 127.0.0.1,10.0.0.5 (overlay network address).
           The VPN still starts if an address is not on this host yet; it is added once it appears.
(ocproxy mode always listens locally only.)";;
    SOCKS_AUTH) echo "Set a proxy username/password for both SOCKS5 and HTTP (netns mode only). Strongly recommended when listening publicly.
Username must not contain @ : / quotes backslash whitespace; password must not contain / quotes backslash whitespace (they break URL parsing).";;
    FORWARDER) echo "Forwards the host port to the proxy inside netns:
socat   : process-level relay, reachable over both IPv4+IPv6 on the host side, the safest choice (default).
iptables: kernel double NAT, no extra process, but IPv4 entry only.";;
    KILL_SWITCH) echo "Off           : during the few seconds the VPN is down/reconnecting the proxy still responds, but traffic leaves via the VPS's own IP.
On            : when the VPN is down the proxy fails outright (the firewall inside netns only allows the tunnel), so traffic never leaves via the VPS egress;
                the cost is that requests error out while reconnecting.
Fallback proxy: when the VPN is down, new connections automatically go through a proxy from the [fallback proxy] list (${PROXIES_FILE}) and switch back once the VPN recovers;
                connections made during fallback are not cut by the switch back. If no proxy is reachable it behaves like On: fails outright, never via the VPS egress.
                Also used when the VPN logs in but has no internet access; it switches back after 2 successful tests in a row. This needs [Auto reconnect] and [Diagnostic log] on, and an [Egress check] that looks at the internet.
                Add proxies via main menu 11 [Manage fallback proxies] or ocm proxy add; test them with ocm proxy test.
All of the above apply to netns mode only.";;
    FALLBACK_PROXY) echo "Which proxy to use when kill switch = fallback proxy:
auto        : on every disconnect, check the list top to bottom (TCP connect test) and use the first reachable one; if the proxy in use goes down, the next one is picked automatically.
display name: use only this one; if it is unreachable, fail outright.
List: ${PROXIES_FILE} (main menu 11 or ocm proxy list). Changes to the list need no restart; the next disconnect uses the new content.";;
    DNS_FAST) echo "If the DNS pushed by the VPN often drops packets, programs wait 5 seconds for every lost query, so pages hang now and then.
on: adds options timeout:1 attempts:3 rotate to the netns resolv.conf, retrying after 1 second and rotating servers on loss.
Netns mode only; re-applied automatically after every (re)connect (vpnc-script rewrites that file on every connect).";;
    IPV6_FORWARD) echo "Netns mode needs IPv4 forwarding on the host (enabled automatically, restored to the original value after stop). IPv6 forwarding is only needed if the VPN pushes
IPv6 and you want IPv6 through the proxy; enabling it globally may stop the host accepting IPv6 router advertisements (RA). If unsure, keep it off.";;
    AUTO_RECONNECT) echo "Reconnect automatically after openconnect exits (server session expiry -> reconnect after about 2 seconds; network error -> retry with backoff;
auth failure -> counted, pause once the threshold is reached so the account is not locked). When off, a disconnect stops and cleans up.";;
    BACKOFF) echo "Retry interval sequence (seconds) for network failures; the Nth failure uses the Nth value, beyond that the last one. Server session expiry does not use backoff. After a session has been stable for 5 minutes, it starts from the first value again.";;
    MAX_PER_HOUR) echo "Max reconnects within 1 hour; beyond that wait until the window slides. Prevents frantic retries from triggering server risk controls on errors.";;
    AUTH_FAIL_PAUSE) echo "Pause auto reconnect after this many consecutive auth failures (wrong password/account rejected), so the account is not locked.
An auth failure on the very first start stops immediately. To resume: check the account, then ocm heal on or start again.";;
    DEGRADED_WAIT) echo "If the openconnect process is still alive but access through the proxy keeps failing for this many seconds, disconnect and reconnect (soft reconnect).
Too short is falsely triggered by UDP channel switches and brief jitter; too long means a stuck connection takes longer to recover.
This is the wait before the first attempt. If it still does not work, the waits grow: 5, 15, 30, 60 minutes, then hourly; the tunnel stays up meanwhile, so recovery is noticed right away.";;
    EGRESS_CHECK) echo "Being logged in does not mean traffic gets through. This decides how the egress is verified; if it fails, a soft reconnect follows after the time set in [DEGRADED_WAIT].
Automatic: if the VPN takes all traffic, a public test address is probed; if it only takes some networks, the [Extra probe URL] is used when set, otherwise nothing is checked.
Extra probe URL only: the [Extra probe URL] decides whether traffic gets through, 2xx / 3xx counts as working; if it is empty nothing is checked. In netns mode, if the VPN takes all traffic, the egress IP is still compared, and a proxy found bypassing the VPN is reconnected.
Do not check: only looks at whether the process, the interface and the proxy are there.";;
    SESSION_RESTART) echo "Once the session reaches this length, reconnect on purpose: openconnect logs out normally and logs in again about 1-2 seconds later; the proxy pauses for a few seconds.
Use it when the server has a fixed session length (e.g. it kicks you after 2 hours), to reconnect at a time you choose before being kicked.
Format: 110m / 110min / 1h50m / 2h / a bare number = minutes (case-insensitive); minimum $((SESSION_RESTART_MIN / 60)) minutes; off = disabled.
Measured from the start of the current openconnect run. Changes take effect right away (within about 30 seconds), no restart needed.
Pick it from the session lengths in the [session end timeline] of ocm log report, leaving a few minutes of margin.";;
    AUTOSTART) echo "Connect automatically at boot with the current settings (enables the systemd unit ocm.service).";;
    WATCH) echo "Background diagnostic service (ocm-watch.service): periodically samples tunnel/proxy/gateway state, records state changes and disconnect snapshots,
and performs the soft reconnect when [process alive but not working]. Logs are in ${LOG_DIR}; ocm log report shows a summary.";;
    SAMPLE_INTERVAL) echo "Diagnostic sample interval. After a state change it automatically tightens to 5 seconds for 3 minutes; otherwise this value is used.";;
    LOG_MAX_MB) echo "Total size limit of the diagnostic log directory; when exceeded, the oldest rotated files are deleted first. Sampling pauses when free disk space drops below 400MB.";;
    EXTRA_PROBE_URL) echo "A URL accessed through the proxy in addition to the public probe (e.g. a library database portal), to confirm campus resources are reachable. Leave empty to skip.";;
    NOTIFY_CMD) echo "Command to run when the VPN fails, recovers, or stops reconnecting. The text is in the environment variable OCM_MESSAGE, the title in OCM_TITLE.
Keep tokens in a file with mode 600, see the README for examples. Then try it with ocm notify test.";;
    NOTIFY_AFTER) echo "How long the VPN must be down before you are notified. Short drops that recover on their own are not reported.";;
  esac
}

settings_defaults() { local k; for k in "${SET_KEYS[@]}"; do CFG[$k]=${SET_DEF[$k]}; done; CFG[SOCKS_USER]=""; CFG[SOCKS_PASS]=""; }
_is_cfg_key() { case " ${SET_KEYS[*]} SOCKS_USER SOCKS_PASS " in *" $1 "*) [ "$1" != SOCKS_AUTH ];; *) return 1;; esac; }

# Read a file of KEY=<printf %q value> lines into CFG (whitelisted keys only; the file is writable by root only)
_load_kv_file() {
  local f="$1" line k v
  [ -r "$f" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    [[ "$line" =~ ^([A-Z_][A-Z0-9_]*)=(.*)$ ]] || continue
    k=${BASH_REMATCH[1]}; _is_cfg_key "$k" || continue
    eval "v=${BASH_REMATCH[2]}" 2>/dev/null || continue
    CFG[$k]=$v
  done < "$f"
}
settings_load() { settings_defaults; _load_kv_file "$SETTINGS_FILE"; }

settings_save() {
  local k tmp
  mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR" 2>/dev/null || true
  tmp=$(mktemp "${SETTINGS_FILE}.XXXXXX")
  {
    echo "# oc-master settings (generated by ocm; change via the ocm [Settings] menu or ocm config set)"
    for k in "${SET_KEYS[@]}" SOCKS_USER SOCKS_PASS; do
      [ "$k" = SOCKS_AUTH ] && continue
      printf '%s=%q\n' "$k" "${CFG[$k]:-}"
    done
  } > "$tmp"
  chmod 600 "$tmp"; mv -f "$tmp" "$SETTINGS_FILE"
}

# Duration -> seconds: 110m / 110min / 1h50m / 2h / bare number (minutes); off, 0, empty -> 0; returns 1 on a bad format
_dur_to_s() {
  local v="${1,,}"; v=${v//[[:space:]]/}
  case "$v" in ""|off|0) echo 0; return 0 ;; esac
  if [[ "$v" =~ ^[0-9]{1,5}$ ]]; then echo $(( 10#$v * 60 )); return 0; fi
  [[ "$v" =~ ^(([0-9]{1,3})h)?(([0-9]{1,5})(m|min))?$ ]] || return 1
  [ -n "${BASH_REMATCH[2]}${BASH_REMATCH[4]}" ] || return 1
  echo $(( 10#${BASH_REMATCH[2]:-0} * 3600 + 10#${BASH_REMATCH[4]:-0} * 60 ))
}

# Listen addresses: comma-separated IPv4; prints them without spaces and duplicates; if invalid, says why and returns 1
listen_norm() {
  local a out="," re='^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$'; local -a as=()
  IFS=',' read -r -d '' -a as <<<"$1" || true
  for a in "${as[@]}"; do
    a=${a#"${a%%[![:space:]]*}"}; a=${a%"${a##*[![:space:]]}"}
    [ -n "$a" ] || continue
    if ! [[ "$a" =~ $re ]] || [ "${BASH_REMATCH[1]}" -gt 223 ] || [ "${BASH_REMATCH[2]}" -gt 255 ] || [ "${BASH_REMATCH[3]}" -gt 255 ] || [ "${BASH_REMATCH[4]}" -gt 255 ] \
      || { [ "${BASH_REMATCH[1]}" = 0 ] && [ "$a" != 0.0.0.0 ]; }; then log_err "Bad listen address: $a (enter IPv4 addresses of this host, separated by commas)"; return 1; fi
    case "$out" in *",$a,"*) ;; *) out="$out$a," ;; esac
  done
  case "$out" in
    ,) log_err "The listen address must not be empty"; return 1 ;;
    *,0.0.0.0,*) [ "$out" = ,0.0.0.0, ] || { log_err "0.0.0.0 already covers all interfaces and cannot be combined with other addresses"; return 1; } ;;
  esac
  out=${out#,}; printf '%s\n' "${out%,}"
}
# Public address: not in the private, overlay (100.64/10), loopback or link-local ranges
_ip_public() { ! [[ "$1" =~ ^(10|127|192\.168|169\.254|172\.(1[6-9]|2[0-9]|3[01])|100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7]))\. ]]; }

# Listen state from the state file: L_ADDR = all configured addresses, L_UP = already listening, L_MISS = not yet; L_PROTO = protocols the proxy speaks. An old state file without LISTEN_UP counts as all listening
L_ADDR=127.0.0.1; L_UP=127.0.0.1; L_MISS=""; L_PROTO=SOCKS5
state_listen() {
  local a; local -a as=(); L_MISS=""; L_PROTO=SOCKS5
  if grep -q '^PROXY_HTTP=1' "$STATE_FILE" 2>/dev/null; then L_PROTO="SOCKS5 / HTTP"; fi
  L_ADDR=$(sed -n 's/^LISTEN_ADDR=//p' "$STATE_FILE" 2>/dev/null || true); L_ADDR=${L_ADDR:-127.0.0.1}; L_UP=$L_ADDR
  if grep -q '^LISTEN_UP=' "$STATE_FILE" 2>/dev/null; then L_UP=$(sed -n 's/^LISTEN_UP=//p' "$STATE_FILE"); fi
  IFS=',' read -r -a as <<<"$L_ADDR"
  for a in "${as[@]}"; do case ",$L_UP," in *",$a,"*) ;; *) L_MISS="${L_MISS:+$L_MISS, }$a" ;; esac; done
}
# Address used to self-test the proxy: $1=L_UP. With nothing listening, connect straight to gost inside the netns
probe_addr() {
  case ",$1," in *,127.0.0.1,*|*,0.0.0.0,*) echo 127.0.0.1 ;; ,,) echo "$VETH_NS_IP" ;; *) echo "${1%%,*}" ;; esac
}
fmt_listen() { local s=":$2, "; printf '%s:%s' "${1//,/$s}" "$2"; }   # "a,b" 8585 → a:8585, b:8585
# Says so when some addresses are not listening yet; $1 = separator between the two halves (a line break on narrow screens)
listen_note() {
  [ -n "$L_MISS" ] || return 0
  if [ -n "$L_UP" ]; then echo "Not listening yet: ${L_MISS}; ${1:-}added once it appears."
  else echo "no listen address exists yet: ${L_MISS}. ${1:-}Proxy unavailable until one appears."; fi
}

# Validation: returns 0 on success; on failure prints the reason and returns 1
settings_validate() {
  local k="$1" v="$2" c ok=0 n
  case "$k" in
    LISTEN) listen_norm "$v" >/dev/null || return 1; return 0;;
    SOCKS_PORT) [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 1 ] && [ "$v" -le 65535 ] || { log_err "Port must be 1-65535"; return 1; }; return 0;;
    MTU) [ "$v" = auto ] || { [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 576 ] && [ "$v" -le 9000 ]; } || { log_err "MTU must be auto or 576-9000"; return 1; }; return 0;;
    BACKOFF) [[ "$v" =~ ^[0-9]+([[:space:]]+[0-9]+)*$ ]] || { log_err "Backoff must be space-separated seconds, e.g. 5 30 60"; return 1; }; return 0;;
    ACCOUNT) n=$(accounts_count); [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge 1 ] && [ "$v" -le "${n:-0}" ] || { log_err "Account index must be 1-${n:-0}"; return 1; }; return 0;;
    SOCKS_USER) [ -z "$v" ] && return 0
      case "$v" in *@*|*:*|*/*|*\"*|*\'*|*\\*|*[[:space:]]*) log_err "Username must not contain @ : / quotes backslash whitespace"; return 1;; esac; return 0;;
    SOCKS_PASS) [ -z "$v" ] && return 0
      case "$v" in */*|*\"*|*\'*|*\\*|*[[:space:]]*) log_err "Password must not contain / quotes backslash whitespace"; return 1;; esac; return 0;;
    OC_EXTRA|EXTRA_PROBE_URL|NOTIFY_CMD) case "$v" in *$'\n'*) log_err "Must not contain newlines"; return 1;; esac; return 0;;
    FALLBACK_PROXY) [ -z "$v" ] || [ "$v" = auto ] || proxy_find "$v" >/dev/null || { log_err "Fallback proxy choice must be auto or the display name of a proxy in the list (ocm proxy list)"; return 1; }; return 0;;
    SESSION_RESTART) local _s; _s=$(_dur_to_s "$v") || { log_err "Planned restart format: 110m / 110min / 1h50m / 2h / bare number (minutes) / off"; return 1; }
      [ "$_s" = 0 ] || [ "$_s" -ge "$SESSION_RESTART_MIN" ] || { log_err "Planned restart must be at least $((SESSION_RESTART_MIN / 60)) minutes (or off)"; return 1; }; return 0;;
    NOTIFY_AFTER) local _n; _n=$(_dur_to_s "$v") && [ "$_n" -ge "$NOTIFY_AFTER_MIN" ] || { log_err "Notify delay format: 10m / 1h30m / bare number (minutes), at least 3 minutes"; return 1; }; return 0;;
  esac
  case "${SET_TYPE[$k]:-}" in
    choice) IFS=',' read -r -a _cs <<<"${SET_CHOICES[$k]}"
            for c in "${_cs[@]}"; do [ "${c%%:*}" = "$v" ] && ok=1; done
            [ $ok = 1 ] || { log_err "$k must be one of: $(for c in "${_cs[@]}"; do printf '%s ' "${c%%:*}"; done)"; return 1; } ;;
    int) [[ "$v" =~ ^[0-9]+$ ]] || { log_err "$k must be an integer"; return 1; } ;;
    "") log_err "Unknown setting: $k"; return 1;;
  esac
  return 0
}

# For display: value -> description
cfg_label() {
  local k="$1" v="${2-${CFG[$1]:-}}" c
  case "$k" in
    SOCKS_AUTH) if [ -n "${CFG[SOCKS_USER]:-}" ]; then echo "${CFG[SOCKS_USER]}:****"; else echo "none"; fi; return;;
    ACCOUNT) echo "${v}) $(account_field "$v" 1 2>/dev/null || echo '?')"; return;;
    OC_EXTRA) printf '%s\n' "${v:-(empty)}" | _redact_args oc; return;;
    EXTRA_PROBE_URL) printf '%s\n' "${v:-(empty)}" | _redact_url; return;;
    NOTIFY_CMD) if [ -n "$v" ]; then echo "set"; else echo "(empty)"; fi; return;;
    NOTIFY_AFTER) if [[ "$v" =~ ^[0-9]+$ ]]; then echo "$v minutes"; return; fi;;
    EGRESS_CHECK) if [ "$v" = extra ] && [ -z "${CFG[EXTRA_PROBE_URL]:-}" ]; then echo "Extra probe URL only ([Extra probe URL] is empty, so nothing is checked)"; return; fi;;
    FALLBACK_PROXY) if [ -z "$v" ] || [ "$v" = auto ]; then echo "Auto (first reachable one in list order)"; else echo "Fixed: $v"; fi; return;;
    SESSION_RESTART) local _s; _s=$(_dur_to_s "$v" 2>/dev/null) || _s=""
      if [ -z "$_s" ]; then echo "${v} (invalid format, treated as off)"; elif [ "$_s" = 0 ]; then echo "Off"; else echo "Reconnect when the session reaches $(fmt_dur "$_s") (${v})"; fi; return;;
  esac
  IFS=',' read -r -a _cs <<<"${SET_CHOICES[$k]:-}"
  for c in "${_cs[@]}"; do [ "${c%%:*}" = "$v" ] && { echo "${c#*:}"; return; }; done
  echo "$v"
}

# ============================================================================
#  Accounts (/root/.vpn_accounts.env)
#  Format: DisplayName|Username|Password|VPNHost|AuthGroup(optional)|Protocol(optional, overrides the global PROTOCOL)
#  The password is read only inside the supervisor and handed to openconnect via stdin; never exported, never printed.
# ============================================================================
# Strip a trailing CR so files edited on Windows (CRLF) work; the file itself is not rewritten
_accounts_lines() { { sed 's/\r$//' "$ACCOUNTS_FILE" | grep -vE '^[[:space:]]*#|^[[:space:]]*$'; } 2>/dev/null || true; }
accounts_count() { _accounts_lines | wc -l; }
# account_field <index> <column> (only fetches the needed column; never column 3 for display)
account_field() { _accounts_lines | awk -F'|' -v n="$1" -v c="$2" 'NR==n{print $c; f=1} END{exit !f}'; }
# Resolve a name or index to an index
account_resolve() {
  local a="$1"
  if [[ "$a" =~ ^[0-9]+$ ]]; then [ "$a" -ge 1 ] && [ "$a" -le "$(accounts_count)" ] && { echo "$a"; return 0; }; return 1; fi
  _accounts_lines | awk -F'|' -v a="$a" '$1==a{print NR; f=1; exit} END{exit !f}'
}
# Load an account into global variables (not exported)
account_load() {
  local line
  line=$(_accounts_lines | sed -n "${1}p")
  [ -n "$line" ] || { log_err "Account #$1 does not exist (${ACCOUNTS_FILE})"; return 1; }
  IFS='|' read -r VPN_DESC VPN_USER VPN_PASS VPN_HOST VPN_GROUP VPN_ACC_PROTO <<<"$line"
  [ -n "$VPN_USER" ] && [ -n "$VPN_PASS" ] && [ -n "$VPN_HOST" ] || { log_err "Account #$1 is missing username/password/host"; return 1; }
  return 0
}
accounts_list() {
  local n=0 def star=0 m name user host grp proto
  [ -f "$ACCOUNTS_FILE" ] || { echo "  (accounts file does not exist: $ACCOUNTS_FILE)"; return 0; }
  def=$(settings_load; printf '%s' "${CFG[ACCOUNT]}")   # read in a subshell: values set for this start only stay untouched, and ★ always means the saved default
  while IFS='|' read -r name user _ host grp proto; do
    n=$((n+1)); m="  "; [ "$n" != "$def" ] || { m="★ "; star=1; }
    printf '%s%d) %s  user:%s\n     host:%s\n' "$m" "$n" "$name" "$user" "$host"
    [ -z "$grp$proto" ] || printf '   %s%s\n' "${grp:+  group:$grp}" "${proto:+  protocol:$proto}"
  done < <(_accounts_lines)
  [ $n -gt 0 ] || echo "  (no accounts)"
  [ $star = 0 ] || echo "★ = default account"
}
gw_host_of() { local h; h=$(account_field "$1" 4 2>/dev/null || true); h=${h#https://}; h=${h#http://}; h=${h%%/*}; h=${h%%:*}; printf '%s' "$h"; }

# ============================================================================
#  Fallback proxies (kill switch = proxy: while the VPN is down, new SOCKS5 connections go through the proxies here)
#  File: /etc/oc-master/proxies.conf (600, contains plaintext passwords); format: see _proxies_template (written as the file header when the file is created).
#  Each line is first normalised into a gost proxy URL, then handed to gost itself to parse (gost -F URL -O yaml), so behaviour matches gost exactly.
# ============================================================================
_proxies_template() { cat <<'EOT'
# ocm fallback proxy list (used when the setting [Kill switch] = fallback proxy)
# This file contains plaintext passwords; its permissions must be 600: chmod 600 /etc/oc-master/proxies.conf
#
# While the VPN is down / reconnecting, new connections to the SOCKS5 proxy go through the proxies here; once the VPN recovers, new connections switch back to the VPN automatically,
# and connections established during fallback are not affected. If no proxy is reachable, connections fail outright and never use the VPS's own egress.
# With [Fallback proxy choice] = auto (default) the first reachable proxy from top to bottom is used; it can also be fixed to one display name.
# No restart needed after editing this file: the new content takes effect at the next disconnect. Test: ocm proxy test
#
# One proxy per line, in either of two notations (lines starting with # are comments, empty lines are ignored):
#
# Notation 1: pipe-separated columns (recommended)
#   DisplayName|Type|Address|Port|Username(optional)|Password(optional)
#   - characters such as @ : / % # ? in the username or password are written as-is, no escaping; the password is the last column, so it may even contain |
#   - without authentication, omit the last two columns
#
# Notation 2: URL
#   DisplayName|type://username:password@address:port[?params]
#   - if column 2 contains :// it is read as a URL
#   - special characters in the username/password must be URL-encoded: @ → %40   : → %3A   / → %2F   % → %25   # → %23
#
# Types (case-insensitive):
#   socks5      SOCKS5. Aliases s5, s5h, socks5h, socks are treated the same; target domains are always resolved by the upstream proxy (i.e. s5h behaviour)
#   socks4      SOCKS4 (no password, username optional)        socks4a   SOCKS4a
#   http        HTTP proxy (CONNECT). Alias h
#   https       HTTP proxy over TLS (same as http+tls)
#   ss          Shadowsocks: put the cipher in [Username] (e.g. aes-256-gcm, chacha20-ietf-poly1305) and the password in [Password]
#   socks5+tls  SOCKS5 wrapped in TLS
#   socks5+ws / socks5+wss   SOCKS5 over WebSocket (wss with TLS); set the path with the URL notation plus ?path=/ws
#   vmess / vless / trojan / hysteria are not supported: first run the matching client on this host with a socks5 port, then add that port here
#
# Address: domain or IPv4 (IPv6 addresses are not supported yet). Domains are resolved on the host (no DNS inside netns while the VPN is down).
#   If the proxy runs on this VPS, write 127.0.0.1 or localhost: the script replaces it with 192.168.200.1 (the host address as seen from netns),
#   so that proxy must listen on 0.0.0.0 or 192.168.200.1; one listening only on 127.0.0.1 cannot be reached.
#
# Examples (remove the leading # to enable):
# HK-backup|socks5|203.0.113.20|1080|user|p@ss:word
# NoAuth-S5|s5h|203.0.113.21|1080
# Office-HTTP|http|proxy.example.com|3128|alice|secret
# JP-SS|ss|203.0.113.30|8388|aes-256-gcm|ss-password
# TLS-proxy|https://bob:pa%40ss@proxy.example.com:443
# WS-proxy|socks5+wss://carol:pw@proxy.example.com:443?path=/ws
# Local-proxy|socks5|127.0.0.1|7890
EOT
}
_proxies_ensure_file() {
  mkdir -p "$CONF_DIR"; chmod 700 "$CONF_DIR" 2>/dev/null || true
  [ -f "$PROXIES_FILE" ] || ( umask 077; _proxies_template > "$PROXIES_FILE" )
  chmod 600 "$PROXIES_FILE" 2>/dev/null || true
}
_proxies_lines() { { tr -d '\r' < "$PROXIES_FILE" | grep -vE '^[[:space:]]*#|^[[:space:]]*$'; } 2>/dev/null || true; }
proxies_count() { _proxies_lines | wc -l; }
proxy_line() { _proxies_lines | sed -n "${1}p"; }
proxy_find() { _proxies_lines | awk -F'|' -v a="$1" '$1==a{print NR; f=1; exit} END{exit !f}'; }
# Index or display name → index
proxy_resolve_ref() {
  local a="$1" n; n=$(proxies_count)
  if [[ "$a" =~ ^[0-9]+$ ]]; then [ "$a" -ge 1 ] && [ "$a" -le "$n" ] && { echo "$a"; return 0; }; return 1; fi
  proxy_find "$a"
}
# Type alias → gost protocol name. Anything outside the whitelist is rejected: gost silently treats unknown protocol names as http (verified with socks5h://)
_proxy_norm_type() {
  case "${1,,}" in
    s5|s5h|socks|socks5|socks5h) echo socks5 ;;
    s4|socks4) echo socks4 ;;
    socks4a)   echo socks4a ;;
    h|http)    echo http ;;
    https|http+tls) echo http+tls ;;
    ss|shadowsocks) echo ss ;;
    socks5+tls|socks5+ws|socks5+wss) echo "${1,,}" ;;
    *) return 1 ;;
  esac
}
# URL percent-encoding (byte-wise, keeping only RFC 3986 unreserved characters)
_pct_enc() {
  local LC_ALL=C s="$1" i c o=""
  for ((i=0; i<${#s}; i++)); do
    c=${s:i:1}
    case "$c" in [A-Za-z0-9._~-]) o+=$c ;; *) printf -v c '%%%02X' "'$c"; o+=$c ;; esac
  done
  printf '%s' "$o"
}
# Percent-decode a URL part. Returns 1 on broken encoding or if control characters (newline etc.) come out
_pct_dec() {
  local o re='%([^0-9A-Fa-f]|.[^0-9A-Fa-f]|.?$|00)'
  [[ ! "$1" =~ $re ]] || return 1
  o=${1//\\/\\\\}; printf -v o '%b' "${o//%/\\x}"
  case "$o" in *[[:cntrl:]]*) return 1 ;; esac
  printf '%s' "$o"
}
# Parse one line → P_NAME P_TYPE P_HOST P_PORT P_AUTH, P_URL (for gost, includes auth, kept in memory only); on failure sets P_ERR and returns 1
proxy_parse() {
  local line="${1%$'\r'}" rest
  P_NAME=""; P_TYPE=""; P_HOST=""; P_PORT=""; P_URL=""; P_AUTH=0; P_ERR=""
  case "$line" in *"|"*) ;; *) P_ERR="missing | separator (expected DisplayName|Type|Address|Port... or DisplayName|URL)"; return 1 ;; esac
  P_NAME=${line%%|*}; rest=${line#*|}
  [ -n "$P_NAME" ] || { P_ERR="display name is empty"; return 1; }
  if [[ "$rest" == *"://"* ]]; then
    local re='^([A-Za-z0-9+]+)://(([^@/?#]*)@)?([A-Za-z0-9.-]+):([0-9]{1,5})/?(\?[^#[:space:]]*)?$'
    [[ "$rest" =~ $re ]] || { P_ERR="bad URL format (type://[username:password@]address:port[?params]; write @ : / in the password as %40 %3A %2F)"; return 1; }
    local sch=${BASH_REMATCH[1]} ui=${BASH_REMATCH[3]} q=${BASH_REMATCH[6]}
    P_HOST=${BASH_REMATCH[4]}; P_PORT=${BASH_REMATCH[5]}
    P_TYPE=$(_proxy_norm_type "$sch") || { P_ERR="unsupported type: $sch"; return 1; }
    [ -n "$ui" ] && P_AUTH=1
    P_URL="${P_TYPE}://${ui:+${ui}@}${P_HOST}:${P_PORT}${q}"
  else
    local t h p u pw ui="" r="$rest"
    # Cut out the first 4 columns one by one; everything left is the password (it may contain |, a trailing | is kept too; read would swallow a trailing |)
    t=${r%%|*}; r=${r#"$t"}; r=${r#|}
    h=${r%%|*}; r=${r#"$h"}; r=${r#|}
    p=${r%%|*}; r=${r#"$p"}; r=${r#|}
    u=${r%%|*}; r=${r#"$u"}; r=${r#|}
    pw=$r
    P_TYPE=$(_proxy_norm_type "$t") || { P_ERR="unsupported type: ${t:-(empty)}"; return 1; }
    P_HOST=$h; P_PORT=$p
    [[ "$P_HOST" =~ ^[A-Za-z0-9.-]+$ ]] || { P_ERR="address must be a domain or IPv4: ${P_HOST:-(empty)}"; return 1; }
    [[ "$P_PORT" =~ ^[0-9]{1,5}$ ]] || { P_ERR="port must be a number: ${P_PORT:-(empty)}"; return 1; }
    if [ -n "$u" ] || [ -n "$pw" ]; then
      ui=$(_pct_enc "$u"); [ -n "$pw" ] && ui+=":$(_pct_enc "$pw")"; P_AUTH=1
    fi
    P_URL="${P_TYPE}://${ui:+${ui}@}${P_HOST}:${P_PORT}"
  fi
  [ "$P_PORT" -ge 1 ] && [ "$P_PORT" -le 65535 ] || { P_ERR="port must be 1-65535"; return 1; }
  [ "$P_TYPE" = ss ] && [ "$P_AUTH" = 0 ] && { P_ERR="ss needs a cipher (username column) and a password"; return 1; }
  return 0
}
# Proxy address → IPv4. $2=ns: as seen from netns (a local proxy becomes the veth host address); host: as seen from the host
_proxy_ip() {
  local h="$1" ip=""
  if [[ "$h" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then ip=$h
  elif [ "${h,,}" = localhost ]; then ip=127.0.0.1
  else ip=$(timeout --foreground 5 getent ahostsv4 "$h" 2>/dev/null | awk 'NR==1{print $1}' || true); fi
  [ -n "$ip" ] || return 1
  [ "${2:-ns}" = ns ] && [[ "$ip" == 127.* ]] && ip=$VETH_HOST_IP
  printf '%s' "$ip"
}
_tcp_probe() { timeout --foreground 3 bash -c ">/dev/tcp/$1/$2" 2>/dev/null; }
# YAML single-quoted string: every character of the password is taken literally
_yaml_q() { local q="'"; printf "'%s'" "${1//$q/$q$q}"; }
# Is the installed gost v3? (v2 does not understand this config format)
_gost_v3() { gost -V 2>&1 | _gq -E 'gost v?3\.'; }
_gost_old() { command -v gost >/dev/null 2>&1 && ! _gost_v3; }
# gost v3 config of the main proxy; auto = SOCKS5 and HTTP on the same port. A file instead of -L: the password stays out of the process arguments and is not URL-decoded. $1=listen (address:port) $2=output file
_main_gen_yaml() {
  ( umask 077
    { printf 'services:\n- name: ocm\n  addr: "%s"\n  handler:\n    type: auto\n' "$1"
      if [ -n "${CFG[SOCKS_USER]:-}" ]; then printf '    auth:\n      username: %s\n      password: %s\n' "$(_yaml_q "${CFG[SOCKS_USER]}")" "$(_yaml_q "${CFG[SOCKS_PASS]}")"; fi
      printf '  listener:\n    type: tcp\n'
    } > "$2" )
}
# Generate the gost config: $1=URL $2=original address $3=actual IP $4=proxy port $5=listen (addr:port) $6=whether the listener uses SOCKS5 auth $7=output file
_proxy_gen_yaml() {
  local url="$1" host="$2" ip="$3" port="$4" listen="$5" auth="$6" out="$7" gl tmp ph="" pw="" l re='^([A-Za-z0-9+]+://[^@/?#:]*):([^@/?#]+)@(.*)$'
  gl="auto://${listen}"
  # gost -O only prints the parsed config and exits, without listening, but the URL shows up in the process arguments: the password is swapped for a random placeholder and put back afterwards.
  # Forms without user:password@ (ss with everything in base64, ?auth=) are passed to gost as they are
  if [[ "$url" =~ $re ]]; then
    pw=$(_pct_dec "${BASH_REMATCH[2]}") || return 1
    ph=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n'); [ ${#ph} = 32 ] || return 1
    ph="OCMPH$ph"; url="${BASH_REMATCH[1]}:${ph}@${BASH_REMATCH[3]}"
  fi
  tmp=$(umask 077; mktemp "${out}.XXXXXX") || return 1
  if ! timeout 10 gost -L "$gl" -F "$url" -O yaml > "$tmp" 2>/dev/null || ! grep -q '^chains:' "$tmp"; then rm -f "$tmp"; return 1; fi
  if [ -n "$ph" ]; then
    ( umask 077; while IFS= read -r l; do [[ "$l" != *"password: $ph" ]] || l="${l%"$ph"}$(_yaml_q "$pw")"; printf '%s\n' "$l"; done < "$tmp" > "$tmp.1" )
    if [ ! -s "$tmp.1" ] || grep -q "$ph" "$tmp.1"; then rm -f "$tmp" "$tmp.1"; return 1; fi
    mv -f "$tmp.1" "$tmp"
  fi
  if [ "$host" != "$ip" ]; then
    # Replace the node address with the resolved IP (no DNS inside netns while the VPN is down); TLS serverName keeps the original domain
    ( umask 077; awk -v from="addr: ${host}:${port}" -v to="addr: ${ip}:${port}" '
        /^chains:/ {c=1}
        c && !n && (i=index($0, from)) { $0=substr($0,1,i-1) to substr($0,i+length(from)); n=1 }
        {print} END{exit !n}' "$tmp" > "$tmp.2" ) || { rm -f "$tmp" "$tmp.2"; return 1; }
    mv -f "$tmp.2" "$tmp"
  fi
  # The listener's credentials go straight into the config: not via process arguments, not URL-decoded
  if [ "$auth" = 1 ] && [ -n "${CFG[SOCKS_USER]:-}" ]; then
    ( umask 077; { sed '/^ *type: auto$/q' "$tmp"; printf '      auth:\n        username: %s\n        password: %s\n' "$(_yaml_q "${CFG[SOCKS_USER]}")" "$(_yaml_q "${CFG[SOCKS_PASS]}")"; sed '1,/^ *type: auto$/d' "$tmp"; } > "$tmp.3" ) || { rm -f "$tmp" "$tmp.3"; return 1; }
    mv -f "$tmp.3" "$tmp"
  fi
  chmod 600 "$tmp"; mv -f "$tmp" "$out"
}
proxies_list() {
  local n=0 line
  [ -f "$PROXIES_FILE" ] || { echo "  (proxy file does not exist: $PROXIES_FILE)"; return 0; }
  while IFS= read -r line; do
    n=$((n+1))
    if proxy_parse "$line"; then
      printf '  %d) %s  %s  %s:%s%s\n' "$n" "$P_NAME" "$P_TYPE" "$P_HOST" "$P_PORT" "$( [ "$P_AUTH" = 1 ] && echo '  (with auth)')"
    else
      echo -e "  ${n}) ${C_RED}${line%%|*}  format error: ${P_ERR} (this line will be skipped)${C_RESET}"
    fi
  done < <(_proxies_lines)
  [ $n -gt 0 ] || echo "  (no fallback proxies yet)"
  return 0
}
# Access https://api.ipify.org once from this host through the proxy and print the egress IP (the IP websites see during fallback)
proxy_test_one() {
  local line ip t0 t1 dir port pid eg i
  ! _gost_old || { log_err "Fallback proxies need gost v3; v2 is installed."; return 1; }
  line=$(proxy_line "$1")
  proxy_parse "$line" || { printf '  %s) %s: format error: %s\n' "$1" "${line%%|*}" "$P_ERR"; return 1; }
  printf '  %s) %s (%s %s:%s)' "$1" "$P_NAME" "$P_TYPE" "$P_HOST" "$P_PORT"
  ip=$(_proxy_ip "$P_HOST" host) || { echo " → domain resolution failed ❌"; return 1; }
  t0=$(ms_now)
  _tcp_probe "$ip" "$P_PORT" || { echo " → ${ip}:${P_PORT} TCP unreachable ❌"; return 1; }
  t1=$(ms_now); printf ' → %s TCP %sms' "$ip" "$((t1 - t0))"
  command -v gost >/dev/null 2>&1 || { echo ", gost not installed, skipping the egress test"; return 0; }
  dir=$(mktemp -d)
  for i in 1 2 3 4 5 6 7 8 9 10; do port=$(( RANDOM % 20000 + 30000 )); ss -Hlnt "sport = :$port" 2>/dev/null | grep -q . || break; done
  _proxy_gen_yaml "$P_URL" "$P_HOST" "$ip" "$P_PORT" "127.0.0.1:${port}" 0 "$dir/t.yaml" \
    || { echo ", gost cannot parse this proxy ❌"; rm -rf "$dir"; return 1; }
  gost -C "$dir/t.yaml" >/dev/null 2>&1 & pid=$!
  for i in 1 2 3 4 5 6; do ss -Hlnt "sport = :$port" 2>/dev/null | grep -q . && break; sleep 0.5; done
  rm -f "$dir/t.yaml"
  eg=$("$CURL_CMD" -4 -s --connect-timeout 8 --max-time 15 -x "socks5h://127.0.0.1:${port}" https://api.ipify.org 2>/dev/null || true)
  kill "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; rm -rf "$dir"
  if [[ "$eg" =~ ^[0-9.]+$ ]]; then echo ", egress via proxy ${eg} ✅"; return 0; fi
  echo ", access via the proxy failed (auth / protocol / the proxy's own network?) ❌"; return 1
}
proxy_test_all() {
  local n i; n=$(proxies_count)
  [ "$n" -gt 0 ] || { echo "  (no fallback proxies yet)"; return 0; }
  ! _gost_old || { log_err "Fallback proxies need gost v3; v2 is installed."; return 1; }
  echo "Accessing https://api.ipify.org from this host through each proxy (the egress IP shown is what websites see during fallback):"
  for ((i=1; i<=n; i++)); do proxy_test_one "$i" || true; done
  return 0
}
_proxy_name_ok() {
  local d="$1"
  [ -n "$d" ] || { log_err "Display name cannot be empty"; return 1; }
  case "$d" in *"|"*) log_err "Display name must not contain |"; return 1 ;; esac
  [ "$d" = auto ] && { log_err "auto is reserved; choose another display name"; return 1; }
  proxy_find "$d" >/dev/null && { log_err "A proxy with this name already exists: $d"; return 1; }
  return 0
}
# Validate, then append one line (pipe or URL notation)
proxy_add_line() {
  local line="${1%$'\r'}"
  proxy_parse "$line" || { log_err "Format error: $P_ERR (format help: ocm proxy format)"; return 1; }
  _proxy_name_ok "$P_NAME" || return 1
  _proxies_ensure_file
  printf '%s\n' "$line" >> "$PROXIES_FILE"; chmod 600 "$PROXIES_FILE"
  ev "CONFIG proxy add name=${P_NAME// /_} type=$P_TYPE addr=${P_HOST}:${P_PORT}"
  log "Added fallback proxy: ${P_NAME} (${P_TYPE} ${P_HOST}:${P_PORT}$( [ "$P_AUTH" = 1 ] && echo ', with auth'))"
  return 0
}
proxy_add_interactive() {
  local d t h p u="" pw="" path line yn ui=""
  echo "Types: socks5 (s5 / s5h)  socks4  socks4a  http  https  ss  socks5+tls  socks5+ws  socks5+wss"
  read -rp "Display name: " d || return 1; _proxy_name_ok "$d" || return 1
  read -rp "Type [socks5]: " t || return 1
  t=$(_proxy_norm_type "${t:-socks5}") || { log_err "Unsupported type"; return 1; }
  read -rp "Address (domain or IPv4; for a proxy on this host enter 127.0.0.1): " h || return 1
  read -rp "Port: " p || return 1
  case "$t" in
    ss) read -rp "Cipher [aes-256-gcm]: " u || return 1; u=${u:-aes-256-gcm}
        read -rsp "Password: " pw || return 1; echo ;;
    socks4|socks4a) read -rp "Username (optional, Enter to skip): " u || return 1 ;;
    *) read -rp "Username (optional, Enter to skip): " u || return 1
       if [ -n "$u" ]; then read -rsp "Password: " pw || return 1; echo; fi ;;
  esac
  if [[ "$t" == *+ws || "$t" == *+wss ]]; then
    read -rp "WebSocket path [/ws]: " path || return 1; path=${path:-/ws}; [[ "$path" == /* ]] || path="/$path"
    if [ -n "$u$pw" ]; then ui=$(_pct_enc "$u"); [ -n "$pw" ] && ui+=":$(_pct_enc "$pw")"; ui+="@"; fi
    line="${d}|${t}://${ui}${h}:${p}?path=$(_pct_enc "$path")"
  else
    line="${d}|${t}|${h}|${p}"
    [ -n "$u$pw" ] && line+="|${u}"
    [ -n "$pw" ] && line+="|${pw}"
  fi
  proxy_add_line "$line" || return 1
  read -rp "Test this proxy now? [Y/n]: " yn || yn=n
  [[ "$yn" =~ ^[nN]$ ]] || proxy_test_one "$(proxy_find "$d")" || true
  return 0
}
proxy_del() {
  local i name
  i=$(proxy_resolve_ref "$1") || { log_err "Proxy not found: $1"; return 1; }
  name=$(proxy_line "$i" | cut -d'|' -f1)
  ( umask 077; awk -v n="$i" '/^[[:space:]]*#/ || /^[[:space:]]*$/ {print; next} {k++; if (k!=n) print}' "$PROXIES_FILE" > "${PROXIES_FILE}.tmp" ) \
    || { log_err "Delete failed: cannot write the temporary file"; rm -f "${PROXIES_FILE}.tmp"; return 1; }
  mv -f "${PROXIES_FILE}.tmp" "$PROXIES_FILE"; chmod 600 "$PROXIES_FILE"
  ev "CONFIG proxy del name=${name// /_}"; log "Deleted: $name"
  settings_load
  if [ "${CFG[FALLBACK_PROXY]}" = "$name" ]; then
    CFG[FALLBACK_PROXY]=auto; settings_save; ev "CONFIG FALLBACK_PROXY: ${name// /_} -> auto"
    log_warn "[Fallback proxy choice] was fixed to this proxy; reset to auto (if the VPN is running, this takes effect after a restart)."
  fi
  return 0
}
proxy_choose() {
  local a v i old
  proxies_list
  read -rp "Index or display name = use only that one; a = back to auto (Enter cancels): " a || return 0
  [ -z "$a" ] && return 0
  if [ "$a" = a ] || [ "$a" = auto ]; then v=auto
  else i=$(proxy_resolve_ref "$a") || { log_err "Proxy not found: $a"; return 1; }; v=$(proxy_line "$i" | cut -d'|' -f1); fi
  settings_load; old=${CFG[FALLBACK_PROXY]}; CFG[FALLBACK_PROXY]=$v; settings_save
  ev "CONFIG FALLBACK_PROXY: ${old// /_} -> ${v// /_}"; log "Fallback proxy choice: $(cfg_label FALLBACK_PROXY)"
  _settings_restart_note FALLBACK_PROXY cfg
  return 0
}
manage_proxies() {
  _proxies_ensure_file
  local c a fs fa fn
  while true; do
    clear 2>/dev/null || true; settings_load
    title "🔀 Manage Fallback Proxies (${PROXIES_FILE})"; sep
    echo -e "  Kill switch: ${C_CYAN}$(cfg_label KILL_SWITCH)${C_RESET}   Fallback proxy choice: ${C_CYAN}$(cfg_label FALLBACK_PROXY)${C_RESET}"
    [ "${CFG[KILL_SWITCH]}" = proxy ] || echo -e "  ${C_GREY}(the proxies here are only used once [Kill switch] is set to [Fallback proxy]: main menu 5 → Kill switch)${C_RESET}"
    if [ -r "$FB_STATE_FILE" ]; then read -r fs fa fn < "$FB_STATE_FILE"; echo -e "  ${C_YELLOW}In use: ${fn} (${fa})${C_RESET}"; fi
    sep; proxies_list; sep
    echo "  1) Add (field by field)       2) Add (paste one line: pipe or URL notation)   3) Delete"
    echo "  4) Test all (shows egress IP)  5) Choose which one to use (auto / fixed)      6) Format help"
    echo "  0) Back                       you can also edit ${PROXIES_FILE} directly (no restart needed)"
    read -rp "Select: " c || return 0
    case "$c" in
      1) proxy_add_interactive || true; _pause ;;
      2) read -rsp "Paste one line and press Enter (input is not echoed): " a || a=""; echo
         if [ -n "$a" ]; then proxy_add_line "$a" || true; fi; _pause ;;
      3) read -rp "Index or display name to delete: " a || a=""
         if [ -n "$a" ]; then proxy_del "$a" || true; fi; _pause ;;
      4) proxy_test_all || true; _pause ;;
      5) proxy_choose || true; _pause ;;
      6) _proxies_template | less -R -F -X || true ;;
      0|"") return 0 ;;
      *) log_err "Invalid option"; sleep 1 ;;
    esac
  done
}
cmd_proxy() {
  check_root; settings_load
  local sub="${1:-list}" i; shift || true
  case "$sub" in
    list|ls) echo "Fallback proxies (${PROXIES_FILE})  Kill switch: $(cfg_label KILL_SWITCH)  Choice: $(cfg_label FALLBACK_PROXY)"; proxies_list ;;
    add)     if [ $# -ge 1 ]; then proxy_add_line "$1" || return 2; else proxy_add_interactive || return 1; fi ;;
    del|rm)  [ $# -ge 1 ] || { log_err "Usage: ocm proxy del <index|display name>"; return 2; }; proxy_del "$1" || return 1 ;;
    test)    if [ $# -ge 1 ]; then i=$(proxy_resolve_ref "$1") || { log_err "Proxy not found: $1"; return 2; }; proxy_test_one "$i" || return 1
             else proxy_test_all || return 1; fi ;;
    format)  _proxies_template ;;
    path)    echo "$PROXIES_FILE" ;;
    *) log_err "Usage: ocm proxy list | add ['line'] | del <index|name> | test [index|name] | format | path"; return 2 ;;
  esac
  return 0
}

# --- Stop & cleanup ---
cleanup_ssh_protect_routes() {
  local vps4="" vps6=""
  if [ -f "$STATE_FILE" ]; then
    log_info "🔍 Loading routing info from the state file for precise cleanup..."
    # || true: if the state file exists but lacks this key, grep returns 1, the assignment fails, and set -e would
    # abort the whole cleanup (measured: exited without cleaning a single field, all policy routes left behind).
    vps4=$(grep '^VPS4=' "$STATE_FILE" | cut -d'=' -f2 || true)
    vps6=$(grep '^VPS6=' "$STATE_FILE" | cut -d'=' -f2 || true)
  else
    log_warn "State file not found, attempting generic cleanup."
  fi

  [ -n "$vps4" ] && { "$IP_CMD" rule del from "$vps4" table "$RT4_NAME" priority 500 2>/dev/null || true; log "Attempted to clean up IPv4 rule (from $vps4)"; }
  [ -n "$vps6" ] && { "$IP_CMD" -6 rule del from "$vps6" table "$RT6_NAME" priority 500 2>/dev/null || true; log "Attempted to clean up IPv6 rule (from $vps6)"; }
  
  log_info "🧹 Cleaning up all leftover rules pointing to $RT4_NAME and $RT6_NAME..."
  while "$IP_CMD" rule del table "$RT4_NAME" 2>/dev/null; do log "  -> Removed an orphaned IPv4 rule"; done
  while "$IP_CMD" -6 rule del table "$RT6_NAME" 2>/dev/null; do log "  -> Removed an orphaned IPv6 rule"; done

  "$IP_CMD" route flush table "$RT4_ID" 2>/dev/null || true
  "$IP_CMD" -6 route flush table "$RT6_ID" 2>/dev/null || true
  log "✅ Policy routes completely cleaned up"
}

# ============================================================================
#  Port forwarding backends (self-contained module - new schemes only touch this section)
# ----------------------------------------------------------------------------
#  Inside netns the VPN is global (default route default dev tun0), so "forwarding a host port to the gost
#  inside netns" has only two workable routes, each implemented as a self-contained backend that the main flow calls by name:
#
#    socat    - process-level relay (preferred). client<->socat and socat<->gost are two separate connections,
#                both ends of the host<->netns leg are on the directly connected veth subnet, so no return routing is needed.
#    iptables - double NAT (fallback). DNAT sends the packet into netns, SNAT rewrites the source to the host veth address.
#                Without SNAT it is dead: if the destination of gost's reply is not on the veth subnet, 127.0.0.1
#                goes to lo and never leaves netns, other addresses are swallowed by tun0, and the client never gets a reply.
#                Measured locally: with DNAT only, all four access paths failed; adding one SNAT rule made them all work at once.
#
#  Unified entry points (the main flow only knows these three):
#     _fwd_avail <name>                   -> is this backend currently usable
#     _fwd_sync <backend> <port> <addrs>  -> goes through the addresses: adds those on this host that are not listening, drops those not on this host.
#                                            Results are in _FWD_UP (listening) and _FWD_LOST (found missing and added again);
#                                            returns 1 if some address is on this host but none could be set up. Used at startup and for periodic repair
#     _fwd_teardown <backend>             -> removes everything, safe to call repeatedly
#  The backend is decided directly by the menu item (3=socat / 4=iptables); there is no longer a "choose preference" step.
#  New backend: write _fwd_sync_<name> and _fwd_teardown_<name>, add a line in _fwd_avail and each dispatcher
#            and an item in the menu; the main flow, stop flow and status display need no changes.
# ============================================================================
_FWD_DESC=""    # backend actually used (written as FORWARDER into state)
_FWD_UP=""      # addresses already listening (written to state as LISTEN_UP)
_FWD_LOST=""    # processes or rules found missing this time, one per line
_FWD_AT=0       # time of the last check

_fwd_avail() {
  case "$1" in
    socat)    command -v socat &>/dev/null ;;
    iptables) command -v iptables &>/dev/null || [ -x "$IPTABLES_CMD" ] ;;
    *)        return 1 ;;
  esac
}

_addr_here() { [ "$1" = 0.0.0.0 ] || "$IP_CMD" -4 route get "$1" 2>/dev/null | _gq '^local '; }   # is this address on this host now
_fwd_sync() {
  local a; local -a as=() here=(); _FWD_UP=""; _FWD_LOST=""
  IFS=',' read -r -a as <<<"$3"
  for a in "${as[@]}"; do if _addr_here "$a"; then here+=("$a"); fi; done
  case "$1" in
    socat|iptables) "_fwd_sync_$1" "$2" "${here[@]}" || return 1 ;;
    *) log_err "Unknown forwarding backend: $1"; return 1 ;;
  esac
  [ ${#here[@]} = 0 ] || [ -n "$_FWD_UP" ]
}
_fwd_teardown() {
  case "${1:-}" in
    socat|iptables) "_fwd_teardown_$1" ;;
    # State file lost, or written by an older version without the FORWARDER key: remove whatever is there
    *) _fwd_teardown_socat; _fwd_teardown_iptables; _fwd_purge ;;
  esac
}

# --- Backend 1: socat (process-level relay, default and preferred) ---
# One process per address, plus an IPv6 one for 0.0.0.0 (its address is recorded as ::). Each PID file line is "PID address"; older versions had only a PID
# Is this a socat started by this program: also check the forwarding target on its command line, as the PID may have been reused by somebody else's socat
_is_socat() { local c=""; [[ "$1" =~ ^[0-9]+$ ]] && { read -r c < "/proc/$1/comm"; } 2>/dev/null && [ "$c" = socat ] && grep -qaF "TCP4:${VETH_NS_IP}:" "/proc/$1/cmdline" 2>/dev/null; }
_fwd_sync_socat() {
  local port="$1" p a; local -A run=() want=(); local -a new=(); shift
  for a in "$@"; do want[$a]=1; if [ "$a" = 0.0.0.0 ] && [ -e /proc/net/if_inet6 ]; then want[::]=1; fi; done
  while read -r p a; do
    if [ -z "${want[${a:-?}]:-}" ]; then if _is_socat "$p"; then kill "$p" 2>/dev/null || true; fi
    elif _is_socat "$p"; then run[$a]=$p
    else _FWD_LOST="${_FWD_LOST}child-died socat pid=$p addr=$a → restart"$'\n'; fi
  done < <(cat "$SOCAT_PID_FILE" 2>/dev/null)
  for a in "${!want[@]}"; do
    [ -z "${run[$a]:-}" ] || continue
    if [ "$a" = :: ]; then socat TCP6-LISTEN:"${port}",ipv6only=1,fork,reuseaddr TCP4:"${VETH_NS_IP}:${port}" >/dev/null 2>&1 &
    else socat TCP4-LISTEN:"${port}",bind="$a",fork,reuseaddr TCP4:"${VETH_NS_IP}:${port}" >/dev/null 2>&1 & fi
    run[$a]=$!; new+=("$a")
  done
  _fwd_socat_save
  if [ ${#new[@]} -gt 0 ]; then
    sleep 1   # socat exits right away if the port is taken or the address has just gone
    for a in "${new[@]}"; do _is_socat "${run[$a]}" || unset "run[$a]"; done
    _fwd_socat_save
  fi
  for a in "$@"; do [ -z "${run[$a]:-}" ] || _FWD_UP="${_FWD_UP:+$_FWD_UP,}$a"; done
  return 0
}
_fwd_socat_save() { local a; for a in "${!run[@]}"; do echo "${run[$a]} $a"; done > "$SOCAT_PID_FILE"; }   # run belongs to the caller, _fwd_sync_socat
_fwd_teardown_socat() {
  local p _
  while read -r p _; do if _is_socat "$p"; then kill "$p" 2>/dev/null || true; fi; done < <(cat "$SOCAT_PID_FILE" "$SOCAT_PID_FILE_V6" 2>/dev/null)
  return 0
}

# --- Backend 2: iptables double NAT (fallback when socat is absent) ---
# Each rule lives in a RULE_* variable numbered by address (e.g. RULE_DNAT_OUTPUT_10_0_0_5); writing state and teardown go through all of them. Older versions had four keys without numbers
_fwd_rule() { # has|add|del state-key
  local t=nat ch op=-C
  case "$2" in RULE_DNAT_OUTPUT*) ch=OUTPUT ;; RULE_DNAT_PREROUTING*) ch=PREROUTING ;; RULE_SNAT) ch=POSTROUTING ;; RULE_FORWARD) t=filter; ch=FORWARD ;; *) return 1 ;; esac
  case "$1" in add) op=-A; [ $t = nat ] || op=-I ;; del) op=-D ;; esac
  # shellcheck disable=SC2086  # the rule string has to be split into arguments
  "$IPTABLES_CMD" -w -t $t $op $ch ${!2} 2>/dev/null
}
# Remove leftover forwarding rules by their target address, regardless of the state file: if that is lost (/run cleared, abnormal exit),
# they would let other machines reach the proxy even with "local only", or hijack local traffic to the same port on external hosts. Used only before the first setup of a session and on teardown
_fwd_purge() {
  local n=${VETH_NS_IP//./\\.} h=${VETH_HOST_IP//./\\.} l
  while IFS= read -r l; do xargs "$IPTABLES_CMD" -w -t nat <<<"-D ${l#-A }" 2>/dev/null || true; done < <("$IPTABLES_CMD" -w -t nat -S 2>/dev/null \
    | grep -E -- "^-A (OUTPUT|PREROUTING) .*--to-destination $n:[0-9]+( |\$)|^-A POSTROUTING .*-d $n/32 .*--to-source $h( |\$)")
}
# shellcheck disable=SC2034  # the RULE_* variables are used through ${!RULE_@}
_fwd_sync_iptables() {
  # Must be split into several locals: within one local statement ${port} is not yet in effect when expanded and would be looked up in the callers.
  local port="$1" a n k prev=" ${!RULE_@} "; shift
  local dst="${VETH_NS_IP}:${port}"; local -A keep=()
  # Key precondition: after OUTPUT DNAT, locally generated traffic still has source address 127.0.0.1. After DNAT
  # netfilter re-routes the packet (ip_route_me_harder), and the kernel uses route_localnet to decide whether
  # 127.0.0.0/8 may leave "this interface"; the default 0 = no, the packet is dropped as a martian,
  # never even reaching POSTROUTING (measured: DNAT counter keeps rising, SNAT counter stays 0, nothing captured on veth).
  # The kernel value is IN_DEV_ORCONF - all and the interface value are ORed, so enabling just this veth is enough,
  # no need to touch the global all; the impact is limited to the interface this script creates, and the setting disappears with the veth.
  sysctl -w "net.ipv4.conf.${VETH_HOST}.route_localnet=1" >/dev/null 2>&1 || true
  if [ $# -gt 0 ]; then RULE_SNAT="-p tcp -d ${VETH_NS_IP} --dport ${port} -j SNAT --to-source ${VETH_HOST_IP}"; keep[RULE_SNAT]=1; fi
  for a in "$@"; do
    n=${a//./_}; keep[RULE_DNAT_OUTPUT_$n]=1
    if [ "$a" = 127.0.0.1 ]; then
      # Local listen only: restrict the destination to 127.0.0.1 and add no PREROUTING - same semantics as socat bind 127.0.0.1
      printf -v "RULE_DNAT_OUTPUT_$n" '%s' "-p tcp -d 127.0.0.1 --dport ${port} -j DNAT --to-destination ${dst}"; continue
    fi
    keep[RULE_DNAT_PREROUTING_$n]=1; keep[RULE_FORWARD]=1
    # Incoming connections must reach the netns even if the FORWARD policy of the host is DROP: allow only DNATed ones to the proxy port
    RULE_FORWARD="-o ${VETH_HOST} -d ${VETH_NS_IP} -p tcp --dport ${port} -m conntrack --ctstate DNAT -m comment --comment ocm-netns -j ACCEPT"
    if [ "$a" = 0.0.0.0 ]; then
      # Open to all: locally generated traffic goes through OUTPUT, external traffic through PREROUTING; both are needed.
      # The OUTPUT rule uses addrtype to restrict to "destination is a local address": it covers 127.0.0.1 and the host's private IP
      # (for the latter, measured, PREROUTING alone does not connect - local traffic never passes PREROUTING), without
      # hijacking local traffic to the same port on external hosts. addrtype verified working: the counter increases when the destination is a local address
      # and stays unchanged when the destination is 1.1.1.1.
      printf -v "RULE_DNAT_OUTPUT_$n" '%s' "-p tcp -m addrtype --dst-type LOCAL --dport ${port} -j DNAT --to-destination ${dst}"
      printf -v "RULE_DNAT_PREROUTING_$n" '%s' "-p tcp --dport ${port} -j DNAT --to-destination ${dst}"
    else
      # A given address: also require it to be local, otherwise traffic to another machine that takes over the address would be hijacked
      for k in OUTPUT PREROUTING; do printf -v "RULE_DNAT_${k}_$n" '%s' "-p tcp -d ${a} -m addrtype --dst-type LOCAL --dport ${port} -j DNAT --to-destination ${dst}"; done
    fi
  done
  for k in "${!RULE_@}"; do
    if [ -z "${keep[$k]:-}" ]; then _fwd_rule del "$k" || true; unset "$k"; continue; fi
    _fwd_rule has "$k" && continue
    case "$prev" in *" $k "*) _FWD_LOST="${_FWD_LOST}forward-rule-lost $k → restored"$'\n' ;; esac
    _fwd_rule add "$k" || { log_err "Failed to add the iptables rule: $k"; return 1; }
  done
  a="$*"; _FWD_UP=${a// /,}
}
_fwd_teardown_iptables() {
  # RULE_* come from the state file: both the ones numbered by address and the four keys left by older versions
  local k
  for k in "${!RULE_@}"; do _fwd_rule del "$k" || true; unset "$k"; done
  return 0
}

# Default mode: if openconnect is killed hard (e.g. out of memory) vpnc-script never runs its restore step, leaving the host without a default route and with the VPN's DNS.
# So a copy is saved before each connection and restored afterwards. File format: one BOOT= line, some ROUTE= lines, a separator, then resolv.conf verbatim
# If any step cannot be written (e.g. disk full) the whole copy is dropped: half a copy would break the restore. A host without resolv.conf is not a failure
hostnet_save() {
  [ ! -f "$HOSTNET_SAVED" ] || return 0
  local r; r=$("$IP_CMD" -4 route show default 2>/dev/null | grep -vE ' dev (tun|ocmtun)' | sed -E 's/ (linkdown|dead)//g' || true)
  [ -n "$r" ] || return 0
  if mkdir -p "$DEPS_STATE_DIR" 2>/dev/null && ( umask 077
    { echo "BOOT=$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" && sed 's/^/ROUTE=/' <<<"$r" && echo "--- resolv.conf" \
      && { [ ! -e /etc/resolv.conf ] || cat /etc/resolv.conf; }; } > "$HOSTNET_SAVED.tmp" ) 2>/dev/null \
    && mv -f "$HOSTNET_SAVED.tmp" "$HOSTNET_SAVED" 2>/dev/null; then return 0; fi
  rm -f "$HOSTNET_SAVED.tmp"; ev "NET save-failed $HOSTNET_SAVED"
  return 1
}
# Safe to call repeatedly; does nothing if there is nothing to restore. Only fills in what is missing: the route only if there is no IPv4 default route at all (never after a reboot);
# resolv.conf only if it is still the one written by the VPN. The content is overwritten in place, so a symlink stays a symlink
hostnet_recover() {
  [ -f "$HOSTNET_SAVED" ] || return 0
  if is_vpn_running; then return 0; fi
  local l ok=1
  if [ "$(sed -n '1s/^BOOT=//p' "$HOSTNET_SAVED")" = "$(cat /proc/sys/kernel/random/boot_id 2>/dev/null)" ] && ! "$IP_CMD" -4 route show default 2>/dev/null | _gq .; then
    while IFS= read -r l; do
      # shellcheck disable=SC2086
      if "$IP_CMD" route add $l 2>/dev/null; then ev "NET restored default route: $l"; else ok=0; ev "NET restore-failed route: $l"; fi
    done < <(sed -n '/^--- /q; s/^ROUTE=//p' "$HOSTNET_SAVED")
  fi
  # If the copy has no DNS content (separator missing, or nothing after it) leave resolv.conf alone, so it is never emptied
  if grep -q VPNC_GENERATED /etc/resolv.conf 2>/dev/null && sed '1,/^--- resolv.conf$/d' "$HOSTNET_SAVED" 2>/dev/null | _gq .; then
    if sed '1,/^--- resolv.conf$/d' "$HOSTNET_SAVED" 2>/dev/null > /etc/resolv.conf; then ev "NET restored resolv.conf"; else ok=0; ev "NET restore-failed resolv.conf"; fi
  fi
  [ $ok = 0 ] || rm -f "$HOSTNET_SAVED"
  return 0
}

# Entry point for systemd's ExecStopPost. After a hard kill openconnect needs a moment to finish exiting (tearing down the interface), and restoring would be skipped, so wait for it, at most 10 seconds.
# If it is still there after that, do not restore; the saved copy stays for next time
_recover_net() {
  [ -f "$HOSTNET_SAVED" ] || return 0
  local end=$((SECONDS + 10))
  while is_vpn_running; do
    if [ $SECONDS -ge $end ]; then ev "NET recover-skipped openconnect still running after 10s"; return 0; fi
    sleep 0.2
  done
  hostnet_recover
}

# v7's stop_vpn is kept verbatim as the low-level cleanup function (tears down each mode's processes, routes, netns per state).
_teardown_session() {
  # Must not return early when the state file exists: a failed start has already written state and set up policy routes; returning early would skip
  # cleanup_ssh_protect_routes and rm - leaving ip rules and state behind (measured 4 leftover ip rule lines;
  # with the guard job installed it would also reconnect with the bad account every 5 minutes).
  if ! is_vpn_running && ! [ -f "$GOST_PID_FILE" ] && ! [ -f "$SOCAT_PID_FILE" ] && ! [ -f "$STATE_FILE" ] && ! [ -f "$SYSCTL_STATE_FILE" ] && ! [ -f "$HOSTNET_SAVED" ]; then log_info "VPN is not running"; return; fi
  log_info "Stopping VPN and cleaning up the environment...";
  # || true: this line is especially dangerous - the assignment is the last command of `[ -f ] && ...`, and a failure would terminate
  # the whole stop_vpn: processes not killed, temp files not removed, fallback job not cancelled (measured rc=1 and nothing cleaned).
  local MODE; [ -f "$STATE_FILE" ] && MODE=$(grep '^MODE=' "$STATE_FILE" | cut -d'=' -f2 || true)

  case "${MODE:-unknown}" in
    netns)
      log_info "Stopping netns mode..."
      if [ -f "$STATE_FILE" ]; then
        # shellcheck disable=SC1090  # state file that exists only at run time, written by this script
        . "$STATE_FILE" 2>/dev/null || true
        # Teardown is left to the backend module: socat kills processes, iptables deletes rules; the main flow does not know rule shapes.
        # A FORWARDER=iptables left by older versions (storing only RULE_DNAT_*/RULE_FORWARD) also goes through here.
        _fwd_teardown "${FORWARDER:-}"
      fi
      [ -f "$GOST_PID_FILE" ] && kill "$(cat "$GOST_PID_FILE")" 2>/dev/null || true
      [ -f "$FB_GOST_PID_FILE" ] && kill "$(cat "$FB_GOST_PID_FILE")" 2>/dev/null || true
      if [ -f "$PID_FILE" ]; then
        local oc_pid; oc_pid="$(cat "$PID_FILE" 2>/dev/null || echo "")"
        # Same as default|ocproxy: the pid file may be a stale record, verify identity before signalling
        if [ -n "$oc_pid" ] && [ "$(cat /proc/${oc_pid}/comm 2>/dev/null)" = "openconnect" ]; then
          kill "$oc_pid" 2>/dev/null || true
          # Must wait for openconnect to exit by itself before tearing down netns/veth: it first logs out from the gateway,
          # and the logout goes over exactly this veth->NAT path (tearing it down first leaves it stuck on a TLS timeout, see _wait_pid_gone).
          _wait_pid_gone "$oc_pid"
        fi
      fi
      cleanup_netns
      ;;
    default|ocproxy)
      log_info "Stopping ${MODE} mode..."
      # Same reasoning as the netns branch: finishing up right after kill leaves an openconnect "still logging out" (measured: 1 second after stop
      # the process is still visible, exiting by itself only after about 2-3 seconds); a user restarting right away would fight with it.
      # In default mode the logout goes over eth0 while the policy routes are still in place, so wait for it to exit first, then clean the routes.
      local oc_pid=""
      [ -f "$PID_FILE" ] && oc_pid="$(cat "$PID_FILE" 2>/dev/null || echo "")"
      # Before signalling, confirm this pid really is openconnect: the pid file may be a stale record (e.g. the previous connection
      # was kill -9'd and could not unlink), and that pid may long since have been reused by the kernel for another process - killing and
      # waiting as-is would hurt it (_wait_pid_gone even escalates to SIGKILL at the end).
      if [ -n "$oc_pid" ] && [ "$(cat /proc/${oc_pid}/comm 2>/dev/null)" = "openconnect" ]; then
        kill "$oc_pid" 2>/dev/null || true
        _wait_pid_gone "$oc_pid"
      fi
      hostnet_recover   # default route first, then the SSH protection rules, so the connection never drops in between
      [ "$MODE" = "default" ] && cleanup_ssh_protect_routes
      ;;
    *)
      log_warn "State file missing or mode unknown, performing generic cleanup..."
      # When netns mode fails "before writing state" it lands exactly here (no MODE in state): likewise wait for
      # openconnect to exit before tearing down netns/veth, otherwise it gets stuck logging out (see _wait_pid_gone).
      local oc_pid=""; [ -f "$PID_FILE" ] && oc_pid="$(cat "$PID_FILE" 2>/dev/null || echo "")"
      if [ -n "$oc_pid" ] && [ "$(cat /proc/${oc_pid}/comm 2>/dev/null)" = "openconnect" ]; then
        kill "$oc_pid" 2>/dev/null || true
        _wait_pid_gone "$oc_pid"
      fi
      [ -f "$GOST_PID_FILE" ] && kill "$(cat "$GOST_PID_FILE")" 2>/dev/null || true
      [ -f "$FB_GOST_PID_FILE" ] && kill "$(cat "$FB_GOST_PID_FILE")" 2>/dev/null || true
      _fwd_teardown ""
      hostnet_recover
      cleanup_ssh_protect_routes
      cleanup_netns
      ;;
  esac
  hostnet_recover
  
  # SYSCTL_STATE_FILE is not removed unconditionally here: it is the only basis for "restoring the forwarding switches", and is only
  # removed by cleanup_netns after restoring. Otherwise, with a cross-mode sequence like "netns session kill -9'd -> user switches to default
  # mode -> this stop takes the default branch (no cleanup_netns call)", the record would be deleted
  # while ip_forward is already 1, leaving no basis for restoring it.
  rm -f "$PID_FILE" "$STATE_FILE" "$GOST_PID_FILE" "$SOCAT_PID_FILE" "$SOCAT_PID_FILE_V6" "$FB_GOST_PID_FILE" "$FB_STATE_FILE" "$FB_YAML" "$MAIN_YAML"; log "All temporary files cleaned up, operation complete."
}

# ============================================================================
#  systemd management
# ----------------------------------------------------------------------------
#  ocm.service       -> `ocm _supervise`: build netns/routes -> run openconnect in the foreground -> reconnect by exit reason.
#                      KillMode=mixed: on stop only the supervisor gets SIGTERM; it lets openconnect
#                      log out first, then tears down the proxy and netns (in reverse order openconnect would hang on logout).
#  ocm-watch.service -> `ocm _watch`: read-only diagnostic sampling + requests a soft reconnect when [process alive but not working].
#  The VPN processes belong to systemd, not the login session: closing SSH does not take gost/socat/openconnect down with it.
# ============================================================================
svc_active() { systemctl is-active --quiet "$SVC_MAIN" 2>/dev/null; }
# Running, or crashed and waiting for systemd to bring it back (during RestartSec it does not count as active). Stop must check this, or the VPN comes back after "stopped"
svc_busy() { svc_active && return 0; case "$(systemctl is-active "$SVC_MAIN" 2>/dev/null)" in activating|deactivating|reloading) return 0 ;; esac; return 1; }
set_phase() { mkdir -p "$RUN_DIR"; printf '%s %s%s\n' "$1" "$(now_s)" "${2:+ $2}" > "$PHASE_FILE.tmp" && mv -f "$PHASE_FILE.tmp" "$PHASE_FILE"; }
get_phase() { awk '{print $1; exit}' "$PHASE_FILE" 2>/dev/null || true; }
get_phase_since() { awk '{print $2; exit}' "$PHASE_FILE" 2>/dev/null || true; }

_unit_main() { cat <<EOF
[Unit]
Description=OpenConnect Master (ocm) VPN supervisor
After=network-online.target
Wants=network-online.target
StartLimitIntervalSec=600
StartLimitBurst=5

[Service]
Type=simple
ExecStart=${SCRIPT_PATH} _supervise
KillMode=mixed
TimeoutStopSec=45
Restart=on-failure
RestartSec=10
RestartPreventExitStatus=3
ExecStopPost=${SCRIPT_PATH} _recover_net

[Install]
WantedBy=multi-user.target
EOF
}
_unit_watch() { cat <<EOF
[Unit]
Description=OpenConnect Master (ocm) diagnostic logger
After=network-online.target

[Service]
Type=simple
ExecStart=${SCRIPT_PATH} _watch
Restart=always
RestartSec=5
Nice=10
IOSchedulingClass=idle
MemoryMax=96M
TimeoutStopSec=10

[Install]
WantedBy=multi-user.target
EOF
}

install_units() {
  case "$SCRIPT_PATH" in /tmp/*|/var/tmp/*) log_err "The script is in a temporary directory ($SCRIPT_PATH); move it to a fixed location (e.g. /root/oc_master.sh) before using systemd management."; return 1;; esac
  command -v systemctl >/dev/null 2>&1 || { log_err "This system has no systemd; the v8 managed mode is unavailable."; return 1; }
  local changed=0 u content
  for u in main watch; do
    local path="$UNIT_DIR/$SVC_MAIN"; [ $u = watch ] && path="$UNIT_DIR/$SVC_WATCH"
    content="$(_unit_$u)"
    if [ "$(cat "$path" 2>/dev/null)" != "$content" ]; then printf '%s\n' "$content" > "$path"; changed=1; fi
  done
  [ $changed = 1 ] && systemctl daemon-reload
  # After an upgrade the running watch service still executes the old code: restart it if the version differs. ocm.service (the VPN connection) is left alone
  if [ "${CFG[WATCH]:-on}" = on ] && systemctl is-active --quiet "$SVC_WATCH" 2>/dev/null && [ "$(cat "$WATCH_VER_FILE" 2>/dev/null)" != "$VERSION" ]; then systemctl restart "$SVC_WATCH" >/dev/null 2>&1 || true; fi
  apply_service_prefs
  return 0
}
uninstall_units() {
  systemctl disable --now "$SVC_WATCH" >/dev/null 2>&1 || true
  systemctl stop "$SVC_MAIN" >/dev/null 2>&1 || true
  systemctl disable "$SVC_MAIN" >/dev/null 2>&1 || true
  rm -f "$UNIT_DIR/$SVC_MAIN" "$UNIT_DIR/$SVC_WATCH"
  systemctl daemon-reload 2>/dev/null || true
}
# Sync the diagnostic service and boot autostart with the settings (acts only when the state differs)
apply_service_prefs() {
  [ -f "$UNIT_DIR/$SVC_WATCH" ] || return 0
  if [ "${CFG[WATCH]:-on}" = on ]; then
    systemctl is-enabled --quiet "$SVC_WATCH" 2>/dev/null || systemctl enable "$SVC_WATCH" >/dev/null 2>&1 || true
    systemctl is-active --quiet "$SVC_WATCH" 2>/dev/null || systemctl start "$SVC_WATCH" >/dev/null 2>&1 || true
  else
    systemctl disable --now "$SVC_WATCH" >/dev/null 2>&1 || true
  fi
  if [ "${CFG[AUTOSTART]:-off}" = on ]; then
    systemctl is-enabled --quiet "$SVC_MAIN" 2>/dev/null || systemctl enable "$SVC_MAIN" >/dev/null 2>&1 || true
  else
    systemctl is-enabled --quiet "$SVC_MAIN" 2>/dev/null && systemctl disable "$SVC_MAIN" >/dev/null 2>&1 || true
  fi
  return 0
}

# ============================================================================
#  supervisor (run by systemd as `ocm _supervise`; do not call manually)
# ============================================================================
SUP_STOP=0; OC_PID=""; GOST_PID=""; SESSION_N=0; EVER_UP=0; OC_START=0; UP_AT=0; PAUSED_REASON=""
GW_NAME=""; GW_IP=""; LAUNCH_LOG=""
declare -A LIVE=(); LIVE_AT=""
OC_ARGS=(); OC_PREFIX=()
OC_KEY_RE='dead peer|DPD|reconnect|terminat|closed|fail|error|expired|exiting|cancel|establish|unexpected|time ?out|rekey|lost|disconnect|logout|refused|unauthor|denied|ESP|DTLS|keepalive|idle|session|killed|signal|Configured as'

sup_log() {
  local t; printf -v t '%(%F %T)T' -1
  printf '[%s] %s\n' "$t" "$*"
  [ -n "$LAUNCH_LOG" ] && printf '[%s] %s\n' "$t" "$*" >> "$LAUNCH_LOG" 2>/dev/null
  return 0
}
# Supervisor settings take effect live: re-read from the settings file every round, without touching this connection's parameters
live_reload() {
  local k; local -A bak=(); LIVE_AT=$(cfg_stamp)
  for k in "${!CFG[@]}"; do bak[$k]=${CFG[$k]}; done
  settings_load
  for k in AUTO_RECONNECT BACKOFF MAX_PER_HOUR AUTH_FAIL_PAUSE SESSION_RESTART EGRESS_CHECK; do LIVE[$k]=${CFG[$k]}; done
  for k in "${!bak[@]}"; do CFG[$k]=${bak[$k]}; done
}
# Version of the settings file: it changes on every save (a save writes a temporary file and swaps it in)
cfg_stamp() { stat -c '%i %Y' "$SETTINGS_FILE" 2>/dev/null; }
sup_proto() { echo "${VPN_ACC_PROTO:-${CFG[PROTOCOL]}}"; }

sup_build_oc() {
  OC_ARGS=(openconnect "$VPN_HOST" "--protocol=$(sup_proto)" "--user=$VPN_USER" --passwd-on-stdin --non-inter)
  [ -n "${VPN_GROUP:-}" ] && OC_ARGS+=("--authgroup=$VPN_GROUP")
  [ "${CFG[DATA_CHANNEL]}" = tls ] && OC_ARGS+=(--no-dtls)
  [[ "${CFG[RECONNECT_TIMEOUT]}" =~ ^[0-9]+$ ]] && OC_ARGS+=("--reconnect-timeout=${CFG[RECONNECT_TIMEOUT]}")
  [ "${CFG[MTU]}" != auto ] && OC_ARGS+=("--mtu=${CFG[MTU]}")
  [ "${CFG[MODE]}" = ocproxy ] && OC_ARGS+=(--script-tun --script "ocproxy -k 30 -D ${CFG[SOCKS_PORT]}")
  # Default global mode uses a fixed interface name: the host may already have another tun0 (overlay network/other VPN), so "any tun" cannot be relied on
  [ "${CFG[MODE]}" = default ] && OC_ARGS+=("--interface=$OC_TUN_DEFAULT")
  [ "${CFG[MODE]}" = netns ] && [[ "${CFG[KILL_SWITCH]}" =~ ^(on|proxy)$ ]] && [ -n "$GW_IP" ] && OC_ARGS+=("--resolve=${GW_NAME}:${GW_IP}")
  if [ -n "${CFG[OC_EXTRA]}" ]; then local -a _x; read -r -a _x <<<"${CFG[OC_EXTRA]}"; OC_ARGS+=("${_x[@]}"); fi
  OC_PREFIX=(); [ "${CFG[MODE]}" = netns ] && OC_PREFIX=("$IP_CMD" netns exec "$NETNS_NAME")
  return 0
}

# openconnect output -> openconnect.log (timestamped), the current session file, journald; key lines go to events.log
oc_log_pipe() { # $1=session number $2=whether to write to the launch log
  local line t e
  while IFS= read -r line; do
    line=$(printf '%s' "$line" | redact)
    printf -v t '%(%Y-%m-%dT%H:%M:%S%z)T' -1; printf -v e '%(%s)T' -1
    printf '%s openconnect[s%s] %s\n' "$t" "$1" "$line" >> "$OCLOG" 2>/dev/null
    printf '%s\n' "$line" >> "$SESSION_LOG" 2>/dev/null
    printf 'openconnect: %s\n' "$line"
    [ "$2" = 1 ] && [ -n "$LAUNCH_LOG" ] && printf '    %s\n' "$line" >> "$LAUNCH_LOG" 2>/dev/null
    [[ "$line" =~ $OC_KEY_RE ]] && printf '%s e=%s OC s=%s msg=%s\n' "$t" "$e" "$1" "$line" >> "$EVENTS" 2>/dev/null
  done
  return 0
}

sup_launch_oc() {
  SESSION_N=$((SESSION_N+1)); : > "$SESSION_LOG"
  local first=0; [ "$EVER_UP" = 0 ] && first=1
  # The password is handed to openconnect only via stdin; $! is the last process of the pipeline (openconnect itself; ip netns exec execs into it)
  printf '%s\n' "$VPN_PASS" | "${OC_PREFIX[@]}" "${OC_ARGS[@]}" > >(oc_log_pipe "$SESSION_N" "$first") 2>&1 &
  OC_PID=$!; OC_START=$(now_s)
  echo "$OC_PID" > "$PID_FILE"
}

# Is the tunnel ready? netns: interface UP and the default route through it; a VPN that only pushes some networks has no default route,
# so any other route through the tunnel counts too, but only if seen twice in a row (vpnc-script adds routes one by one; do not decide halfway)
TUN_PART=0
sup_tunnel_up() {
  case "${CFG[MODE]}" in
    netns)   "$IP_CMD" -n "$NETNS_NAME" link show 2>/dev/null | _gq 'tun.*UP' || { TUN_PART=0; return 1; }
             _tun_default netns && return 0
             if _tun_any; then TUN_PART=$((TUN_PART+1)); else TUN_PART=0; fi; [ "$TUN_PART" -ge 2 ] ;;
    default) "$IP_CMD" link show dev "$OC_TUN_DEFAULT" 2>/dev/null | _gq 'UP' ;;
    ocproxy) ss -Hlnt "sport = :${CFG[SOCKS_PORT]}" 2>/dev/null | _gq . ;;
  esac
}

sup_write_state() {
  local vps; vps=$(grep -E '^VPS[46]=' "$STATE_FILE" 2>/dev/null || true)
  {
    [ -n "$vps" ] && printf '%s\n' "$vps"
    echo "MODE=${CFG[MODE]}"; echo "ACCOUNT_INDEX=$(( CFG[ACCOUNT] - 1 ))"; echo "VPN_PROTOCOL=$(sup_proto)"
    if [ "${CFG[MODE]}" != default ]; then
      echo "SOCKS_PORT=${CFG[SOCKS_PORT]}"
      if [ "${CFG[MODE]}" = netns ]; then echo "LISTEN_ADDR=${CFG[LISTEN]}"; [ -z "${_FWD_DESC:-}" ] || echo "LISTEN_UP=${_FWD_UP}"; else echo "LISTEN_ADDR=127.0.0.1"; fi
    fi
    if [ "${CFG[MODE]}" = netns ]; then
      echo "GOST_PID=${GOST_PID:-}"; echo "FORWARDER=${_FWD_DESC:-}"; [ "${GOST_HTTP:-0}" != 1 ] || echo "PROXY_HTTP=1"
      [ -n "${CFG[SOCKS_USER]}" ] && printf 'SOCKS_USER=%q\nSOCKS_PASS=%q\n' "${CFG[SOCKS_USER]}" "${CFG[SOCKS_PASS]}"
      local k; for k in "${!RULE_@}"; do printf "%s='%s'\n" "$k" "${!k}"; done
    fi
    echo "KILL_SWITCH=${CFG[KILL_SWITCH]}"
  } > "$STATE_FILE.tmp"
  chmod 600 "$STATE_FILE.tmp"; mv -f "$STATE_FILE.tmp" "$STATE_FILE"
}

# SOCKS5 inside netns (gost) + host forwarding: started once the tunnel first comes up, then left untouched during reconnects
sup_start_proxy() {
  local port="${CFG[SOCKS_PORT]}" _r
  local -a garg=(-C "$MAIN_YAML"); GOST_HTTP=0
  if _gost_v3; then GOST_HTTP=1; _main_gen_yaml "${VETH_NS_IP}:${port}" "$MAIN_YAML" || { sup_log "Cannot write the gost config: $MAIN_YAML"; return 1; }
  elif [ -n "${CFG[SOCKS_USER]}" ]; then
    garg=("-L=socks5://$(_pct_enc "${CFG[SOCKS_USER]}"):$(_pct_enc "${CFG[SOCKS_PASS]}")@${VETH_NS_IP}:${port}")
    [ -n "${GOST_OLD_NOTED:-}" ] || sup_log "This gost is an old version: the SOCKS password will show up in the process arguments. Upgrading to v3 is recommended."; GOST_OLD_NOTED=1
  else garg=("-L=socks5://${VETH_NS_IP}:${port}"); fi
  # Listen on the veth address only: host forwarding (socat / iptables) connects here. Without an address gost also
  # listens on tun0, whose address is the public one assigned by the VPN, so outsiders could reach it through the VPN gateway as an open proxy (seen up to v8.1.0).
  "$IP_CMD" netns exec "$NETNS_NAME" gost "${garg[@]}" >/dev/null 2>&1 &
  # Belt and braces: also drop this port when it arrives on the tunnel interface (IPv4/IPv6); the rule goes away with the netns
  for _r in iptables ip6tables; do "$IP_CMD" netns exec "$NETNS_NAME" "$_r" -w -C INPUT -i tun+ -p tcp --dport "$port" -j DROP 2>/dev/null || "$IP_CMD" netns exec "$NETNS_NAME" "$_r" -w -I INPUT 1 -i tun+ -p tcp --dport "$port" -j DROP 2>/dev/null || true; done
  GOST_PID=$!; echo "$GOST_PID" > "$GOST_PID_FILE"
  sleep 1; rm -f "$MAIN_YAML"; kill -0 "$GOST_PID" 2>/dev/null || { sup_log "gost failed to start in netns"; return 1; }
  if [ -z "${_FWD_DESC:-}" ]; then
    sup_fwd_sync || { sup_log "Port forwarding (${CFG[FORWARDER]}) setup failed"; return 1; }
  fi
  sup_write_state
  sup_log "$([ $GOST_HTTP = 0 ] || echo "HTTP / ")SOCKS5 ready: ${_FWD_UP:-(no listen address exists yet)}:${port} (gost pid $GOST_PID, forwarder ${_FWD_DESC})"
  return 0
}
# Check the forwarding once: log what was added, dropped or found missing, then update the state file
sup_fwd_sync() {
  local old=",${_FWD_UP:-}," was="${_FWD_DESC:-}" rc=0 a l; local -a as=()
  [ -n "$was" ] || _fwd_purge
  _fwd_sync "${CFG[FORWARDER]}" "${CFG[SOCKS_PORT]}" "${CFG[LISTEN]}" || rc=1
  _FWD_AT=$(now_s)
  if [ -z "$was" ] && [ $rc = 1 ]; then _fwd_teardown "${CFG[FORWARDER]}"; return 1; fi
  _FWD_DESC=${CFG[FORWARDER]}
  while IFS= read -r l; do [ -z "$l" ] || { ev "SUP $l"; sup_log "Part of the port forwarding was missing and has been restored ($l)"; }; done <<<"$_FWD_LOST"
  IFS=',' read -r -a as <<<"${CFG[LISTEN]}"
  for a in "${as[@]}"; do
    case "$old|,$_FWD_UP," in
      *",$a,"*"|"*",$a,"*) ;;
      *"|"*",$a,"*) [ -z "$was" ] || { ev "SUP listen-added addr=$a"; sup_log "Listen address $a added"; } ;;
      *) if [ -z "$was" ] || [[ "$old" == *",$a,"* ]]; then ev "SUP listen-missing addr=$a"; sup_log "Listen address $a is not listening yet; it is added once it appears"; fi ;;
    esac
  done
  sup_write_state
}
# Check every 30 seconds; if a socat process has exited, at once
sup_fwd_tick() {
  local p dead=0 _
  [ -n "${_FWD_DESC:-}" ] || return 0
  if [ $(( $(now_s) - _FWD_AT )) -lt 30 ]; then
    [ "$_FWD_DESC" = socat ] || return 0
    while read -r p _; do _is_socat "$p" || dead=1; done < <(cat "$SOCAT_PID_FILE" 2>/dev/null)
    [ $dead = 1 ] || return 0
  fi
  sup_fwd_sync; return 0
}
# Restart gost in place if it exits unexpectedly
sup_check_children() {
  [ "${CFG[MODE]}" = netns ] || return 0
  if [ -n "$GOST_PID" ] && ! kill -0 "$GOST_PID" 2>/dev/null; then
    ev "SUP child-died gost pid=$GOST_PID → restart"; sup_log "gost exited, restarting"; sup_start_proxy || true
  fi
  sup_fwd_tick
  [ "${CFG[DNS_FAST]}" = on ] && dns_fast_apply
  return 0
}

# DNS fast retry (netns only): vpnc-script rewrites resolv.conf on every connect, so add the line again after each connect
dns_fast_apply() {
  local f="/etc/netns/${NETNS_NAME}/resolv.conf"
  [ -f "$f" ] && grep -q 'VPNC_GENERATED' "$f" 2>/dev/null || return 0
  grep -q '^options .*timeout:1' "$f" 2>/dev/null || { printf 'options timeout:1 attempts:3 rotate\n' >> "$f"; ev "SUP dns-fast applied"; }
  return 0
}

# Before each reconnect, check whether the gateway name moved to another address (only needed with the kill switch on, where the address is fixed in the firewall exception and in --resolve).
# If the old address is still among the results, or nothing resolves right now, keep it. The new address is allowed before the old exception is removed, so there is no gap
gw_refresh() {
  [ "${CFG[MODE]}" = netns ] && [[ "${CFG[KILL_SWITCH]}" =~ ^(on|proxy)$ ]] && [ -n "$GW_IP" ] || return 0
  local all new; local -a NSX=("$IP_CMD" netns exec "$NETNS_NAME")
  all=$(timeout 5 getent ahostsv4 "$GW_NAME" 2>/dev/null | awk '{print $1}')
  [ -n "$all" ] || return 0
  grep -qxF "$GW_IP" <<<"$all" && return 0
  new=${all%%$'\n'*}
  "${NSX[@]}" iptables -w -I OUTPUT 1 -d "$new" -j ACCEPT || { ev "SUP gateway-moved rule-failed to=$new"; return 0; }
  "${NSX[@]}" iptables -w -D OUTPUT -d "$GW_IP" -j ACCEPT 2>/dev/null
  ev "SUP gateway-moved host=$GW_NAME from=$GW_IP to=$new"; sup_log "Gateway $GW_NAME has a new address: $GW_IP → $new"
  GW_IP=$new; sup_build_oc
}

# Kill switch (netns only): inside netns only the tunnel is allowed; the VPN gateway itself and veth replies are exceptions
ks_apply() {
  local NSX=("$IP_CMD" netns exec "$NETNS_NAME")
  [ -n "$GW_IP" ] || GW_IP=$(getent ahostsv4 "$GW_NAME" 2>/dev/null | awk 'NR==1{print $1}')
  [ -n "$GW_IP" ] || { sup_log "Kill switch: cannot resolve gateway $GW_NAME"; return 1; }
  "${NSX[@]}" iptables -w -A OUTPUT -o lo -j ACCEPT &&
  "${NSX[@]}" iptables -w -A OUTPUT -o tun+ -j ACCEPT &&
  "${NSX[@]}" iptables -w -A OUTPUT -o "$VETH_NS" -d "$VETH_SUBNET" -j ACCEPT &&
  "${NSX[@]}" iptables -w -A OUTPUT -d "$GW_IP" -j ACCEPT &&
  "${NSX[@]}" iptables -w -A OUTPUT -j REJECT || { sup_log "Kill switch: failed to write iptables rules inside netns"; return 1; }
  if command -v ip6tables >/dev/null 2>&1; then
    "${NSX[@]}" ip6tables -w -A OUTPUT -o lo -j ACCEPT 2>/dev/null
    "${NSX[@]}" ip6tables -w -A OUTPUT -o tun+ -j ACCEPT 2>/dev/null
    "${NSX[@]}" ip6tables -w -A OUTPUT -j REJECT 2>/dev/null
  fi
  sup_log "Kill switch enabled (gateway $GW_NAME → $GW_IP)"
  return 0
}

# ---------------------------------------------------------------------------
#  Fallback proxy (KILL_SWITCH=proxy, netns only)
#  A second gost inside netns (listens only on the veth address; its chain points to the selected proxy). While the VPN is down, a REDIRECT is added to
#  the netns nat PREROUTING that sends new connections forwarded in from the host to it; once the VPN recovers the rule is removed. conntrack keeps established
#  connections on their original path, so connections made during fallback survive the switch back - for that the proxy IP gets a /32 route via veth (once the tunnel
#  recovers the default route goes via tun; without it those connections would be diverted into the tunnel). The kill-switch firewall stays in effect and only additionally allows the selected proxy's
#  IP:port; if no proxy is reachable, connections fail outright and never use the VPS egress.
#  Note: connection tracking in a netns is enabled on demand - if the REDIRECT is the only rule that depends on conntrack, deleting it makes the kernel
#  remove that netns's conntrack hooks, and connections established during fallback are reset right away (verified: deleting only the REDIRECT stopped a download).
#  So fb_prepare first adds a permanent conntrack rule that semantically changes nothing, to "pin" it.
# ---------------------------------------------------------------------------
FB_MODE=0; FB_ACTIVE=0; FB_KEY=""; FB_NAME=""; FB_ADDR=""; FB_SINCE=0; FB_NEXT=0; FB_FAIL_NOTED=0; FB_GOST_PID=""
FB_C_NAME=""; FB_C_HOST=""; FB_C_IP=""; FB_C_PORT=""; FB_C_URL=""
fb_inner_port() { if [ "${CFG[SOCKS_PORT]}" = 10800 ]; then echo 10801; else echo 10800; fi; }
fb_prepare() {
  # INPUT already defaults to ACCEPT; this rule only exists to keep conntrack enabled in the netns at all times (see the comment above)
  "$IP_CMD" netns exec "$NETNS_NAME" iptables -w -A INPUT -m conntrack --ctstate ESTABLISHED,RELATED -j ACCEPT 2>/dev/null \
    || sup_log "Fallback proxy: failed to write the permanent conntrack rule; connections made during fallback may drop when the VPN recovers"
  return 0
}
_fb_redirect() { # add|del
  local -a NSX=("$IP_CMD" netns exec "$NETNS_NAME")
  local -a r=(PREROUTING -i "$VETH_NS" -p tcp --dport "${CFG[SOCKS_PORT]}" -j REDIRECT --to-ports "$(fb_inner_port)")
  if [ "$1" = add ]; then
    "${NSX[@]}" iptables -w -t nat -C "${r[@]}" 2>/dev/null || "${NSX[@]}" iptables -w -t nat -A "${r[@]}"
  else
    while "${NSX[@]}" iptables -w -t nat -D "${r[@]}" 2>/dev/null; do :; done
    return 0
  fi
}
_fb_stop_gost() {
  local p="${FB_GOST_PID:-}"; [ -n "$p" ] || p=$(cat "$FB_GOST_PID_FILE" 2>/dev/null || true)
  [[ "$p" =~ ^[0-9]+$ ]] && kill "$p" 2>/dev/null
  FB_GOST_PID=""; FB_KEY=""; rm -f "$FB_GOST_PID_FILE" "$FB_YAML"
  return 0
}
# Run in the background in its own process group and wait. If a stop signal arrives meanwhile, kill the whole group so ocm stop does not have to wait
sup_run() {
  local p rc; set -m; "$@" </dev/null & p=$!; set +m
  wait "$p" 2>/dev/null; rc=$?
  if [ "$SUP_STOP" = 1 ]; then kill -KILL -- "-$p" 2>/dev/null; wait "$p" 2>/dev/null; return 143; fi
  return $rc
}
# Pick the first reachable one from FB_LINES and print "line-index IP"
_fb_pick() {
  local want="${CFG[FALLBACK_PROXY]:-auto}" i ip
  for i in "${!FB_LINES[@]}"; do
    proxy_parse "${FB_LINES[$i]}" || continue
    [ "$want" = auto ] || [ "$P_NAME" = "$want" ] || continue
    ip=$(_proxy_ip "$P_HOST" ns) || continue
    _tcp_probe "$ip" "$P_PORT" || continue
    echo "$i $ip"; return 0
  done
  return 1
}
# Pick a proxy per the settings: auto = the first one in file order that accepts a TCP connection; fixed name = only that one. Result goes into FB_C_*
fb_select() {
  local f="$RUN_DIR/fallback-pick" i="" ip=""; local -a FB_LINES=()
  FB_C_NAME=""; FB_C_HOST=""; FB_C_IP=""; FB_C_PORT=""; FB_C_URL=""
  mapfile -t FB_LINES < <(_proxies_lines)
  if sup_run _fb_pick > "$f"; then read -r i ip < "$f"; fi
  rm -f "$f"; [ -n "$i" ] && proxy_parse "${FB_LINES[$i]}" || return 1
  FB_C_NAME=$P_NAME; FB_C_HOST=$P_HOST; FB_C_IP=$ip; FB_C_PORT=$P_PORT; FB_C_URL=$P_URL
}
_fb_disengage() { # why it ends
  _fb_redirect del
  if [ "$FB_ACTIVE" = 1 ]; then
    local d=$(( $(now_s) - FB_SINCE ))
    ev "SUP fallback off reason=$FB_WHY cause=$1 proxy=${FB_NAME// /_} dur=$d dur_h=$(fmt_dur $d)"
    sup_log "Fallback proxy disengaged (${1}, used for $(fmt_dur $d))"
  fi
  FB_ACTIVE=0; FB_NAME=""; FB_ADDR=""; rm -f "$FB_STATE_FILE"
  return 0
}
# Line 1: start time, IP:port, display name. Line 2: reason, egress = logged in without internet access, down = VPN down. Line 3, confirm: the VPN is back, switching back once it proves stable
fb_state_write() {
  ( umask 077; { printf '%s %s %s\n%s\n' "$FB_SINCE" "$FB_ADDR" "$FB_NAME" "$FB_WHY"; [ "$FB_OK" = 0 ] || echo confirm; } > "$FB_STATE_FILE.tmp" ) && mv -f "$FB_STATE_FILE.tmp" "$FB_STATE_FILE"
}
# An empty PID means not running: kill -0 0 checks our own process group and always succeeds
_fb_gost_up() { [ -n "$FB_GOST_PID" ] && kill -0 "$FB_GOST_PID" 2>/dev/null; }
# Could not engage: remove the redirect and the state file, so the public port is back on the main proxy (blocked by the kill switch while the VPN fails); the next round tries again. $1=event name
_fb_failed() { ev "SUP fallback $1 proxy=${FB_C_NAME// /_}"; _fb_disengage "$1"; return 1; }
fb_engage() {
  local -a NSX=("$IP_CMD" netns exec "$NETNS_NAME")
  local key was=$FB_ACTIVE old=$FB_NAME
  if ! fb_select; then
    [ "$SUP_STOP" = 0 ] || return 1
    if [ "$FB_FAIL_NOTED" = 0 ]; then
      ev "SUP fallback unavailable want=${CFG[FALLBACK_PROXY]:-auto} reason=$(fb_reason)"
      sup_log "No fallback proxy is reachable: the proxy is unavailable until the VPN recovers (it will not switch to the VPS egress)"; FB_FAIL_NOTED=1
    fi
    [ "$FB_ACTIVE" = 1 ] && _fb_disengage proxy-unreachable
    return 1
  fi
  FB_FAIL_NOTED=0
  key=$(printf '%s|%s|%s' "$FB_C_URL" "$FB_C_IP" "$(fb_inner_port)" | sha256sum | cut -c1-16)
  if [ "$key" != "$FB_KEY" ] || ! _fb_gost_up; then
    _fb_stop_gost
    _proxy_gen_yaml "$FB_C_URL" "$FB_C_HOST" "$FB_C_IP" "$FB_C_PORT" "${VETH_NS_IP}:$(fb_inner_port)" 1 "$FB_YAML" \
      || { sup_log "Fallback proxy [${FB_C_NAME}]: gost failed to generate the config"; _fb_failed config-failed; return 1; }
    "${NSX[@]}" gost -C "$FB_YAML" >/dev/null 2>&1 &
    FB_GOST_PID=$!; echo "$FB_GOST_PID" > "$FB_GOST_PID_FILE"
    sleep 1 & wait $! 2>/dev/null; rm -f "$FB_YAML"
    _fb_gost_up || { FB_GOST_PID=""; FB_KEY=""; _fb_failed gost-failed; return 1; }
    FB_KEY=$key
  fi
  [ "$FB_C_IP" = "$VETH_HOST_IP" ] || "$IP_CMD" -n "$NETNS_NAME" route replace "${FB_C_IP}/32" via "$VETH_HOST_IP" dev "$VETH_NS" 2>/dev/null
  "${NSX[@]}" iptables -w -C OUTPUT -d "$FB_C_IP" -p tcp --dport "$FB_C_PORT" -j ACCEPT 2>/dev/null \
    || "${NSX[@]}" iptables -w -I OUTPUT 1 -d "$FB_C_IP" -p tcp --dport "$FB_C_PORT" -j ACCEPT
  if [ $was = 0 ]; then FB_SINCE=$(now_s); FB_OK=0; FB_FAILS=0; FB_WHY=$(fb_reason); fi
  FB_NAME=$FB_C_NAME; FB_ADDR="${FB_C_IP}:${FB_C_PORT}"
  fb_state_write   # write first, then redirect: no file guarantees that the public port is not redirected yet
  _fb_redirect add || { FB_NAME=$old; _fb_failed redirect-failed; return 1; }
  if [ $was = 0 ] || [ "$old" != "$FB_NAME" ]; then
    ev "SUP fallback on proxy=${FB_NAME// /_} addr=$FB_ADDR reason=$FB_WHY"
    if [ "$FB_WHY" = egress ]; then sup_log "The VPN has no internet access: new connections now go through fallback proxy [${FB_NAME}] ($FB_ADDR)"
    else sup_log "VPN unavailable: new connections now go through fallback proxy [${FB_NAME}] ($FB_ADDR)"; fi
  fi
  FB_ACTIVE=1
  return 0
}
# While the VPN is down, check every 10 seconds: if not falling back yet, try to; if the proxy in use went down, reselect
fb_tick() {
  [ "$FB_MODE" = 1 ] && [ "$EVER_UP" = 1 ] || return 0
  if [ "$FB_ACTIVE" = 1 ] && [ "$FB_WHY" != egress ] && [ -e "$EGRESS_BAD" ]; then fb_to_egress; fi
  local now; now=$(now_s); [ "$now" -ge "$FB_NEXT" ] || return 0
  FB_NEXT=$((now + 10))
  if [ "$FB_ACTIVE" = 1 ] && _fb_gost_up && sup_run _tcp_probe "${FB_ADDR%:*}" "${FB_ADDR##*:}"; then return 0; fi
  [ "$SUP_STOP" = 0 ] || return 0
  [ "$FB_ACTIVE" = 1 ] && ev "SUP fallback check-failed proxy=${FB_NAME// /_} reason=$FB_WHY → reselect"
  fb_engage || true
  return 0
}

# The fallback proxy also needs care while logged in. There are two reasons for it:
#   down    the VPN dropped. After login, test the VPN itself every 5 seconds: 1 success switches back; 3 failures in a row mean it logs in without internet access, so treat it as egress
#   egress  no internet access ($EGRESS_BAD exists). Test every 30 seconds and switch back only after 2 successes in a row: this often comes and goes
# When the egress check does not look at the internet (extra URL only, some subnets only, off) this cannot be judged, so switch back whenever logged in.
# Only this code decides to switch back; it removes $EGRESS_BAD once the recovery is confirmed
FB_WHY=""; FB_OK=0; FB_FAILS=0; FB_PROBE=""; FB_PROBE_AT=0; FB_DEF=0
fb_reason() { if [ -e "$EGRESS_BAD" ]; then echo egress; else echo down; fi; }
fb_to_egress() {
  ev "SUP fallback reason-changed proxy=${FB_NAME// /_} from=$FB_WHY reason=egress"
  FB_WHY=egress; FB_OK=0; _fb_probe_kill; FB_PROBE_AT=$(( $(now_s) + 30 )); fb_state_write
}
_fb_probe_start() { set -m; vprobe public "${CFG[SOCKS_PORT]}" "${CFG[SOCKS_USER]}" "${CFG[SOCKS_PASS]}" 5 </dev/null >/dev/null 2>&1 & FB_PROBE=$!; set +m; }
_fb_probe_kill() { [ -n "$FB_PROBE" ] || return 0; kill -KILL -- "-$FB_PROBE" 2>/dev/null; wait "$FB_PROBE" 2>/dev/null; FB_PROBE=""; }
# Does the egress check look at the internet right now? Uses the live setting; whether the default route uses the tunnel was noted at login, because routes vanish first during a logout and that is not a change of mode
_fb_public() { [ "$(CFG[EGRESS_CHECK]=${LIVE[EGRESS_CHECK]:-auto}; egress_kind netns "$FB_DEF")" = public ]; }
fb_probed() { # $1=0: it works
  if [ "$1" != 0 ]; then
    if [ "$FB_OK" != 0 ]; then FB_OK=0; [ "$FB_ACTIVE" = 0 ] || fb_state_write; fi
    [ "$FB_WHY" = down ] && [ "$FB_ACTIVE" = 1 ] && [ "$PLANNED_SENT" = 0 ] && [ ! -e "$RESTART_REQ" ] || return 0
    FB_FAILS=$((FB_FAILS+1)); [ $FB_FAILS -ge 3 ] || return 0
    egress_bad_write supervisor; fb_to_egress; return 0
  fi
  FB_OK=$((FB_OK+1)); FB_FAILS=0
  if [ -e "$EGRESS_BAD" ]; then
    if [ $FB_OK -lt 2 ]; then [ "$FB_ACTIVE" = 0 ] || fb_state_write; return 0; fi
    rm -f "$EGRESS_BAD"; ev "SUP egress-ok"
  fi
  _fb_disengage vpn-up
}
fb_up_tick() {
  [ "$FB_MODE" = 1 ] || return 0
  local now rc
  if [ "$FB_ACTIVE" = 0 ] && [ ! -e "$EGRESS_BAD" ]; then _fb_probe_kill; return 0; fi
  [ "$(cfg_stamp)" = "$LIVE_AT" ] || live_reload
  if ! _fb_public; then _fb_probe_kill; rm -f "$EGRESS_BAD"; _fb_disengage check-not-public; return 0; fi
  fb_tick; [ "$SUP_STOP" = 0 ] || return 0
  if [ -n "$FB_PROBE" ]; then
    kill -0 "$FB_PROBE" 2>/dev/null && return 0
    wait "$FB_PROBE" 2>/dev/null; rc=$?; FB_PROBE=""; fb_probed $rc
    [ "$FB_ACTIVE" = 1 ] || [ -e "$EGRESS_BAD" ] || return 0
  fi
  now=$(now_s); [ "$now" -ge "$FB_PROBE_AT" ] || return 0
  FB_PROBE_AT=$((now + 5)); [ ! -e "$EGRESS_BAD" ] || FB_PROBE_AT=$((now + 30))
  _fb_probe_start
}
# After login: start counting afresh and test at once; if the fault is still there (also after a supervisor crash and restart), engage at once
fb_on_up() { FB_DEF=0; if _tun_default netns; then FB_DEF=1; fi; FB_OK=0; FB_FAILS=0; FB_PROBE_AT=0; [ "$FB_ACTIVE" = 1 ] || FB_NEXT=0; fb_up_tick; }
fb_on_exit() { _fb_probe_kill; if [ "$FB_OK" != 0 ]; then FB_OK=0; [ "$FB_ACTIVE" = 0 ] || fb_state_write; fi; }

# Restore the network baseline before reconnecting. When openconnect is kill -9'd / crashes, the vpnc-script disconnect never runs:
# the netns default route still points at the vanished tun and resolv.conf still holds the VPN's DNS, so the next connection cannot even resolve the gateway name
# (measured: reconnect after kill -9 reports getaddrinfo failed). On a normal exit vpnc-script restores them itself; this is an idempotent backup.
sup_reset_net() {
  case "${CFG[MODE]}" in
    netns)
      "$IP_CMD" -n "$NETNS_NAME" route show default 2>/dev/null | _gq "via ${VETH_HOST_IP}" \
        || { "$IP_CMD" -n "$NETNS_NAME" route replace default via "$VETH_HOST_IP" dev "$VETH_NS" 2>/dev/null && ev "SUP net-reset netns default route"; }
      local rf="/etc/netns/${NETNS_NAME}/resolv.conf"
      if grep -q 'VPNC_GENERATED' "$rf" 2>/dev/null; then
        netns_write_resolv "$rf"
        ev "SUP net-reset netns resolv.conf"
      fi ;;
    default)
      hostnet_recover ;;
  esac
  return 0
}

# Decide why openconnect exited from the exit code and this run's output
# (openconnect source main.c: 2=cookie/auth rejected, 1=server terminated or network error, 0=received SIGTERM/SIGHUP)
sup_classify() {
  local rc="$1" up="$2" req=0
  [ -f "$RESTART_REQ" ] && { req=1; rm -f "$RESTART_REQ"; }
  # First check what openconnect itself said (server termination takes precedence over the soft reconnect flag, so a stale flag is not misread)
  if grep -qiE 'Server terminated connection|Session terminated by server|session expired|session timed out' "$SESSION_LOG" 2>/dev/null; then echo server-terminated; return; fi
  if [ -f "$PLANNED_REQ" ]; then rm -f "$PLANNED_REQ"; case "$rc" in 0|137|143) echo planned; return ;; esac; fi
  if [ $req = 1 ]; then echo watch-request; return; fi
  # Only a session that never came up can mean wrong credentials: having connected proves the password. A rejected cookie means the session expired, not a bad password
  if [ "$up" = 0 ] && grep -qiE 'login failed|authentication failed|invalid (user|pass|cred)|incorrect (user|pass)|password (has )?expired|account (is )?(locked|disabled)|failed to authenticate' "$SESSION_LOG" 2>/dev/null; then echo auth; return; fi
  if [ "$rc" = 2 ] || grep -qiE 'cookie (was rejected|is no longer valid|is not acceptable)' "$SESSION_LOG" 2>/dev/null; then echo session-expired; return; fi
  if grep -qiE 'frmConfirmation|already (logged|signed) in|maximum number of (open )?(sessions|users)|session limit' "$SESSION_LOG" 2>/dev/null; then echo session-confirm; return; fi
  if [ "$up" = 0 ] && [ "$(grep -c frmLogin "$SESSION_LOG" 2>/dev/null)" -ge 4 ]; then echo auth; return; fi
  echo network
}

# sleep that can be interrupted by SIGTERM
sup_sleep() { local end=$(( $(now_s) + $1 )); while [ "$(now_s)" -lt "$end" ] && [ "$SUP_STOP" = 0 ]; do fb_tick; sup_fwd_tick; sleep 1 & wait $! 2>/dev/null; done; }

# Wait for the network before starting: with no default route yet, or a gateway name that does not resolve (common right after boot), retry later instead of exiting as a configuration error.
# Nothing on the network has been touched yet, and this does not count towards reconnects per hour. Returns 1 if asked to stop while waiting
sup_wait_net() {
  local -a waits=(5 10 20 30 60); local i=0 d db=ahosts f="$RUN_DIR/gw-lookup"
  [ "${CFG[MODE]}" = netns ] && db=ahostsv4
  set_phase connecting
  while [ "$SUP_STOP" = 0 ]; do
    d=${waits[$i]}; [ $i -ge $(( ${#waits[@]} - 1 )) ] || i=$((i+1))
    if ! "$IP_CMD" -4 route show default 2>/dev/null | _gq .; then
      ev "SUP wait-net reason=no-default-route retry=${d}s"; sup_log "No default route yet, retrying in ${d} s."
    else
      timeout 8 getent "$db" "$GW_NAME" > "$f" 2>/dev/null & wait $! 2>/dev/null
      [ "$SUP_STOP" = 0 ] || break
      if [ -s "$f" ]; then
        [ "${CFG[MODE]}" = netns ] && GW_IP=$(awk 'NR==1{print $1}' "$f"); rm -f "$f"; return 0
      fi
      ev "SUP wait-net reason=gateway-unresolved host=$GW_NAME retry=${d}s"; sup_log "Gateway $GW_NAME does not resolve right now, retrying in ${d} s."
    fi
    sup_sleep "$d"
  done
  rm -f "$f"; return 1
}

# Planned restart: once the session (since openconnect started) reaches SESSION_RESTART, let it log out normally; the main loop reconnects right away.
# Settings are re-read every 30 seconds, so changes apply immediately; KILL if it is still running 20 seconds after TERM.
PLANNED_SENT=0; LR_AT=0
sup_planned_check() {
  local now lim; now=$(now_s)
  if [ $((now - LR_AT)) -ge 30 ]; then live_reload; LR_AT=$now; fi
  if [ "$PLANNED_SENT" -gt 0 ]; then
    if [ $((now - PLANNED_SENT)) -ge 20 ] && kill -0 "$OC_PID" 2>/dev/null; then
      ev "SUP planned-restart kill pid=$OC_PID (still running 20s after TERM)"; kill -KILL "$OC_PID" 2>/dev/null; PLANNED_SENT=$now
    fi
    return 0
  fi
  [ "${LIVE[AUTO_RECONNECT]:-on}" = on ] || return 0
  lim=$(_dur_to_s "${LIVE[SESSION_RESTART]:-off}" 2>/dev/null) || return 0
  [ "$lim" -ge "$SESSION_RESTART_MIN" ] && [ $((now - OC_START)) -ge "$lim" ] || return 0
  kill -0 "$OC_PID" 2>/dev/null || return 0
  PLANNED_SENT=$now; touch "$PLANNED_REQ"
  ev "SUP planned-restart session=$SESSION_N age=$((now - OC_START)) limit=$lim limit_h=$(fmt_dur "$lim") pid=$OC_PID"
  sup_log "Session reached $(fmt_dur "$lim") (planned restart); logging out and reconnecting right away"
  kill -TERM "$OC_PID" 2>/dev/null
  return 0
}

sup_on_up() {
  local first=0 took=$(( $(now_s) - OC_START )); [ "$EVER_UP" = 0 ] && first=1
  UP_AT=$(now_s)
  EVER_UP=1
  if [ "${CFG[MODE]}" = netns ]; then
    [ "${CFG[DNS_FAST]}" = on ] && dns_fast_apply
    if [ $first = 1 ] || ! kill -0 "${GOST_PID:-0}" 2>/dev/null; then
      sup_start_proxy || { ev "SUP proxy-failed"; SUP_STOP=1; PAUSED_REASON="failed:proxy"; return 1; }
    fi
  fi
  set_phase up
  ev "SUP up session=$SESSION_N took=${took}s pid=$OC_PID"
  sup_log "Tunnel is up (connection #$SESSION_N, took ${took}s)"
  if [ "$FB_MODE" = 1 ]; then fb_on_up; fi
  return 0
}

_supervise() {
  check_root
  set +e   # in the supervisor loop a single failed probe must not make the whole supervisor exit
  mkdir -p "$RUN_DIR" "$LOG_DIR" "$LAUNCH_DIR"; chmod 700 "$RUN_DIR" 2>/dev/null; chmod 750 "$LOG_DIR" 2>/dev/null
  settings_load; _load_kv_file "$RUN_PROFILE"
  LAUNCH_LOG=$(sed -n 's/^#LAUNCH_LOG=//p' "$RUN_PROFILE" 2>/dev/null | head -n1)
  [ -n "$LAUNCH_LOG" ] || LAUNCH_LOG="$LAUNCH_DIR/$(date +%Y%m%d-%H%M%S)-autostart.log"
  live_reload
  trap 'SUP_STOP=1' TERM INT HUP
  set_phase starting
  ev "SUP start v$VERSION mode=${CFG[MODE]} account=${CFG[ACCOUNT]} channel=${CFG[DATA_CHANNEL]} port=${CFG[SOCKS_PORT]} kill_switch=${CFG[KILL_SWITCH]}"

  # Clean up leftovers from the last abnormal exit (crash, kill -9, power loss) first, otherwise ports/netns conflict
  if [ -f "$STATE_FILE" ] || is_vpn_running || [ -e "/run/netns/$NETNS_NAME" ]; then
    sup_log "Found leftovers from the previous session, cleaning up first"; _teardown_session >/dev/null 2>&1
  fi
  hostnet_recover
  GOST_PID=""; _FWD_DESC=""; _FWD_UP=""   # cleanup sourced the old state; avoid reusing old values
  FB_MODE=0; FB_ACTIVE=0; FB_KEY=""; FB_GOST_PID=""; rm -f "$FB_STATE_FILE"
  if ! account_load "${CFG[ACCOUNT]}"; then set_phase failed:account; ev "SUP fail reason=account"; exit 3; fi
  GW_NAME=$(gw_host_of "${CFG[ACCOUNT]}")
  sup_log "Account: ${VPN_DESC} (protocol $(sup_proto))  Mode: ${CFG[MODE]}  Data channel: ${CFG[DATA_CHANNEL]}"
  if ! sup_wait_net; then rm -f "$EGRESS_BAD"; ev "SUP stop reason=requested sessions=0"; set_phase stopped; sup_log "Stopped (requested)"; exit 0; fi

  case "${CFG[MODE]}" in
    netns)
      CFG[LISTEN]=$(listen_norm "${CFG[LISTEN]}" 2>/dev/null) || { sup_log "The listen scope setting is invalid; set it again and start"; set_phase failed:proxy; ev "SUP fail reason=listen"; exit 3; }
      if [ "${CFG[IPV6_FORWARD]}" = on ]; then OCM_IPV6_FORWARD=1; else OCM_IPV6_FORWARD=0; fi
      setup_netns >/dev/null || { set_phase failed:netns; ev "SUP fail reason=netns"; _teardown_session >/dev/null 2>&1; exit 3; }
      sup_log "Netns ${NETNS_NAME} is ready"
      if [ "${CFG[KILL_SWITCH]}" = on ] || [ "${CFG[KILL_SWITCH]}" = proxy ]; then ks_apply || { set_phase failed:kill-switch; _teardown_session >/dev/null 2>&1; exit 3; }; fi
      [ "${CFG[KILL_SWITCH]}" = proxy ] && { FB_MODE=1; fb_prepare; } ;;
    default)
      setup_ssh_protect_routes >/dev/null || { set_phase failed:routes; ev "SUP fail reason=ssh-protect-routes"; _teardown_session >/dev/null 2>&1; exit 3; }
      sup_log "SSH protection routes configured" ;;
    ocproxy) : ;;
  esac
  _FWD_DESC=""; _FWD_UP=""
  sup_write_state
  sup_build_oc

  local nosave=0 fails=0 authfails=0 rc kind age delay idx up t0 interval lived paced=0
  local -a attempts=() B=()
  while [ "$SUP_STOP" = 0 ]; do
    live_reload
    read -r -a B <<<"${LIVE[BACKOFF]}"; [ ${#B[@]} -gt 0 ] || B=(30)
    if [ "$EVER_UP" = 1 ]; then set_phase reconnecting; else set_phase connecting; fi
    [ "${kind:-}" = planned ] || [ "$paced" = 1 ] || attempts+=("$(now_s)")
    [ "$SESSION_N" -gt 0 ] && { sup_reset_net; gw_refresh; }
    # Connect even if this fails: the SSH protection rules do not need the backup. Say so only once per run
    [ "${CFG[MODE]}" != default ] || hostnet_save || [ $nosave = 1 ] || { nosave=1; sup_log "Could not back up the current network settings. If the VPN exits abnormally, you may need to restore the default route and DNS by hand."; }
    sup_launch_oc
    sup_log "Starting openconnect (attempt #$SESSION_N, pid $OC_PID)"
    up=0; TUN_PART=0; t0=$(now_s); PLANNED_SENT=0; rm -f "$PLANNED_REQ"
    while kill -0 "$OC_PID" 2>/dev/null && [ "$SUP_STOP" = 0 ]; do
      if [ $up = 0 ]; then
        if sup_tunnel_up; then up=1; sup_on_up || break
        elif [ $(( $(now_s) - t0 )) -ge 75 ]; then sup_log "Tunnel not up within 75 seconds, ending this attempt"; kill -TERM "$OC_PID" 2>/dev/null; fi
        [ $up = 0 ] && { fb_tick; sup_fwd_tick; }
        interval=1
      else
        sup_check_children; sup_planned_check; fb_up_tick; interval=3
        if [ "$PLANNED_SENT" -gt 0 ] || [ -n "$FB_PROBE" ] || { [ "$FB_ACTIVE" = 1 ] && [ "$FB_WHY" = down ]; }; then interval=1; fi
      fi
      # a stop signal may have arrived during the steps above: do not sleep then, go and stop
      [ "$SUP_STOP" = 1 ] || { sleep "$interval" & wait $! 2>/dev/null; }
    done
    [ "$SUP_STOP" = 1 ] && break
    wait "$OC_PID" 2>/dev/null; rc=$?
    lived=0; [ "$up" = 1 ] && lived=$(( $(now_s) - UP_AT ))
    [ "$SUP_STOP" = 1 ] && break
    set_phase reconnecting   # reflect the disconnect immediately; do not keep showing up during the seconds spent classifying the cause
    rm -f "$PID_FILE"
    hostnet_recover          # Default mode: restore the network as soon as openconnect exits, without waiting for the next reconnect
    [ "$FB_MODE" = 1 ] && { fb_on_exit; FB_NEXT=0; fb_tick; }   # fall back immediately, without waiting for exit classification and backoff
    sleep 1   # let the log pipe finish writing openconnect's last lines before classifying the exit reason
    # Paced soft reconnects from the watch service (request file starts with "pace") already get further and further apart, so they do not count towards the hourly limit
    paced=0; [ "$(head -c 5 "$RESTART_REQ" 2>/dev/null)" = "pace " ] && paced=1
    age=$(( $(now_s) - OC_START )); kind=$(sup_classify "$rc" "$up")
    [ "$kind" = watch-request ] || paced=0
    ev "SUP exit session=$SESSION_N rc=$rc kind=$kind session_age=$age session_age_h=$(fmt_dur $age) was_up=$up"
    sup_log "openconnect exited (rc=$rc, reason: $kind, session lasted $(fmt_dur $age))"
    tail -n 4 "$SESSION_LOG" 2>/dev/null | while IFS= read -r l; do ev "OCLAST $l"; done

    # Backoff is reset only after a session was stable for STABLE_SECS; sessions that drop right away keep adding up, so reconnects do not hammer the server
    [ "$lived" -ge "$STABLE_SECS" ] && fails=0
    [ "$up" = 1 ] && authfails=0
    case "$kind" in
      server-terminated|watch-request) delay=2 ;;
      planned) delay=1 ;;
      session-expired) if [ "$lived" -ge "$STABLE_SECS" ]; then delay=2; else fails=$((fails+1)); delay=""; fi ;;
      auth) authfails=$((authfails+1)); fails=$((fails+1)); delay="" ;;
      *) fails=$((fails+1)); delay="" ;;
    esac
    if [ -z "$delay" ]; then idx=$((fails-1)); [ $idx -ge ${#B[@]} ] && idx=$(( ${#B[@]} - 1 )); delay=${B[$idx]}; fi

    if [ "${LIVE[AUTO_RECONNECT]}" != on ] && [ "$kind" != planned ]; then sup_log "Auto reconnect is off, stopping"; ev "SUP no-reconnect (AUTO_RECONNECT=off)"; PAUSED_REASON="stopped:no-reconnect"; break; fi
    if [ "$kind" = auth ] && { [ "$EVER_UP" = 0 ] || [ "$authfails" -ge "${LIVE[AUTH_FAIL_PAUSE]}" ]; }; then
      sup_log "Auth failed ($authfails times in a row); stopped to avoid locking the account. Check the username/password, then start again."
      ev "SUP paused reason=auth authfails=$authfails"; PAUSED_REASON="failed:auth"; break
    fi
    # Hourly limit
    local -a recent=(); local t
    for t in "${attempts[@]}"; do [ $(( $(now_s) - t )) -lt 3600 ] && recent+=("$t"); done
    attempts=("${recent[@]}")
    if [ "$kind" != planned ] && [ "$paced" = 0 ] && [ "${#attempts[@]}" -ge "${LIVE[MAX_PER_HOUR]}" ]; then
      local w=$(( attempts[0] + 3600 - $(now_s) )); [ $w -lt $delay ] || delay=$w
      ev "SUP rate-limited attempts_last_hour=${#attempts[@]} wait=${delay}s"; sup_log "Reconnected ${#attempts[@]} times within 1 hour, waiting ${delay}s"
    fi
    ev "SUP retry kind=$kind delay=${delay}s fails=$fails"
    sup_log "Reconnecting in ${delay}s"
    set_phase reconnecting
    sup_sleep "$delay"
  done

  # --- Stop: let openconnect log out first, then tear down proxy and network ---
  set_phase stopping; _fb_probe_kill
  if [ -n "$OC_PID" ] && kill -0 "$OC_PID" 2>/dev/null; then
    sup_log "Logging out openconnect..."; kill -TERM "$OC_PID" 2>/dev/null; _wait_pid_gone "$OC_PID"
  fi
  [ "$FB_MODE" = 1 ] && { _fb_disengage stop; _fb_stop_gost; }
  _teardown_session >/dev/null 2>&1
  rm -f "$RESTART_REQ" "$PLANNED_REQ" "$PID_FILE" "$EGRESS_BAD"
  ev "SUP stop reason=${PAUSED_REASON:-requested} sessions=$SESSION_N"
  # Auto reconnect is off and this run never connected: note it after the phase. The watcher uses it to decide whether to notify
  local note=""; [ "$PAUSED_REASON" != stopped:no-reconnect ] || [ "$EVER_UP" = 1 ] || note=never-up
  set_phase "${PAUSED_REASON:-stopped}" "$note"
  sup_log "Stopped (${PAUSED_REASON:-requested})"
  exit 0
}

# ============================================================================
#  Start / stop (front end)
# ============================================================================
declare -A OVR=()     # temporary overrides from the command line or [this run only]
OPT_SAVE=0

show_summary() {
  local k
  title "📋 Settings for this start"
  for k in ACCOUNT MODE PROTOCOL DATA_CHANNEL; do printf '    %-14s %s\n' "${SET_TITLE[$k]}" "$(cfg_label "$k")"; done
  local acc_proto; acc_proto=$(account_field "${CFG[ACCOUNT]}" 6 2>/dev/null || true)
  [ -n "$acc_proto" ] && printf '    %-14s %s\n' "" "(the account has its own protocol ${acc_proto}, which overrides the line above)"
  case "${CFG[MODE]}" in
    netns) for k in SOCKS_PORT LISTEN SOCKS_AUTH FORWARDER KILL_SWITCH DNS_FAST; do printf '    %-14s %s\n' "${SET_TITLE[$k]}" "$(cfg_label "$k")"; done
           [ "${CFG[KILL_SWITCH]}" = proxy ] && printf '    %-14s %s (%s in list)\n' "${SET_TITLE[FALLBACK_PROXY]}" "$(cfg_label FALLBACK_PROXY)" "$(proxies_count)" ;;
    ocproxy) printf '    %-14s %s\n' "${SET_TITLE[SOCKS_PORT]}" "127.0.0.1:${CFG[SOCKS_PORT]}" ;;
  esac
  printf '    %-14s %s\n' "${SET_TITLE[AUTO_RECONNECT]}" "$(cfg_label AUTO_RECONNECT)"
  printf '    %-14s %s\n' "${SET_TITLE[SESSION_RESTART]}" "$(cfg_label SESSION_RESTART)"
  [ "${CFG[MTU]}" != auto ] && printf '    %-14s %s\n' "MTU" "${CFG[MTU]}"
  [ -n "${CFG[OC_EXTRA]}" ] && printf '    %-14s %s\n' "Extra args" "$(cfg_label OC_EXTRA)"
  return 0
}

start_preflight() {
  local n; n=$(accounts_count)
  [ "${n:-0}" -gt 0 ] || { log_err "No VPN account yet; add one first via the [Manage VPN accounts] menu."; return 1; }
  settings_validate ACCOUNT "${CFG[ACCOUNT]}" || return 1
  [ "${CFG[MODE]}" != netns ] || CFG[LISTEN]=$(listen_norm "${CFG[LISTEN]}") || return 1
  ensure_pkg_openconnect
  case "${CFG[MODE]}" in
    netns)
      ensure_pkg_iptables
      ensure_cmd_gost || return 1
      if [ "${CFG[FORWARDER]}" = socat ]; then ensure_cmd_socat || return 1; fi
      _port_usable "${CFG[SOCKS_PORT]}" || { log_err "Port ${CFG[SOCKS_PORT]} is already in use; pick another (Settings -> Proxy port)."; return 1; }
      [ "${CFG[LISTEN]}" = 0.0.0.0 ] && [ -z "${CFG[SOCKS_USER]}" ] && log_warn "SOCKS5 is open on all interfaces without authentication - anyone can use your proxy. Setting up authentication is recommended."
      local _a; local -a _as=(); [ -n "${CFG[SOCKS_USER]}" ] || [ "${CFG[LISTEN]}" = 0.0.0.0 ] || IFS=',' read -r -a _as <<<"${CFG[LISTEN]}"
      for _a in "${_as[@]}"; do if _ip_public "$_a"; then log_warn "${_a} is a public address and no password is set: anyone can use this proxy."; fi; done
      if [ "${CFG[KILL_SWITCH]}" = proxy ]; then
        [ "$(proxies_count)" -gt 0 ] || { log_err "Kill switch is set to [Fallback proxy], but there are no fallback proxies yet: add one via main menu 11 or ocm proxy add first."; return 1; }
        local fp="${CFG[FALLBACK_PROXY]:-auto}" _l
        [ "$fp" = auto ] || proxy_find "$fp" >/dev/null || { log_err "Fallback proxy [$fp] is not in the list (ocm proxy list)."; return 1; }
        while IFS= read -r _l; do proxy_parse "$_l" || log_warn "A line in the fallback proxy list has a format error and will be skipped: ${_l%%|*} ($P_ERR)"; done < <(_proxies_lines)
        ! _gost_old || log_warn "Fallback proxies need gost v3, but v2 is installed; the proxy will simply fail while the VPN is down."
      fi
      ;;
    ocproxy)
      ensure_pkg_ocproxy
      _port_usable "${CFG[SOCKS_PORT]}" || { log_err "Port ${CFG[SOCKS_PORT]} is already in use."; return 1; } ;;
    default) check_atd ;;
  esac
  return 0
}

run_profile_write() {
  local k tty=0; if [ -t 1 ]; then tty=1; fi
  mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR"
  ( umask 077
    { printf '#LAUNCH_LOG=%s\n#TTY=%s\n' "$LAUNCH_LOG" "$tty"
      for k in "${SET_KEYS[@]}" SOCKS_USER SOCKS_PASS; do [ "$k" = SOCKS_AUTH ] && continue; printf '%s=%q\n' "$k" "${CFG[$k]:-}"; done
    } > "$RUN_PROFILE" )
}

# Merge OVR into CFG (already validated during parsing)
apply_overrides() { local k; for k in "${!OVR[@]}"; do CFG[$k]=${OVR[$k]}; done; }

# Interactive confirmation: start directly / change settings / this run only / cancel
start_confirm() {
  local a
  while true; do
    echo; show_summary; sep
    read -rp "Enter=start   s=change and save settings   t=this run only   q=cancel : " a || { echo; return 1; }
    case "$a" in
      "") return 0 ;;
      # s only shows and edits the saved settings, without this-run values mixed in; keys saved there are dropped from OVR, the rest is re-applied afterwards
      s|S) settings_load; settings_menu; settings_load; apply_overrides ;;
      t|T) settings_menu ovr; apply_overrides ;;
      q|Q) log_info "Cancelled"; return 1 ;;
    esac
  done
}

# Remove the failsafe job and its record; returns 1 if there is none. The job itself gets here too when it runs ocm stop: atrm still succeeds and the job runs to the end
failsafe_cancel() {
  local job; job=$(cat "$FAILSAFE_JOB" 2>/dev/null) || return 1
  rm -f "$FAILSAFE_JOB"
  [[ "$job" =~ ^[0-9]+$ ]] && atrm "$job" 2>/dev/null
}
cmd_start() { # $1=1 interactive confirmation  $2=1 restart: the running session is stopped only after confirmation and checks have passed
  local interactive="${1:-0}" restart="${2:-0}" rc=0
  check_root
  if [ "$restart" = 1 ]; then svc_active || is_vpn_running || restart=0
  elif svc_active; then log_err "VPN is already running (phase: $(get_phase)). To change settings use ocm restart."; return 3
  elif is_vpn_running; then log_err "Found an openconnect not managed by systemd (pid $(cat "$PID_FILE" 2>/dev/null), possibly started by an old version). Run ocm stop first to clean up."; return 3; fi
  settings_load; apply_overrides
  if [ "$interactive" = 1 ]; then start_confirm || return 1; fi
  start_preflight || return 1
  if [ "$restart" = 1 ]; then cmd_stop || return 1; sleep 2; fi
  if [ "$OPT_SAVE" = 1 ]; then settings_save; log "Saved this run's settings as the defaults."; fi
  mkdir -p "$LAUNCH_DIR"
  LAUNCH_LOG="$LAUNCH_DIR/$(date +%Y%m%d-%H%M%S)-start.log"; : > "$LAUNCH_LOG"; chmod 640 "$LAUNCH_LOG"
  run_profile_write
  install_units || return 1
  rm -f "$PHASE_FILE" "$RESTART_REQ" "$EGRESS_BAD"
  ev "MARK ocm start mode=${CFG[MODE]} account=${CFG[ACCOUNT]} channel=${CFG[DATA_CHANNEL]} port=${CFG[SOCKS_PORT]} by=${SUDO_USER:-$(id -un)}"

  # Default global mode: fallback rollback (if broken routes cut off SSH, stop automatically after 3 minutes)
  local job="none"
  failsafe_cancel || true   # a job left over from last time would stop this new session
  if [ "${CFG[MODE]}" = default ]; then
    job=$(echo "$SCRIPT_PATH stop" | at now + 3 minutes 2>&1 | awk '/job/{print $2}' || true)
    [[ "${job:-}" =~ ^[0-9]+$ ]] || job="none"
    if [ "$job" != none ]; then ( umask 077; echo "$job" > "$FAILSAFE_JOB" ); log_warn "Fallback job scheduled (at Job $job): stops automatically unless success is confirmed within 3 minutes."; else log_warn "Could not schedule the fallback job (at/atd unavailable)."; fi
  fi

  log_info "Handing over to systemd to start (${SVC_MAIN})..."
  systemctl reset-failed "$SVC_MAIN" >/dev/null 2>&1 || true
  systemctl start "$SVC_MAIN" || { failsafe_cancel || true; log_err "systemctl start failed: journalctl -u $SVC_MAIN -n 50"; return 1; }
  start_follow || rc=$?
  sep
  case $rc in
    0) local eg=0; start_probe || eg=$?
       if [ $eg = 1 ]; then
         if [ "$EG_KIND" = extra ]; then log_warn "Logged in to the VPN, but the extra probe URL cannot be reached."; else log_warn "Logged in to the VPN, but the internet cannot be reached."; fi
         [ -z "$L_MISS" ] || echo "   $(listen_note)"
         if [ "${CFG[WATCH]}" != on ] || [ "${CFG[AUTO_RECONNECT]}" != on ]; then echo "   Auto-reconnect is off in the current settings."
         elif ! systemctl is-active --quiet "$SVC_WATCH" 2>/dev/null; then echo "   The watch service is not running, so it will not reconnect automatically."
         else echo "   Retries continue in the background, with intervals growing to 1 hour."; fi
         echo "   Find out why: ocm doctor    Give up: ocm stop"
         [ "$job" = none ] || log_warn "The failsafe job stays in place: it will stop the VPN automatically."
         ev "MARK ocm start result=no-egress probe=$EG_KIND:$EG_CODE"; return 4
       fi
       failsafe_cancel && log "Connection is stable, fallback job cancelled"
       start_result; return 0 ;;
    2) log_warn "Not connected within ${START_TIMEOUT} seconds; still trying in the background. Check: ocm status / ocm log tail; give up: ocm stop"
       [ "$job" = none ] || log_warn "The failsafe job stays in place: it will stop the VPN automatically."; return 1 ;;
    *) log_err "Start failed ($(get_phase)). Full output: $LAUNCH_LOG"
       failsafe_cancel || true; return 1 ;;
  esac
}

# Follow the launch log until up / failed / timeout
start_follow() {
  local off=0 t0 ph sz
  t0=$(now_s)
  while :; do
    sz=$(stat -c%s "$LAUNCH_LOG" 2>/dev/null || echo 0)
    if [ "$sz" -gt "$off" ]; then tail -c +$((off+1)) "$LAUNCH_LOG" | head -c $((sz-off)); off=$sz; fi
    ph=$(get_phase)
    case "$ph" in up) return 0;; failed:*|stopped*) return 1;; esac
    if ! svc_active && [ $(( $(now_s) - t0 )) -gt 5 ]; then return 1; fi
    [ $(( $(now_s) - t0 )) -ge "$START_TIMEOUT" ] && return 2
    sleep 1
  done
}

# Verify the egress after connecting: right away, 5 seconds later and another 8 seconds later, at most 25 seconds in total. Returns 0=works 1=does not 2=not checked; the method goes into EG_KIND
start_probe() {
  local d=0 at="" su="" sp="" t0 last gap
  if _tun_default "${CFG[MODE]}"; then d=1; fi
  EG_KIND=$(egress_kind "${CFG[MODE]}" $d); EG_CODE=""; state_listen
  [ "$EG_KIND" != none ] || return 2
  [ "${CFG[MODE]}" = default ] || at="$(probe_addr "$L_UP"):${CFG[SOCKS_PORT]}"
  if [ "${CFG[MODE]}" = netns ]; then su=${CFG[SOCKS_USER]}; sp=${CFG[SOCKS_PASS]}; fi
  t0=$(now_s); last=$t0
  for gap in 0 5 8; do
    while [ "$(now_s)" -lt $((last + gap)) ]; do sleep 1; done
    last=$(now_s)
    if vpn_probe "$EG_KIND" "$at" "$su" "$sp" 5 $((t0 + 25)); then return 0; fi
  done
  return 1
}

start_result() {
  local eg="" su="" sp="" more="" at CURL_NS=""; state_listen
  case "${CFG[MODE]}" in
    netns|ocproxy)
      if [ "${CFG[MODE]}" = netns ]; then su=${CFG[SOCKS_USER]}; sp=${CFG[SOCKS_PASS]}; fi
      at=$(probe_addr "$L_UP"); if [ -f "$FB_STATE_FILE" ]; then at=$VETH_NS_IP; CURL_NS=1; fi
      if [ "$EG_KIND" = public ]; then eg=$(_pub_ip -4 "$at:${CFG[SOCKS_PORT]}" "$su" "$sp" 2>/dev/null || echo "lookup-failed"); more="  VPN egress ${eg}"; fi
      if [ -n "$L_UP" ]; then log "VPN connected: ${L_PROTO} $(fmt_listen "$L_UP" "${CFG[SOCKS_PORT]}")${EG_CODE:+  probe ${EG_CODE}}${more}"; [ -z "$L_MISS" ] || echo "   $(listen_note)"
      else log "VPN connected, but $(listen_note)"; fi
      case ",$L_UP," in *,127.0.0.1,*|*,0.0.0.0,*) log_info "To use from your own computer: ssh -N -L ${CFG[SOCKS_PORT]}:127.0.0.1:${CFG[SOCKS_PORT]} <your-VPS>, then set the browser proxy to SOCKS5 127.0.0.1:${CFG[SOCKS_PORT]}" ;; esac
      ;;
    default) if [ "$EG_KIND" = public ]; then eg=$(_pub_ip -4 2>/dev/null || echo "lookup-failed"); log "VPN connected (global mode), host egress: ${eg}"; else log "VPN connected (global mode)"; fi ;;
  esac
  if [ "$EG_KIND" = none ] && [ "${CFG[EGRESS_CHECK]}" = auto ]; then log_info "This VPN only takes some networks; the internet egress is not checked."; fi
  ev "MARK ocm start result=ok egress=${eg:-?}"
}

cmd_stop() {
  check_root
  ev "MARK ocm stop: manual stop by=${SUDO_USER:-$(id -un)}"
  if svc_busy || [ "$(get_phase)" = reconnecting ]; then
    log_info "Stopping (openconnect logout may take a few seconds)..."
    systemctl stop "$SVC_MAIN" 2>/dev/null || true
  fi
  # Fallback: sessions started by old (unmanaged) versions or abnormal leftovers
  if is_vpn_running || [ -f "$STATE_FILE" ] || [ -f "$GOST_PID_FILE" ] || [ -f "$SOCAT_PID_FILE" ] || [ -f "$HOSTNET_SAVED" ] || [ -e "/run/netns/$NETNS_NAME" ]; then
    _teardown_session
  fi
  rm -f "$RESTART_REQ" "$EGRESS_BAD"
  # Only after stopping, and only if it really stopped: otherwise the failsafe job has to stay
  if ! svc_busy && ! is_vpn_running; then
    failsafe_cancel || true
    # After the supervisor was killed the phase stays at up, which would count as an outage. Keep failed:*, the checkup needs it
    case "$(get_phase)" in stopped|stopped:*|failed:*) ;; *) set_phase stopped ;; esac
  fi
  log "VPN stopped."
}
stop_vpn() { cmd_stop; }   # compatibility with the old call name (uninstall flow etc.)

# ============================================================================
#  Diagnostic log (ocm-watch.service -> `ocm _watch`)
# ----------------------------------------------------------------------------
#  Read-only sampling: never starts/stops the VPN, never touches routes/iptables/sysctl; the only "action" is, when openconnect is still alive
#  but the proxy keeps failing (DEGRADED >= DEGRADED_WAIT) or the egress falls back to the host (FALLBACK >= 20s), to write
#  restart-request and TERM openconnect, leaving the reconnect to the supervisor.
#  Files (${LOG_DIR}):
#    samples.log      one line of objective metrics every SAMPLE_INTERVAL seconds (tightened to 5 seconds for 3 minutes after a state change)
#    events.log       changes only: STATUS transitions, CHANGE field changes, SUP (supervisor), OC (openconnect key lines), MARK
#    openconnect.log  all openconnect output (written by the supervisor)
#    incidents/       a snapshot every time UP is left / an abnormal state is entered
#    launch/          full launch output of every ocm start
#  All rotated by size and gzipped, total capped by LOG_MAX_MB; sampling pauses when the partition has < 400MB free.
# ============================================================================
INTERVAL=30; FAST_INTERVAL=5; FAST_WINDOW=180; IDLE_INTERVAL=120; WATCH_STEP=5
STARTUP_GRACE=90; BAD_CONFIRM=2
EXTRA_PROBE_URL=""
TUN_PING_TARGET=1.1.1.1; EGRESS_EVERY=10; HOST_EGRESS_TTL=1800; HEARTBEAT_EVERY=21600
ROTATE_BYTES=2097152; KEEP_SAMPLES=150; KEEP_EVENTS=60; KEEP_OCLOG=60; KEEP_INCIDENTS=400
MAX_TOTAL_MB=300; MIN_FREE_MB=400
NAT_SUBNET="$VETH_SUBNET"
# Session timeline: when the session age crosses these seconds a SESSION milestone is logged; the [FROM,TO] range forces 5-second sampling;
# the report marks non-manual session ends falling in [LO,HI] as "~2h" (many school/company VPNs have a fixed session length)
AGE_MARKS="3600 6600 7080 7200 7320 7800 10800"
AGE_WATCH_FROM=7080; AGE_WATCH_TO=7500; AGE_SUSPECT_LO=6900; AGE_SUSPECT_HI=7500
LAST_KICK=0

now_ts() { printf '%(%Y-%m-%dT%H:%M:%S%z)T' -1; }
ms_now() { local n; n=$(date +%s%N); echo $(( n / 1000000 )); }
watch_dirs() { mkdir -p "$LOG_DIR" "$INC_DIR" "$LAUNCH_DIR" "$WATCH_LIB" 2>/dev/null; chmod 750 "$LOG_DIR" 2>/dev/null || true; }
watch_reload_cfg() {
  settings_load
  [[ "${CFG[SAMPLE_INTERVAL]}" =~ ^[0-9]+$ ]] && [ "${CFG[SAMPLE_INTERVAL]}" -ge 5 ] && INTERVAL=${CFG[SAMPLE_INTERVAL]}
  [[ "${CFG[LOG_MAX_MB]}" =~ ^[0-9]+$ ]] && MAX_TOTAL_MB=${CFG[LOG_MAX_MB]}
  EXTRA_PROBE_URL=${CFG[EXTRA_PROBE_URL]}
  return 0
}
_watch() {
  check_root
  set +e
  mkdir -p "$RUN_DIR"; chmod 700 "$RUN_DIR" 2>/dev/null; printf '%s\n' "$VERSION" > "$WATCH_VER_FILE"
  watch_reload_cfg
  _watch_loop
}

# ---------------- Status ----------------
cmd_status() {
  local verbose="${1:-}" ph since st wsince rest
  [ "$EUID" -eq 0 ] || { log_err "Please run as root"; return 1; }
  settings_load; FB_LINE=""
  title "== OpenConnect Master v${VERSION} =="
  ph=$(get_phase); since=$(get_phase_since)
  printf 'VPN service : %s' "$(systemctl is-active "$SVC_MAIN" 2>/dev/null || true)"
  [ -n "$ph" ] && printf '   phase %s (%s)' "$ph" "$( [[ "$since" =~ ^[0-9]+$ ]] && fmt_dur $(( $(now_s) - since )) || echo ?)"
  local en; en=$(systemctl is-enabled "$SVC_MAIN" 2>/dev/null || true)
  printf '   autostart %s\n' "${en:-not installed}"
  printf 'Diag log    : %s   auto reconnect %s\n' "$(systemctl is-active "$SVC_WATCH" 2>/dev/null || true)" "$(cfg_label AUTO_RECONNECT)"
  local _sr _ag=""; _sr=$(_dur_to_s "${CFG[SESSION_RESTART]:-off}" 2>/dev/null || echo 0)
  if [ "${_sr:-0}" -gt 0 ]; then
    if is_vpn_running; then _ag=$(ps -o etimes= -p "$(cat "$PID_FILE")" 2>/dev/null | tr -d ' ') || true; fi
    printf 'Auto restart: reconnect when the session reaches %s%s\n' "$(fmt_dur "$_sr")" "$( [[ "$_ag" =~ ^[0-9]+$ ]] && [ "$_ag" -lt "$_sr" ] && echo " (in $(fmt_dur $((_sr - _ag))) for this session)")"
  fi
  if [ -f "$STATE_FILE" ]; then
    local MODE="" ACCOUNT_INDEX="" VPN_PROTOCOL="" SOCKS_PORT="" FORWARDER="" SOCKS_USER="" SOCKS_PASS="" KILL_SWITCH=""
    # shellcheck disable=SC1090
    . "$STATE_FILE" 2>/dev/null || true
    printf 'Session     : account %s  mode %s  protocol %s' "$(account_field $(( ${ACCOUNT_INDEX:-0} + 1 )) 1 2>/dev/null || echo '?')" "${MODE:-?}" "${VPN_PROTOCOL:-?}"
    state_listen; [ -n "$SOCKS_PORT" ] && [ -n "$L_UP" ] && printf '  %s %s%s' "$L_PROTO" "$(fmt_listen "$L_UP" "$SOCKS_PORT")" "${SOCKS_USER:+ (auth ${SOCKS_USER}:****)}"
    [ -n "$FORWARDER" ] && printf '  forwarder %s' "$FORWARDER"
    echo
    [ -z "$L_MISS" ] || printf 'Proxy       : %s\n' "$(listen_note)"
    is_vpn_running && printf 'openconnect: pid %s, running for %s\n' "$(cat "$PID_FILE")" "$(fmt_dur "$(ps -o etimes= -p "$(cat "$PID_FILE")" 2>/dev/null | tr -d ' ')")"
    if fb_line $'\n            '; then
      printf 'Diagnosis : %s\n' "$FB_LINE"; [ $FB_LINE_OK = 1 ] || echo "            find out why: ocm doctor"
    elif [ "${KILL_SWITCH:-}" = proxy ]; then
      if [ -r "$FB_STATE_FILE" ]; then
        local fs fa fn; read -r fs fa fn < "$FB_STATE_FILE"
        printf 'Fallback    : using [%s] %s (for %s; switches back automatically when the VPN recovers)\n' "$fn" "$fa" "$( [[ "$fs" =~ ^[0-9]+$ ]] && fmt_dur $(( $(now_s) - fs )) || echo '?')"
      elif [ -e "$EGRESS_BAD" ]; then echo "Fallback    : none reachable, retrying"
      else
        printf 'Fallback    : standby (engages when the VPN fails; %s)\n' "$(cfg_label FALLBACK_PROXY)"
      fi
    fi
  else
    echo "Session     : none"
  fi
  if [ -r "$WATCH_LIB/current" ]; then
    read -r st wsince rest < "$WATCH_LIB/current"
    local el; if [ -n "$FB_LINE" ]; then :; elif el=$(egress_line); then printf 'Diagnosis : %s\n' "$el"; echo "            find out why: ocm doctor"
    else
      printf 'Diag verdict: %s (for %s)\n' "$st" "$(fmt_dur $(( $(now_s) - wsince )))"
      case "$st $rest" in "UP "*" chk=none"*) [ "${CFG[EGRESS_CHECK]}" != auto ] || echo "            This VPN only takes some networks; the internet egress is not checked." ;; esac
    fi
    local eg=""; [ -f "$FB_STATE_FILE" ] || eg=$(grep -o ' eg=[0-9.]*' "$SAMPLES" 2>/dev/null | tail -n1 | cut -d= -f2 || true)   # the VPN egress is not measured during fallback, so the old value is not shown
    [ -n "$eg" ] && printf 'Last egress : %s\n' "$eg"
    [ "$verbose" = -v ] && printf 'Last sample : %s\n' "$rest"
  fi
  printf 'Log dir     : %s (%s)\n' "$LOG_DIR" "$(du -sh "$LOG_DIR" 2>/dev/null | cut -f1)"
  echo "Recent events:"
  grep -aE ' (STATUS|SUP|WATCH restart|MARK|RECOVERED) ' "$EVENTS" 2>/dev/null | grep -v ' HEARTBEAT ' | tail -n "$([ "$verbose" = -v ] && echo 25 || echo 8)" | cut -c1-200 | sed 's/^/  /' || true
  return 0
}

cmd_log() {
  local sub="${1:-report}"; shift || true
  case "$sub" in
    report)   cmd_report "$@" ;;
    tail)     exec tail -n 40 -F "$EVENTS" "$OCLOG" ;;
    snapshot) check_root; watch_dirs; settings_load; read_state; local f; f=$(snapshot "${1:-manual}"); ev "INCIDENT saved $f (manual)"; echo "$f" ;;
    mark)     check_root; [ $# -gt 0 ] || { log_err "Usage: ocm log mark <text>"; return 2; }; ev "MARK $*"; echo "Recorded" ;;
    dir)      echo "$LOG_DIR" ;;
    *) log_err "Unknown subcommand: log $sub (available: report|tail|snapshot|mark|dir)"; return 2 ;;
  esac
}

rotate_file() { # file  copies-to-keep
  local f="$1" keep="$2" sz dst
  sz=$(stat -c%s "$f" 2>/dev/null || echo 0)
  [ "$sz" -ge "$ROTATE_BYTES" ] || return 0
  dst="$f.$(printf '%(%Y%m%d-%H%M%S)T' -1)"
  mv -f "$f" "$dst" 2>/dev/null || return 0
  nice -n 19 gzip -f "$dst" 2>/dev/null || true
  ls -1 "$f".*.gz 2>/dev/null | sort | head -n -"$keep" | xargs -r rm -f
}

# Disk protection: partition free space + directory total cap
LOW_DISK=0
disk_guard() {
  local free used
  free=$(df -Pm "$LOG_DIR" 2>/dev/null | awk 'NR==2{print $4}')
  if [[ "${free:-}" =~ ^[0-9]+$ ]] && [ "$free" -lt "$MIN_FREE_MB" ]; then
    [ "$LOW_DISK" = 0 ] && ev "DISK low free=${free}MB min=${MIN_FREE_MB}MB -> pausing samples writes"
    LOW_DISK=1
  else
    [ "$LOW_DISK" = 1 ] && ev "DISK ok free=${free:-?}MB -> resuming samples writes"
    LOW_DISK=0
  fi
  used=$(du -sm "$LOG_DIR" 2>/dev/null | awk '{print $1}')
  local guard=0
  while [[ "${used:-0}" =~ ^[0-9]+$ ]] && [ "$used" -gt "$MAX_TOTAL_MB" ] && [ $guard -lt 50 ]; do
    local victim
    victim=$(ls -1tr "$SAMPLES".*.gz "$OCLOG".*.gz 2>/dev/null | head -n1)
    [ -z "$victim" ] && victim=$(ls -1tr "$INC_DIR"/* 2>/dev/null | head -n1)
    [ -z "$victim" ] && break
    rm -f "$victim"; guard=$((guard+1))
    used=$(du -sm "$LOG_DIR" 2>/dev/null | awk '{print $1}')
  done
  [ $guard -gt 0 ] && ev "DISK cap ${MAX_TOTAL_MB}MB exceeded, deleted ${guard} oldest rotated files"
  return 0
}

gw_host() { # gateway host of the account used by the current session (the settings account if there is no session)
  local idx
  idx=$(grep -a '^ACCOUNT_INDEX=' "$STATE_FILE" 2>/dev/null | cut -d= -f2)
  if [[ "$idx" =~ ^[0-9]+$ ]]; then idx=$((idx+1)); else idx=${CFG[ACCOUNT]:-1}; fi
  gw_host_of "$idx"
}

# ping parsing: prints "loss%/avg_ms"
ping_stat() { # raw ping -q output
  local out="$1" loss rtt
  loss=$(sed -n 's/.* \([0-9.]*\)% packet loss.*/\1/p' <<<"$out" | head -n1)
  rtt=$(sed -n 's/.*= [0-9.]*\/\([0-9.]*\)\/.*/\1/p' <<<"$out" | head -n1)
  printf '%s%%/%sms' "${loss:-?}" "${rtt:--}"
}

# ---------------- Read ocm state ----------------
read_state() {
  ST_HAVE=0; ST_MODE=""; ST_PROTO=""; ST_PORT=""; ST_FWD=""; ST_USER=""; ST_PASS=""
  state_listen
  [ -r "$STATE_FILE" ] || return 0
  ST_HAVE=1
  local k v
  while IFS='=' read -r k v; do
    case "$k" in
      MODE) ST_MODE=$v ;; VPN_PROTOCOL) ST_PROTO=$v ;; SOCKS_PORT) ST_PORT=$v ;;
      FORWARDER) ST_FWD=$v ;;
    esac
  done < <(grep -aE '^(MODE|VPN_PROTOCOL|SOCKS_PORT|FORWARDER)=' "$STATE_FILE" 2>/dev/null)
  if grep -aq '^SOCKS_USER=' "$STATE_FILE" 2>/dev/null; then
    # Values are %q-escaped and ocm itself sources this file; source it in a subshell and take only these two
    # shellcheck disable=SC1090  # as above: state file that exists only at run time
    ST_USER=$( . "$STATE_FILE" >/dev/null 2>&1; printf '%s' "${SOCKS_USER:-}" )
    # shellcheck disable=SC1090  # as above
    ST_PASS=$( . "$STATE_FILE" >/dev/null 2>&1; printf '%s' "${SOCKS_PASS:-}" )
  fi
  [[ "$ST_PORT" =~ ^[0-9]+$ ]] || ST_PORT=""
}

# ---------------- Sampling ----------------
declare -A PREV=()
TICK=0
OC_START=0; OC_START_PID=""; S_SESS="-"
HOST_EG="-"; HOST_EG_AT=0
FALLBACK=0
BAD_STREAK=0
GW_HOST=""

# Take one sample: sets the S_* variables plus LINE, CAND (candidate state), REASON
sample() {
  TICK=$((TICK+1))
  S_TS=$(now_ts); S_E=$(now_s)
  read_state

  # --- openconnect process ---
  S_OCPID="-"; S_OCAGE="-"
  local p; p=$(cat "$PID_FILE" 2>/dev/null || true)
  if [[ "$p" =~ ^[0-9]+$ ]] && [ "$(cat /proc/$p/comm 2>/dev/null)" = openconnect ]; then
    S_OCPID=$p; S_OCAGE=$(ps -o etimes= -p "$p" 2>/dev/null | tr -d ' ')
  fi
  # Remember the session start (~auth time): so "how long the session had lasted at disconnect" can still be computed after the process exits
  if [ "$S_OCPID" != "-" ] && [[ "$S_OCAGE" =~ ^[0-9]+$ ]]; then OC_START=$((S_E - S_OCAGE)); OC_START_PID=$S_OCPID; fi
  if [ "${OC_START:-0}" -gt 0 ]; then S_SESS=$((S_E - OC_START)); else S_SESS="-"; fi
  S_OCN=$(pgrep -c -x openconnect 2>/dev/null || true); S_OCN=${S_OCN:-0}
  S_GOST=$(pgrep -c -x gost 2>/dev/null || true); S_GOST=${S_GOST:-0}
  S_SOCAT=$(pgrep -c -x socat 2>/dev/null || true); S_SOCAT=${S_SOCAT:-0}

  # --- Tunnel interface (in the namespace for netns mode, on the host for default mode) ---
  local IPN=(ip); S_NS=0 want_tun=1
  if [ -e "/run/netns/$NETNS_NAME" ]; then S_NS=1; fi
  if [ "$ST_MODE" = netns ] || { [ -z "$ST_MODE" ] && [ $S_NS = 1 ]; }; then IPN=(ip -n "$NETNS_NAME"); fi
  # ocproxy creates no kernel tun; tuns of other programs on the host (overlay networks etc.) must not count as the VPN's
  case "$ST_MODE" in ocproxy|"") [ $S_NS = 1 ] || want_tun=0 ;; esac
  S_TUN="-"; S_TUNST="-"; S_TUNIP="-"; S_RX="-"; S_TX="-"; S_DEFTUN=0; S_ANYTUN=0
  if [ $want_tun = 1 ] && { [ "${IPN[1]:-}" != "-n" ] || [ $S_NS = 1 ]; }; then
    local links; links=$(timeout 3 "${IPN[@]}" -o link show 2>/dev/null)
    if [ "$ST_MODE" = default ]; then S_TUN=$(grep -o "$OC_TUN_DEFAULT" <<<"$links" | head -n1)
    else S_TUN=$(grep -o 'tun[0-9]\+' <<<"$links" | head -n1); fi
    S_TUN=${S_TUN:--}
    if [ "$S_TUN" != "-" ]; then
      if grep -m1 " $S_TUN:" <<<"$links" | grep -q 'LOWER_UP'; then S_TUNST=UP; else S_TUNST=DOWN; fi
      S_TUNIP=$(timeout 3 "${IPN[@]}" -4 -o addr show dev "$S_TUN" 2>/dev/null | awk '{print $4; exit}'); S_TUNIP=${S_TUNIP:--}
      local rx tx
      read -r rx tx < <(timeout 3 "${IPN[@]}" -s link show dev "$S_TUN" 2>/dev/null | awk '/RX:/{getline; r=$1} /TX:/{getline; t=$1} END{print r+0, t+0}')
      if [[ "${rx:-}" =~ ^[0-9]+$ ]] && [[ "${PREV[rx]:-}" =~ ^[0-9]+$ ]] && [ "$rx" -ge "${PREV[rx]}" ]; then
        S_RX="+$((rx - PREV[rx]))"; S_TX="+$((tx - PREV[tx]))"
      else S_RX="new"; S_TX="new"; fi
      PREV[rx]=${rx:-}; PREV[tx]=${tx:-}
    else
      PREV[rx]=""; PREV[tx]=""
    fi
    _tun_default "${ST_MODE:-netns}" && S_DEFTUN=1
    [ $S_NS = 1 ] && _tun_any && S_ANYTUN=1
  fi

  # --- SOCKS availability (one real HTTP request through the proxy) ---
  S_LISTEN="-"; S_SOCKS="-"; S_SOCKSMS="-"; S_XPROBE="-"
  local proxy=""
  if [ -n "$ST_PORT" ]; then
    S_LISTEN=$(ss -Hlnt "sport = :$ST_PORT" 2>/dev/null | wc -l)
    proxy="$(probe_addr "$L_UP"):${ST_PORT}"
  fi
  # Egress check. With none, nothing is judged and no request is sent; with the public check, the extra probe URL is still only recorded
  S_CHK=$(egress_kind "$ST_MODE" "$S_DEFTUN"); S_EGOK="-"
  if [ "$S_OCPID" != "-" ] && [ "$S_CHK" != none ] && { [ -n "$proxy" ] || [ "$ST_MODE" = default ]; }; then
    if vpn_probe "$S_CHK" "$proxy" "$ST_USER" "$ST_PASS" 8; then S_EGOK=1; else S_EGOK=0; fi
    if [ "$S_CHK" = extra ]; then S_XPROBE=$EG_CODE
    else
      S_SOCKS=$EG_CODE; S_SOCKSMS=$EG_MS
      if [ -n "$proxy" ] && [ -n "$EXTRA_PROBE_URL" ] && [ ! -f "$FB_STATE_FILE" ]; then S_XPROBE=$(_curl_socks "$proxy" "$ST_USER" "$ST_PASS" -s -o /dev/null -w '%{http_code}' --connect-timeout 5 --max-time 12 "$EXTRA_PROBE_URL" 2>/dev/null); S_XPROBE=${S_XPROBE:-000}; fi
    fi
  fi

  # --- Ping inside the tunnel (the netns default route goes via tun) ---
  S_TPING="-"
  if [ "$S_OCPID" != "-" ] && [ $S_NS = 1 ] && [ "$ST_MODE" = netns ]; then
    S_TPING=$(ping_stat "$(timeout 6 ip netns exec "$NETNS_NAME" ping -n -q -c 3 -i 0.3 -w 4 "$TUN_PING_TARGET" 2>/dev/null)")
  fi

  # --- Host side: DNS / TCP handshake / ping to the VPN gateway, the host's own internet access ---
  { [ -z "$GW_HOST" ] || [ $((TICK % 120)) -eq 0 ]; } && GW_HOST=$(gw_host)
  S_GWIP="-"; S_GWTCP="-"; S_GWPING="-"; S_HPING="-"
  if [ -n "$GW_HOST" ]; then
    S_GWIP=$(timeout 4 getent ahostsv4 "$GW_HOST" 2>/dev/null | awk 'NR==1{print $1}'); S_GWIP=${S_GWIP:-DNSFAIL}
    if [ "$S_GWIP" != DNSFAIL ]; then
      local a b; a=$(ms_now)
      if timeout 4 bash -c ">/dev/tcp/$S_GWIP/443" 2>/dev/null; then b=$(ms_now); S_GWTCP="$((b-a))ms"; else S_GWTCP=FAIL; fi
      S_GWPING=$(ping_stat "$(ping -n -q -c 3 -i 0.3 -w 4 "$S_GWIP" 2>/dev/null)")
    fi
  fi
  S_HPING=$(ping_stat "$(ping -n -q -c 2 -i 0.3 -w 3 1.1.1.1 2>/dev/null)")

  # --- netns egress dependencies: MASQUERADE rule, ip_forward, veth ---
  S_NAT=$(timeout 4 iptables -w 2 -t nat -S POSTROUTING 2>/dev/null | grep -c -- "-s $NAT_SUBNET")
  S_FWD=$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo "?")
  S_VETH=0; ip link show veth_ocm_h >/dev/null 2>&1 && S_VETH=1

  # --- TCP retransmit/timeout deltas inside netns (actual quality of proxy traffic) ---
  S_RETR="-"; S_TMO="-"
  if [ $S_NS = 1 ]; then
    local r t
    read -r r t < <(timeout 4 ip netns exec "$NETNS_NAME" nstat -asz 2>/dev/null | awk '$1=="TcpRetransSegs"{r=$2} $1=="TcpExtTCPTimeouts"{t=$2} END{print r+0, t+0}')
    if [[ "${PREV[retr]:-}" =~ ^[0-9]+$ ]] && [ "${r:-0}" -ge "${PREV[retr]}" ]; then
      S_RETR="+$((r - PREV[retr]))"; S_TMO="+$((t - PREV[tmo]))"
    fi
    PREV[retr]=${r:-0}; PREV[tmo]=${t:-0}
  else PREV[retr]=""; PREV[tmo]=""; fi

  S_MEM=$(awk '/MemAvailable/{printf "%d", $2/1024}' /proc/meminfo)

  # --- Egress IP (low frequency): egress via SOCKS vs host egress; identical = the proxy is not going through the VPN ---
  S_EG="-"; S_NSDNS="-"
  # ocproxy has no path straight to the host and S_DEFTUN is always 0: the egress is only recorded, FALLBACK is deliberately not judged. While a fallback proxy is in use its egress would be measured, so it is skipped
  if [ -n "$proxy" ] && [ ! -f "$FB_STATE_FILE" ] && { [ "$S_CHK" = public ] || { [ "$S_CHK" = extra ] && [ $S_DEFTUN = 1 ]; }; } && { [ $((TICK % EGRESS_EVERY)) -eq 1 ] || [ "${FORCE_EGRESS:-0}" = 1 ]; }; then
    if [ "$HOST_EG" = "-" ] || [ $((S_E - HOST_EG_AT)) -ge "$HOST_EGRESS_TTL" ]; then
      local h; h=$(curl -4 -s --max-time 6 https://api.ipify.org 2>/dev/null || true)
      [ -z "$h" ] && h=$(curl -4 -s --max-time 6 https://ifconfig.me/ip 2>/dev/null || true)
      if [[ "$h" =~ ^[0-9.]+$ ]]; then HOST_EG=$h; HOST_EG_AT=$S_E; fi
    fi
    S_EG=$(_curl_socks "$proxy" "$ST_USER" "$ST_PASS" -4 -s --connect-timeout 5 --max-time 10 https://api.ipify.org 2>/dev/null || true)
    [[ "$S_EG" =~ ^[0-9.]+$ ]] || S_EG="FAIL"
    if [ "$S_EG" != FAIL ]; then
      # Only meaningful when the default route goes through the tunnel: with a VPN that takes only some networks, the internet egress is this host by design
      if [ $S_DEFTUN = 1 ] && [ "$HOST_EG" != "-" ] && [ "$S_EG" = "$HOST_EG" ]; then FALLBACK=1; else FALLBACK=0; fi
    fi
    if [ $S_NS = 1 ]; then
      if timeout 5 ip netns exec "$NETNS_NAME" getent ahostsv4 www.gstatic.com >/dev/null 2>&1; then S_NSDNS=ok; else S_NSDNS=FAIL; fi
    fi
  fi
  if [ -z "$proxy" ] || [ "$S_CHK" = none ] || [ $S_DEFTUN = 0 ] || [ -f "$FB_STATE_FILE" ]; then FALLBACK=0; fi
  S_FB="-"
  if [ -r "$FB_STATE_FILE" ]; then local _fa _fn; read -r _ _fa _fn < "$FB_STATE_FILE"; S_FB="${_fn// /_}@${_fa}"; fi

  # --- Decide the candidate state ---
  REASON=""
  if [ "$ST_HAVE" = 0 ]; then
    if [ "$S_OCN" -gt 0 ]; then
      # ocm's netns start flow writes state only at the very end: a freshly started openconnect counts as STARTING first
      local young; young=$(ps -o etimes= -p "$(pgrep -n -x openconnect)" 2>/dev/null | tr -d ' ')
      if [[ "$young" =~ ^[0-9]+$ ]] && [ "$young" -lt "$STARTUP_GRACE" ]; then
        CAND=STARTING; REASON="openconnect-up-${young}s-waiting-for-ocm-state"
      else
        CAND=UNMANAGED; REASON="openconnect-running-without-ocm-state"
      fi
    else CAND=STOPPED; fi
  elif [ "$S_OCPID" = "-" ]; then
    CAND=DOWN; REASON="openconnect-gone(state-file-still-present)"
  else
    local pr=""
    if [ "$ST_MODE" = netns ]; then
      [ $S_NS = 1 ] || pr="${pr}netns-missing,"
      [ "$S_TUN" = "-" ] && pr="${pr}tun-missing,"
      [ "$S_TUN" != "-" ] && [ "$S_TUNST" != UP ] && pr="${pr}tun-down,"
      [ $S_ANYTUN = 1 ] || pr="${pr}no-route-via-tun,"
      local gp; gp=$(cat "$GOST_PID_FILE" 2>/dev/null || true); { [ -z "$gp" ] || kill -0 "$gp" 2>/dev/null; } || pr="${pr}gost-gone,"
      [ "$S_NAT" -ge 1 ] 2>/dev/null || pr="${pr}masquerade-missing,"
      [ "$S_FWD" = 1 ] || pr="${pr}ip_forward-off,"
    elif [ "$ST_MODE" = default ] && [ "$S_TUNST" != UP ]; then pr="tun-missing,"
    fi
    if [ -n "$ST_PORT" ]; then
      # iptables forwarding has no listening process, so do not judge by that; not listening is also expected while no listen address exists yet
      [ "$ST_FWD" = iptables ] || [ -z "$L_UP" ] || [ "$S_LISTEN" -ge 1 ] 2>/dev/null || pr="${pr}socks-not-listening,"
    fi
    # Process, interface and proxy are all fine and only the egress fails = logged in but no traffic gets through
    [ "$S_EGOK" != 0 ] || pr="${pr}no-egress(${S_CHK}:${EG_CODE}),"
    if [ -n "$pr" ]; then
      REASON=${pr%,}
      if [[ "$S_OCAGE" =~ ^[0-9]+$ ]] && [ "$S_OCAGE" -lt "$STARTUP_GRACE" ]; then CAND=STARTING; else CAND=DEGRADED; fi
    elif [ "$FALLBACK" = 1 ]; then
      CAND=FALLBACK; REASON="socks-egress==host-egress(${HOST_EG})"
    else
      CAND=UP
    fi
  fi

  LINE=$(printf '%s st=%s mode=%s proto=%s oc=%s age=%s sess=%s ocn=%s gost=%s socat=%s tun=%s/%s ip=%s deftun=%s rx=%s tx=%s listen=%s socks=%s/%sms xprobe=%s tping=%s gw=%s gwtcp=%s gwping=%s hping=%s nat=%s fwd=%s veth=%s retr=%s tmo=%s eg=%s nsdns=%s fb=%s anytun=%s chk=%s mem=%sMB%s' \
    "$S_TS" "$CAND" "${ST_MODE:--}" "${ST_PROTO:--}" "$S_OCPID" "$S_OCAGE" "$S_SESS" "$S_OCN" "$S_GOST" "$S_SOCAT" \
    "$S_TUN" "$S_TUNST" "$S_TUNIP" "$S_DEFTUN" "$S_RX" "$S_TX" "$S_LISTEN" "$S_SOCKS" "$S_SOCKSMS" "$S_XPROBE" \
    "$S_TPING" "$S_GWIP" "$S_GWTCP" "$S_GWPING" "$S_HPING" "$S_NAT" "$S_FWD" "$S_VETH" "$S_RETR" "$S_TMO" \
    "$S_EG" "$S_NSDNS" "$S_FB" "$S_ANYTUN" "$S_CHK" "$S_MEM" "$([ -n "$REASON" ] && printf ' why=%s' "$REASON")")
}

# ---------------- Incident snapshot ----------------
# Drop the notify command and its children: their arguments may hold a token. Each line starts with a PID
_drop_notify() { local l p; while IFS= read -r l; do read -r p _ <<<"$l"; tr '\0' '\n' 2>/dev/null < "/proc/$p/environ" | _gq '^OCM_EVENT=' || printf '%s\n' "$l"; done; }
LAST_SNAP=0
snapshot() { # tag
  local tag="${1:-manual}" f
  watch_dirs
  f="$INC_DIR/$(printf '%(%Y%m%d-%H%M%S)T' -1)-${tag//[^A-Za-z0-9_.-]/_}.txt"
  {
    sec() { printf '\n===== %s =====\n' "$1"; }
    printf 'oc-master %s incident snapshot  tag=%s  time=%s  host=%s\n' "$VERSION" "$tag" "$(now_ts)" "$(hostname)"
    sec "Last 12 samples"; tail -n 12 "$SAMPLES" 2>/dev/null
    sec "Last 15 events"; tail -n 15 "$EVENTS" 2>/dev/null
    sec "openconnect output (last 150 lines)"; tail -n 150 "$OCLOG" 2>/dev/null
    sec "supervisor phase / service status"; cat "$PHASE_FILE" 2>/dev/null; systemctl --no-pager --lines=0 status "$SVC_MAIN" 2>/dev/null | head -n 6
    sec "ocm state file (redacted)"; sed -E 's/^(SOCKS_PASS)=.*/\1=<redacted>/' "$STATE_FILE" 2>/dev/null || echo "(does not exist)"
    sec "Related processes"; ps -eo pid,ppid,etimes,stat,rss,args 2>/dev/null | grep -E 'openconnect|gost|socat|ocproxy|oc_master|ocm' | grep -v grep | _drop_notify
    sec "at queue (ocm fallback stop job)"; atq 2>/dev/null
    sec "netns: link/addr/route"
    timeout 4 ip -n "$NETNS_NAME" -s link 2>/dev/null; timeout 4 ip -n "$NETNS_NAME" addr 2>/dev/null; timeout 4 ip -n "$NETNS_NAME" route 2>/dev/null
    sec "netns: resolv.conf / TCP summary"
    cat "/etc/netns/$NETNS_NAME/resolv.conf" 2>/dev/null; timeout 4 ip netns exec "$NETNS_NAME" ss -s 2>/dev/null
    timeout 4 ip netns exec "$NETNS_NAME" ss -tnp 2>/dev/null | head -n 40
    sec "Host: ip rule / route / veth"
    ip rule 2>/dev/null; ip route 2>/dev/null; ip -s link show veth_ocm_h 2>/dev/null
    sec "Host: iptables nat (netns/port related)"
    timeout 5 iptables -w 2 -t nat -S 2>/dev/null | grep -E "192\.168\.200|MASQUERADE|${ST_PORT:-8585}" 
    sec "Host: sysctl"
    sysctl net.ipv4.ip_forward net.ipv6.conf.all.forwarding "net.ipv4.conf.veth_ocm_h.route_localnet" 2>/dev/null
    sec "Host: listening ports"; ss -lntp 2>/dev/null | grep -E ":${ST_PORT:-8585}\b" 
    sec "Connectivity re-test"
    local gw; gw=$(gw_host)
    echo "gw_host=$gw"; timeout 4 getent ahostsv4 "$gw" 2>/dev/null | head -n 3
    ping -n -c 4 -i 0.3 -w 5 "$gw" 2>&1 | tail -n 3
    timeout 8 curl -s -o /dev/null -w 'gw https: code=%{http_code} connect=%{time_connect}s tls=%{time_appconnect}s total=%{time_total}s\n' "https://$gw/" 2>&1
    ping -n -c 3 -w 4 1.1.1.1 2>&1 | tail -n 2
    timeout 6 ip netns exec "$NETNS_NAME" ping -n -c 3 -w 4 "$TUN_PING_TARGET" 2>&1 | tail -n 2
    timeout 6 ip netns exec "$NETNS_NAME" getent ahostsv4 www.gstatic.com 2>&1 | head -n 2
    [ -n "${ST_PORT:-}" ] && echo "listen set=$L_ADDR up=${L_UP:-none}" && _curl_socks "$(probe_addr "$L_UP"):${ST_PORT}" "$ST_USER" "$ST_PASS" -s -o /dev/null -w "socks probe: code=%{http_code} total=%{time_total}s\n" --max-time 10 "$PROBE_URL" 2>&1
    sec "Memory / OOM / kernel messages (last 30 minutes)"
    free -m; ps -eo pid,rss,comm --sort=-rss | head -n 8
    timeout 10 journalctl -k --since "-30min" --no-pager -o short-iso 2>/dev/null | tail -n 60
    sec "System logs at warning and above (last 15 minutes)"
    timeout 15 journalctl -p warning --since "-15min" --no-pager -o short-iso 2>/dev/null | grep -vE 'ocm-sentinel' | tail -n 60 | redact
    sec "TCP counters (host)"; nstat -asz 2>/dev/null | grep -E 'TcpRetransSegs|TCPTimeouts|TCPAbortOn|TcpExtListenDrops' 
  } 2>&1 | _redact_args > "$f"
  chmod 640 "$f" 2>/dev/null || true
  ls -1 "$INC_DIR"/*.txt 2>/dev/null | sort | head -n -"$KEEP_INCIDENTS" | xargs -r rm -f
  printf '%s' "$f"
}

# ---------------- Outage and soft-reconnect pacing ----------------
# Waits grow within one outage: the first soft reconnect comes DEGRADED_WAIT after it began, then 5, 15, 30, 60 minutes after the previous one, and 60 minutes from then on.
# Two good samples in a row count as recovered; if it breaks again within 10 minutes, the level continues. The state is on disk, so it survives a restart of the watch service.
# One line: outage start (0 = none) soft reconnects so far, last one, good samples in a row, recovery time, reason. Written only by the watch service
OUT_FILE="$WATCH_LIB/outage"
OUT_START=0; OUT_LEVEL=0; OUT_KICK=0; OUT_OK=0; OUT_REC=0; OUT_WHY="-"; OUT_SAVED=""
outage_load() { # unreadable or malformed = no outage, returns 1
  local l=""; IFS= read -r l < "$OUT_FILE" 2>/dev/null || true
  OUT_START=0; OUT_LEVEL=0; OUT_KICK=0; OUT_OK=0; OUT_REC=0; OUT_WHY="-"
  [[ "$l" =~ ^[0-9]{1,12}\ [0-9]{1,6}\ [0-9]{1,12}\ [0-9]{1,6}\ [0-9]{1,12}\ [^[:space:]]+$ ]] || return 1
  read -r OUT_START OUT_LEVEL OUT_KICK OUT_OK OUT_REC OUT_WHY <<<"$l"; OUT_SAVED=$l
}
outage_save() {
  local l="$OUT_START $OUT_LEVEL $OUT_KICK $OUT_OK $OUT_REC ${OUT_WHY//[[:space:]]/_}"
  [ "$l" != "$OUT_SAVED" ] || return 0
  ( umask 077; printf '%s\n' "$l" > "$OUT_FILE.tmp" ) 2>/dev/null && mv -f "$OUT_FILE.tmp" "$OUT_FILE" && OUT_SAVED=$l
  return 0
}
outage_clear() { OUT_START=0; OUT_LEVEL=0; OUT_KICK=0; OUT_OK=0; OUT_REC=0; OUT_WHY="-"; OUT_SAVED=""; rm -f "$OUT_FILE"; }
outage_due() { # time of the next soft reconnect
  local a=$((OUT_START + CFG[DEGRADED_WAIT])) w=3600
  case "$OUT_LEVEL" in 0) echo $a; return ;; 1) w=300 ;; 2) w=900 ;; 3) w=1800 ;; esac
  if [ $((OUT_KICK + w)) -gt $a ]; then echo $((OUT_KICK + w)); else echo $a; fi
}
# Called once per sample. $1=now $2=current status $3=result of this sample $4=when the trouble began $5=reason. Returns 0 = time for a soft reconnect
outage_step() {
  local due=1
  if [ "$3" = UP ]; then
    if [ "$OUT_START" -gt 0 ]; then
      OUT_OK=$((OUT_OK+1)); if [ $OUT_OK -ge 2 ]; then OUT_START=0; OUT_OK=0; OUT_REC=$1; fi
    fi
  elif [ "$2" = DEGRADED ]; then
    if [ "$OUT_START" = 0 ]; then
      if [ "$OUT_REC" = 0 ] || [ $(($1 - OUT_REC)) -gt 600 ]; then OUT_LEVEL=0; OUT_KICK=0; fi
      OUT_START=$4; OUT_REC=0
    fi
    OUT_OK=0; OUT_WHY=${5:--}
    [ "$1" -lt "$(outage_due)" ] || due=0
  elif [ "$3" = STOPPED ]; then
    case "$(get_phase)" in starting|connecting|reconnecting) : ;; *) outage_clear; return 1 ;; esac
  else OUT_OK=0; fi
  outage_save
  return $due
}
# Ask the supervisor for a fallback proxy when the only fault is missing internet access and the kill switch is a fallback proxy. $1=reason. A failing extra URL does not count: usually that is one single site
egress_bad_note() {
  [[ "$1" =~ ^no-egress\(public:[^,]*\)$ ]] && [ "${ST_MODE:-}" = netns ] && grep -qx 'KILL_SWITCH=proxy' "$STATE_FILE" 2>/dev/null || return 0
  egress_bad_write "$1"
}
egress_bad_write() { ( umask 077; printf '%s %s\n' "$(now_s)" "$1" > "$EGRESS_BAD.tmp" ) 2>/dev/null && mv -f "$EGRESS_BAD.tmp" "$EGRESS_BAD"; }
outage_kicked() { OUT_LEVEL=$((OUT_LEVEL+1)); OUT_KICK=$1; outage_save; }
# For the status pages: one line when logged in but no traffic gets through; returns 1 otherwise. $1=inserted before the parenthesis (line break for narrow screens, optional)
# Only while the VPN is up and the watch service runs: during a reconnect nothing is logged in, and once the watch service stops the outage record it left is out of date
egress_line() {
  local what="the internet cannot be reached" now d more=""
  [ "$(get_phase)" = up ] && systemctl is-active --quiet "$SVC_WATCH" 2>/dev/null || return 1
  [ -f "$STATE_FILE" ] && outage_load && [ "$OUT_START" -gt 0 ] || return 1
  case "$OUT_WHY" in "no-egress(extra"*) what="the extra probe URL cannot be reached" ;; no-egress*) : ;; *) return 1 ;; esac
  now=$(now_s); d=$(( $(outage_due) - now )); [ $d -ge 0 ] || d=0
  if [ "${CFG[AUTO_RECONNECT]}" = on ]; then
    if [ "$OUT_LEVEL" -gt 0 ]; then more=", reconnect ${OUT_LEVEL} done, next in about $(fmt_dur $d)"; else more=", reconnecting in about $(fmt_dur $d)"; fi
  fi
  echo "Logged in, but ${what} ${1:-}(for $(fmt_dur $((now - OUT_START)))${more})"
}

# For the status pages: one sentence while a fallback proxy is in use because the VPN has no internet access. It replaces "Fallback: using" and "Logged in, but ..."; returns 1 otherwise.
# While the VPN is back but not switched to yet, the sentence differs and FB_LINE_OK=1. The result is in FB_LINE. $1=inserted at the line break
FB_LINE=""; FB_LINE_OK=0
fb_line() {
  local s="" n="" why="" ok="" d="?"; FB_LINE=""; FB_LINE_OK=0
  { read -r s _ n; read -r why; read -r ok; } 2>/dev/null < "$FB_STATE_FILE" || true
  [ "$why" = egress ] || return 1
  if [[ "$s" =~ ^[0-9]+$ ]]; then d=$(fmt_dur $(( $(now_s) - s ))); fi
  if [ "$ok" = confirm ]; then FB_LINE_OK=1; FB_LINE="VPN is back, checking stability;${1:-}still on fallback proxy: $n"
  else FB_LINE="No internet; on fallback proxy:${1:-}$n (for $d)"; fi
}

# ---------------- Notifications ----------------
# Run the notify command once and wait for it. $1=event $2=message. Returns its exit code; it is aborted after 20 seconds, then returns 124 with NT_TIMEOUT=1.
# Both the watcher and ocm notify test use this, with exactly the same environment: cleared except for a few fixed values. Otherwise a command could work in the terminal but not in the background.
# The command is passed in an environment variable, never in process arguments; its children do not see that variable
NT_TIMEOUT=0
notify_exec() {
  local _NT_P _NT_R=0 _NT_T; _NT_T=$(up_s); NT_TIMEOUT=0
  ( cd / || exit 1; umask 022
    _NT_C=${CFG[NOTIFY_CMD]} _NT_H=$(hostname 2>/dev/null)
    # A local variable hides an exported one of the same name, which only shows after the local is unset: so do several passes
    for _NT_I in 1 2 3 4 5; do for _NT_V in $(compgen -e); do case "$_NT_V" in _NT_*) ;; *) unset "$_NT_V" 2>/dev/null || true ;; esac; done; done
    for _NT_V in $(compgen -A function); do unset -f "$_NT_V" 2>/dev/null || true; done
    export -n SHELLOPTS BASHOPTS
    export HOME=/root PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin LANG=C.UTF-8
    export OCM_EVENT="$1" OCM_TITLE="ocm notification" OCM_MESSAGE="$2" OCM_HOST="$_NT_H" OCM_NOTIFY_RUN="$_NT_C"
    # shellcheck disable=SC2016
    exec timeout -k 5 20 bash -c 'c=$OCM_NOTIFY_RUN; unset OCM_NOTIFY_RUN; eval "$c"' ) </dev/null >/dev/null 2>&1 &
  _NT_P=$!; wait "$_NT_P" 2>/dev/null || _NT_R=$?
  # Children that ignore TERM outlive timeout: kill the whole group once more
  if { [ $_NT_R = 124 ] || [ $_NT_R = 137 ]; } && [ $(( $(up_s) - _NT_T )) -ge 19 ]; then NT_TIMEOUT=1; _NT_R=124; kill -KILL -- "-$_NT_P" 2>/dev/null || true; fi
  return $_NT_R
}
_notify_watch_note() {
  case "$1" in NOTIFY_CMD|WATCH) ;; *) return 0 ;; esac
  [ -z "${CFG[NOTIFY_CMD]}" ] || [ "${CFG[WATCH]}" = on ] || log_warn "The diagnostic log is off, no notifications will be sent."
}
cmd_notify() {
  [ $# = 1 ] && [ "$1" = test ] || { log_err "Usage: ocm notify test"; return 2; }
  check_root; settings_load
  local rc=0
  [ -n "${CFG[NOTIFY_CMD]}" ] || { log_err "No notify command is set."; return 1; }
  notify_exec test "ocm: this is a test notification" || rc=$?
  ev "NOTIFY event=test rc=$rc"
  if [ $rc = 0 ]; then log "The notify command succeeded. If nothing arrived, check the address and token in it."; return 0; fi
  if [ $NT_TIMEOUT = 1 ]; then log_err "The notify command did not finish within 20 seconds and was aborted."
  else log_err "The notify command failed (exit code $rc). Run it in a terminal to see the error."; fi
  return 1
}

# When to notify. Only the watcher writes this state; it is kept on disk so that a watcher restart neither repeats nor loses a notification. Times are seconds since boot.
# START outage start (0 = no outage)  SENT whether this outage was tried  STOP the stop phase already handled (whole line)  RP run.conf time seen  HOLD since when the phase is stopped
# DONE kinds of stop (phase names) already sent; the same kind is not repeated until a confirmed recovery, a start in a terminal, or a reboot
# PE/PM/PK/PAT/PN pending event, message, kind of stop, when to send, tries so far. Only one is kept, a newer one replaces it
NF_FILE="$WATCH_LIB/notify-state"
NF_START=0; NF_SENT=0; NF_STOP=""; NF_RP=0; NF_HOLD=0; NF_DONE=""; NF_PE=""; NF_PM=""; NF_PK=""; NF_PAT=0; NF_PN=0
NF_NEW=0; NF_OK=0; NF_OKAT=0; NF_PID=""; NF_RUN=""; NF_RUNK=""; NF_SAVED=""; NF_LINE=""; NF_PH=""
nf_boot() { cat /proc/sys/kernel/random/boot_id 2>/dev/null; }
nf_clear() { NF_START=0; NF_SENT=0; NF_HOLD=0; NF_OK=0; nf_drop; }
nf_forget() { NF_DONE=""; NF_RUNK=""; }
nf_drop() { NF_PE=""; NF_PM=""; NF_PK=""; NF_PAT=0; NF_PN=0; }
nf_load() {
  local l k v boot="" bad=0
  nf_clear; nf_forget; NF_STOP=""; NF_RP=0; NF_NEW=0; NF_SAVED=""
  # The file never existed = just upgraded: the current stop phase is old news
  [ -e "$NF_FILE" ] || { NF_NEW=1; return 0; }
  while IFS= read -r l; do
    k=${l%%=*}; v=${l#*=}
    case "$k" in
      BOOT) boot=$v ;; STOP) NF_STOP=$v ;; PE) NF_PE=$v ;; PM) NF_PM=$v ;; PK) NF_PK=$v ;; DONE) NF_DONE=$v ;;
      START|SENT|RP|HOLD|PAT|PN) [[ "$v" =~ ^[0-9]{1,12}$ ]] || { bad=1; continue; }; printf -v "NF_$k" '%s' "$v" ;;
      *) bad=1 ;;
    esac
  done 2>/dev/null < "$NF_FILE"
  # The machine was rebooted, or the file is damaged: treat it as empty
  if [ $bad = 1 ] || [ -z "$boot" ] || [ "$boot" != "$(nf_boot)" ]; then nf_clear; nf_forget; NF_STOP=""; NF_RP=0; fi
  [ "$NF_PN" -lt 3 ] || nf_drop
}
nf_save() {
  local s; printf -v s 'BOOT=%s\nSTART=%s\nSENT=%s\nSTOP=%s\nRP=%s\nHOLD=%s\nDONE=%s\nPE=%s\nPM=%s\nPK=%s\nPAT=%s\nPN=%s' "$(nf_boot)" "$NF_START" "$NF_SENT" "$NF_STOP" "$NF_RP" "$NF_HOLD" "$NF_DONE" "$NF_PE" "$NF_PM" "$NF_PK" "$NF_PAT" "$NF_PN"
  [ "$s" != "$NF_SAVED" ] || return 0
  ( umask 077; printf '%s\n' "$s" > "$NF_FILE.tmp" ) 2>/dev/null && mv -f "$NF_FILE.tmp" "$NF_FILE" && NF_SAVED=$s
  return 0
}
nf_queue() { nf_drop; [ -n "${CFG[NOTIFY_CMD]}" ] || return 0; NF_PE=$1; NF_PM=$2; NF_PK=${3:-}; NF_PAT=$(up_s); }
nf_after() { local n; n=$(_dur_to_s "${CFG[NOTIFY_AFTER]}") || n=600; [ "$n" -ge "$NOTIFY_AFTER_MIN" ] || n=$NOTIFY_AFTER_MIN; echo "$n"; }
nf_why() {
  local w="tunnel or proxy problem"
  # While the phase is not up, a running process is only trying to connect and has not logged in
  if [ "$S_OCPID" = "-" ] || [ "$NF_PH" != up ]; then w="cannot connect to the VPN"
  elif [ "$CAND" = FALLBACK ]; then w="the proxy is not using the VPN"
  else case "$REASON" in "no-egress(extra"*) w="the extra probe URL is unreachable" ;; no-egress*) w="logged in, but no internet access" ;; esac; fi
  [ ! -f "$FB_STATE_FILE" ] || w="$w, using the fallback proxy"
  echo "$w"
}
# Stop events. $1=the phase line $2=whether this run was started in a terminal (1/0)
nf_stop_event() {
  local ph at note w seen=0; read -r ph at note <<<"$1"
  case " $NF_DONE " in *" $ph "*) return 0 ;; esac
  # Started in a terminal and failed within 120 seconds: the user has already seen it on screen
  if [ "$2" = 1 ] && [[ "$at" =~ ^[0-9]+$ ]] && [ $((at - NF_RP)) -le 120 ]; then seen=1; fi
  case "$ph" in
    # Sent if it had connected before: the screen said the VPN was connected
    stopped:no-reconnect) if [ $seen = 1 ] && [ "$note" = never-up ]; then return 0; fi
      nf_queue outage "ocm: VPN disconnected, the current settings do not reconnect" "$ph"; return 0 ;;
    failed:*) [ $seen = 0 ] || return 0 ;;
    *) return 0 ;;
  esac
  case "${ph#failed:}" in
    auth) nf_queue auth "ocm: username or password rejected, reconnecting stopped" "$ph"; return 0 ;;
    account) w="cannot read the account" ;;
    netns) w="cannot create the network namespace" ;;
    kill-switch) w="cannot set up the kill switch" ;;
    routes) w="cannot set up the SSH protection routes" ;;
    proxy) w="cannot start the proxy" ;;
    *) w=${ph#failed:} ;;
  esac
  nf_queue start-failed "ocm: automatic connection failed ($w)" "$ph"
}
# Track the phase and restarts. Called on every sample and every WATCH_STEP seconds in between: when idle a sample is taken only every 120 seconds, which could miss a stop
nf_track() {
  local rp h; NF_LINE=""; IFS= read -r NF_LINE 2>/dev/null < "$PHASE_FILE" || true; NF_PH=${NF_LINE%% *}
  rp=$(stat -c %Y "$RUN_PROFILE" 2>/dev/null || echo 0)
  if [ $NF_NEW = 1 ]; then NF_NEW=0; NF_RP=$rp; case "$NF_PH" in failed:*|stopped:*) NF_STOP=$NF_LINE ;; esac; fi
  # The user started it again in a terminal: start over. Starts by cron or systemd do not clear anything
  if [ "$rp" != "$NF_RP" ]; then NF_RP=$rp; if nf_tty; then nf_clear; nf_forget; fi; fi
  case "$NF_PH" in
    # Stopped by hand: send nothing. A restart passes through this phase too, so only pause at first and clear after 60 seconds
    stopped) h=$NF_HOLD; [ "$h" != 0 ] || h=$(up_s); NF_HOLD=$h
      if [ $(( $(up_s) - h )) -ge 60 ]; then nf_clear; NF_HOLD=$h; fi ;;
    ""|stopping) ;;
    *) if [ "$NF_HOLD" != 0 ]; then if [ $(( $(up_s) - NF_HOLD )) -ge 60 ]; then nf_clear; fi; NF_HOLD=0; fi ;;
  esac
}
nf_tty() { grep -qx '#TTY=1' "$RUN_PROFILE" 2>/dev/null; }
notify_tick() { nf_track; nf_save; notify_pump; }
# Called once per sample. $1=current status
notify_step() {
  local now tty=0; now=$(up_s); nf_track
  case "$NF_PH" in
    failed:*|stopped:*) if [ "$NF_LINE" != "$NF_STOP" ]; then
        NF_STOP=$NF_LINE; nf_clear; if nf_tty; then tty=1; fi; nf_stop_event "$NF_LINE" $tty; fi ;;
    ""|stopping|stopped) NF_OK=0 ;;
    *) if [ "$CAND" = UP ]; then nf_up "$now"
       else NF_OK=0; [ "$1" = UP ] || nf_bad "$now"; fi ;;
  esac
  nf_save; notify_pump
}
# Recovered = 2 good samples in a row and no fallback proxy in use. Sent whenever the outage notification was tried (successful or not); an untried one is dropped
nf_up() {
  if [ -f "$FB_STATE_FILE" ]; then NF_OK=0; return 0; fi
  [ $NF_OK -ge 2 ] || NF_OK=$((NF_OK+1)); [ $NF_OK != 1 ] || NF_OKAT=$1
  [ $NF_OK -ge 2 ] || return 0
  nf_forget; [ "$NF_START" != 0 ] || return 0
  if [ "$NF_SENT" = 1 ]; then nf_queue recovered "ocm: VPN is back, this outage lasted $(fmt_dur $((NF_OKAT - NF_START)))"
  elif [ "$NF_PE" = outage ]; then nf_drop; fi
  NF_START=0; NF_SENT=0
}
nf_bad() {
  [ "$NF_START" != 0 ] || NF_START=$1
  [ "$NF_SENT" = 0 ] && [ "$NF_PE" != outage ] && [ $(($1 - NF_START)) -ge "$(nf_after)" ] || return 0
  nf_queue outage "ocm: VPN has been down for over $(fmt_dur $(($1 - NF_START))) ($(nf_why))"
}
# Collect the result and send when due. The command runs in the background and does not delay sampling; also called every WATCH_STEP seconds between samples. After a failure it is retried after 60 seconds, 3 tries in all
notify_pump() {
  local rc=0
  if [ -n "$NF_PID" ]; then
    if kill -0 "$NF_PID" 2>/dev/null; then return 0; fi
    wait "$NF_PID" 2>/dev/null || rc=$?
    ev "NOTIFY event=$NF_RUN rc=$rc"; NF_PID=""
    if [ $rc = 0 ] && [ -n "$NF_RUNK" ]; then NF_DONE="${NF_DONE:+$NF_DONE }$NF_RUNK"; nf_save; fi
    # If a newer event arrived meanwhile, PN is back at zero: this result does not belong to it
    if [ "$NF_PN" -gt 0 ]; then if [ $rc = 0 ] || [ "$NF_PN" -ge 3 ]; then nf_drop; else NF_PAT=$(( $(up_s) + 60 )); fi; nf_save; fi
  fi
  [ -n "$NF_PE" ] && [ "$NF_HOLD" = 0 ] && [ "$(up_s)" -ge "$NF_PAT" ] || return 0
  [ "$NF_PH" != stopping ] || return 0
  if [ -z "${CFG[NOTIFY_CMD]}" ] || { [ -n "$NF_PK" ] && [[ " $NF_DONE " == *" $NF_PK "* ]]; }; then nf_drop; nf_save; return 0; fi
  # Record the try before running: if interrupted, sending twice is better than losing it
  NF_PN=$((NF_PN+1)); NF_PAT=$(( $(up_s) + 60 )); if [ "$NF_PE" = outage ] && [ "$NF_START" != 0 ]; then NF_SENT=1; fi
  nf_save; NF_RUN=$NF_PE; NF_RUNK=$NF_PK
  notify_exec "$NF_PE" "$NF_PM" & NF_PID=$!
}
# Do not sample later than the moment a notification becomes due. $1=planned wait in seconds
notify_nap() {
  local r
  if [ -n "${CFG[NOTIFY_CMD]}" ] && [ "$NF_START" != 0 ] && [ "$NF_SENT" = 0 ] && [ -z "$NF_PE" ]; then
    r=$(( NF_START + $(nf_after) - $(up_s) )); if [ $r -gt 0 ] && [ $r -lt "$1" ]; then echo $r; return 0; fi
  fi
  echo "$1"
}

# ---------------- Main loop ----------------
_watch_loop() {
  watch_dirs
  trap 'ev "WATCH stop pid=$$ (signal)"; exit 0' TERM INT
  ev "WATCH start v$VERSION pid=$$ interval=${INTERVAL}s fast=${FAST_INTERVAL}s/${FAST_WINDOW}s probe=$PROBE_URL"

  local status="" since=0 hs=0 rp=0 fast_until=0 last_hb=0 t0 dt nap now bad_start=0 bad_since=0 bad_from=""
  status="INIT"; since=$(now_s); last_hb=$since; hs=$since
  outage_load || true; nf_load
  FORCE_EGRESS=1
  local cs cfg_at; cfg_at=$(cfg_stamp)
  while :; do
    t0=$(now_s)
    cs=$(cfg_stamp); [ "$cs" = "$cfg_at" ] || { watch_reload_cfg; cfg_at=$cs; }   # settings changed: re-read right away, so a new egress check applies to this very sample
    sample
    FORCE_EGRESS=0
    now=$S_E

    # --- Session timeline milestones: log one when the session age crosses AGE_MARKS (within the same openconnect process) ---
    if [ "$S_OCPID" != "-" ] && [[ "$S_OCAGE" =~ ^[0-9]+$ ]]; then
      local pa=${PREV[ocage]:-} m
      if [ "${PREV[ocagepid]:-}" = "$S_OCPID" ] && [[ "$pa" =~ ^[0-9]+$ ]]; then
        for m in $AGE_MARKS; do
          if [ "$pa" -lt "$m" ] && [ "$S_OCAGE" -ge "$m" ]; then
            ev "SESSION age_mark=$(fmt_dur $m) age=$S_OCAGE pid=$S_OCPID status=$status cand=$CAND socks=$S_SOCKS/${S_SOCKSMS}ms tping=$S_TPING rx=$S_RX tx=$S_TX started=$(date -d "@$OC_START" '+%F %T')"
          fi
        done
      fi
      PREV[ocage]=$S_OCAGE; PREV[ocagepid]=$S_OCPID
    fi

    # --- Field change events (no need to wait for a state transition) ---
    local chg="" k v
    for k in OCPID:"$S_OCPID" TUNIP:"$S_TUNIP" GWIP:"$S_GWIP" NAT:"$S_NAT" FWD:"$S_FWD" VETH:"$S_VETH" MODE:"${ST_MODE:--}" PROTO:"${ST_PROTO:--}"; do
      v=${k#*:}; k=${k%%:*}
      if [ -n "${PREV[$k]+x}" ] && [ "${PREV[$k]}" != "$v" ]; then chg="${chg} ${k}:${PREV[$k]}->${v}"; fi
      PREV[$k]=$v
    done
    if [ "$S_EG" != "-" ] && [ "$S_EG" != FAIL ]; then
      [ -n "${PREV[EG]+x}" ] && [ "${PREV[EG]}" != "$S_EG" ] && chg="${chg} EGRESS:${PREV[EG]}->${S_EG}"
      PREV[EG]=$S_EG
    fi
    # Gateway reachability flips are logged separately too (to tell "school gateway down/route broken" from "local problem")
    local gwok=1; [ "$S_GWTCP" = FAIL ] && gwok=0; [ "$S_GWIP" = DNSFAIL ] && gwok=0
    [ -n "${PREV[GWOK]+x}" ] && [ "${PREV[GWOK]}" != "$gwok" ] && chg="${chg} GW_REACH:${PREV[GWOK]}->${gwok}(tcp=${S_GWTCP},ping=${S_GWPING})"
    PREV[GWOK]=$gwok
    [ -n "$chg" ] && ev "CHANGE${chg}"

    # --- State transitions (UP->DEGRADED needs consecutive confirmation, others take effect immediately) ---
    local new=$CAND
    # Trouble in a session that has already been UP is a "runtime anomaly"; it must not be classed as STARTING just because the process is young
    [ "$new" = STARTING ] && [ "$status" = UP ] && [ "$ST_HAVE" = 1 ] && new=DEGRADED
    if [ "$new" = DEGRADED ] && [ "$status" = UP ]; then
      BAD_STREAK=$((BAD_STREAK+1))
      if [ $BAD_STREAK -lt "$BAD_CONFIRM" ]; then
        new=UP
        fast_until=$((now + FAST_WINDOW))
        ev "WARN single anomaly pending confirmation (${BAD_STREAK}/${BAD_CONFIRM}): ${REASON}"
        [ $BAD_STREAK -eq 1 ] && bad_start=$now
      fi
    else
      [ "$new" = UP ] && BAD_STREAK=0
    fi

    # Stopped and started again before a stopped sample was taken: same status, but a new session. Settle the previous one and count the reported duration (hs) from the new session; since, used by soft reconnects, stays as is
    rp=$(stat -c %Y "$RUN_PROFILE" 2>/dev/null || echo 0)
    if [ "$rp" -gt "$hs" ] && [ "$rp" -le "$now" ] && [ "$status" != INIT ] && [ "$status" != STOPPED ]; then
      ev "STATUS from=$status to=$status heal=0 held=$((rp - hs)) held_h=$(fmt_dur $((rp - hs))) reason=new-session oc=$S_OCPID"; hs=$rp
    fi
    if [ "$new" != "$status" ]; then
      local held=$((now - hs)) heal=0
      # State changes while the supervisor is reconnecting do not count as a manual stop
      case "$(get_phase)" in reconnecting|connecting) heal=1;; esac
      ev "STATUS from=$status to=$new heal=$heal held=$held held_h=$(fmt_dur $held) session_age=$S_SESS session_age_h=$(fmt_dur "$S_SESS") session_pid=${OC_START_PID:--} reason=${REASON:-ok} oc=$S_OCPID tun=$S_TUN/$S_TUNST socks=$S_SOCKS gwtcp=$S_GWTCP"
      case "$new" in
        DOWN|DEGRADED|FALLBACK|UNMANAGED)
          fast_until=$((now + FAST_WINDOW)); FORCE_EGRESS=1
          # Put openconnect's last few lines straight into the events, so the cause is visible at a glance without digging through files
          tail -n 6 "$OCLOG" 2>/dev/null | while IFS= read -r l; do ev "OCLAST $l"; done
          ;;
      esac
      # Outage timing: counted from "first entering an abnormal state"; transitional states like STARTING in between do not interrupt it
      if [[ "$new" =~ ^(DOWN|DEGRADED|FALLBACK|UNMANAGED)$ ]] && [ "$bad_since" = 0 ]; then bad_since=$now; bad_from=$status; fi
      if [ "$new" = UP ] && [ "$bad_since" != 0 ]; then
        ev "RECOVERED outage=$((now - bad_since)) outage_h=$(fmt_dur $((now - bad_since))) (since leaving $bad_from)"
        bad_since=0
      fi
      [ "$new" = STOPPED ] && { [ "$heal" = 1 ] || bad_since=0; OC_START=0; OC_START_PID=""; }
      # Leaving UP or entering an abnormal state: save a snapshot (in the background so sampling is not slowed; at most one per minute, except DOWN)
      if { [ "$status" = UP ] || [[ "$new" =~ ^(DOWN|DEGRADED|FALLBACK|UNMANAGED)$ ]]; } && [ "$status" != INIT ]; then
        if [ "$new" = DOWN ] || [ $((now - LAST_SNAP)) -ge 60 ]; then
          LAST_SNAP=$now
          ( sleep 2; f=$(snapshot "${status}-to-${new}"); ev "INCIDENT saved $f" ) &
        fi
      fi
      status=$new; since=$now; hs=$now
    fi

    # --- Soft reconnect: openconnect is still alive, but the proxy keeps failing / egress fell back to the host ---
    # DEGRADED waits grow (see outage_step); FALLBACK (egress is this host) is still handled after 20 seconds, at least 120 seconds apart
    local due=0 want="" req=""
    [ $BAD_STREAK -ge "$BAD_CONFIRM" ] || bad_start=$now
    # The user ran ocm start / restart during the outage: start over
    [ $((OUT_START + OUT_REC)) = 0 ] || [ "$rp" -le $((OUT_START + OUT_REC)) ] || outage_clear
    outage_step "$now" "$status" "$CAND" "$bad_start" "$REASON" && due=1
    if [ "${CFG[AUTO_RECONNECT]}" = on ] && [ "$S_OCPID" != "-" ] && [ "$(get_phase)" = up ] && svc_active; then
      if [ $due = 1 ]; then outage_kicked "$now"; req=pace; want="degraded-$((now - OUT_START))s:${REASON} n=$OUT_LEVEL next=$(fmt_dur $(( $(outage_due) - now )))"
      elif [ "$status" = FALLBACK ] && [ $((now - since)) -ge 20 ] && [ $((now - LAST_KICK)) -ge 120 ]; then LAST_KICK=$now; req=fallback; want="fallback:${REASON}"; fi
      if [ -n "$want" ]; then
        [ "$req" != pace ] || egress_bad_note "$REASON"
        printf '%s %s\n' "$req" "$want" > "$RESTART_REQ"; kill -TERM "$S_OCPID" 2>/dev/null
        ev "WATCH restart-request reason=$want pid=$S_OCPID"
      fi
    fi

    # --- Write sample ---
    [ "$LOW_DISK" = 0 ] && printf '%s\n' "$LINE" >> "$SAMPLES" 2>/dev/null
    notify_step "$status"
    printf '%s %s %s\n' "$status" "$hs" "$LINE" > "$WATCH_LIB/current" 2>/dev/null

    # --- Heartbeat, rotation, disk, follow-up process care ---
    if [ $((now - last_hb)) -ge "$HEARTBEAT_EVERY" ]; then
      ev "HEARTBEAT status=$status for=$(fmt_dur $((now - hs))) samples=$(stat -c%s "$SAMPLES" 2>/dev/null)B"
      last_hb=$now
    fi
    rotate_file "$SAMPLES" "$KEEP_SAMPLES"
    rotate_file "$EVENTS" "$KEEP_EVENTS"
    rotate_file "$OCLOG" "$KEEP_OCLOG"
    [ $((TICK % 10)) -eq 1 ] && disk_guard
    [ $((TICK % 20)) -eq 0 ] && watch_reload_cfg

    local inwin=0
    [[ "$S_OCAGE" =~ ^[0-9]+$ ]] && [ "$S_OCAGE" -ge "$AGE_WATCH_FROM" ] && [ "$S_OCAGE" -le "$AGE_WATCH_TO" ] && inwin=1
    if [ "$now" -lt "$fast_until" ] || [ $inwin = 1 ]; then nap=$FAST_INTERVAL
    elif [ "$status" = STOPPED ]; then nap=$IDLE_INTERVAL
    else nap=$INTERVAL; fi
    nap=$(notify_nap $nap); dt=$(( $(now_s) - t0 )); nap=$((nap - dt)); [ $nap -lt 1 ] && nap=1
    # Between two samples, every WATCH_STEP seconds do an ultra-light liveness check (no network requests):
    #   a session appearing/disappearing or the openconnect process exiting -> sample early right away, so the disconnect time is accurate to about 5 seconds.
    local end=$(( $(now_s) + nap )) left step
    while :; do
      left=$(( end - $(now_s) )); [ $left -le 0 ] && break
      step=$WATCH_STEP; [ $left -lt $step ] && step=$left
      sleep "$step" & wait $!
      notify_tick
      if [ "$status" = STOPPED ]; then
        { [ -f "$STATE_FILE" ] || pgrep -x openconnect >/dev/null 2>&1; } && break
      else
        [ -f "$STATE_FILE" ] || break
        [ "$S_OCPID" != "-" ] && ! kill -0 "$S_OCPID" 2>/dev/null && break
        [ "$S_OCPID" = "-" ] && [ -r "$PID_FILE" ] && break
      fi
    done
  done
}

# ---------------- Report ----------------
cmd_report() {
  local days="" full=0 rc=0 srs a
  for a in "$@"; do
    if [ "$a" = --full ]; then full=1
    elif [ -z "$days" ] && [[ "$a" =~ ^[0-9]{1,5}$ ]]; then days=$((10#$a))
    else log_err "Usage: ocm log report [days] [--full]"; return 2; fi
  done
  days=${days:-7}; settings_load; srs=$(_dur_to_s "${CFG[SESSION_RESTART]}" || echo 0)
  local cutoff=$(( $(now_s) - days*86400 ))
  [ $full = 0 ] || echo "== ocm diagnostic report: last ${days} days (since $(date -d "@$cutoff" '+%F %T')) =="
  # Every segment needs || true: the foreground runs with set -e + pipefail, and without rotated files a failing ls would make the whole subshell exit early, skipping the cat
  { { ls -1 "$EVENTS".*.gz 2>/dev/null | sort | xargs -r zcat 2>/dev/null; } || true; cat "$EVENTS" 2>/dev/null || true; } \
  | awk -v cut="$cutoff" -v nowe="$(now_s)" -v slo="$AGE_SUSPECT_LO" -v shi="$AGE_SUSPECT_HI" -v full="$full" -v days="$days" -v srs="$srs" '
    function kv(k,   i,a){ for(i=2;i<=NF;i++){ if(index($i,k"=")==1){ return substr($i,length(k)+2) } } return "" }
    function dur(s,  d,h,m){ d=int(s/86400); h=int((s%86400)/3600); m=int((s%3600)/60); if(d>0) return sprintf("%dd%02dh%02dm",d,h,m); if(h>0) return sprintf("%dh%02dm",h,m); if(m>0) return sprintf("%dm%02ds",m,s%60); return sprintf("%ds",s) }
    # cause of outage i: for a process exit, the exit class of openconnect; otherwise the verdict at that moment
    function cause(i) {
      if (tt[i]=="DOWN") {
        if (ek[i]=="auth") return "login rejected"
        if (ek[i]=="server-terminated") return "ended by server"
        if (ek[i]=="session-expired") return "session expired"
        return gwf[i] ? "gateway down" : "network drop"
      }
      if (gw0[i]) return "gateway down"
      if (y0[i] ~ /^no-egress\(extra/) return "extra URL down"
      if (y0[i] ~ /^no-egress/) return "no internet"
      if (tt[i]=="FALLBACK") return "proxy bypassed VPN"
      return "tunnel/proxy fault"
    }
    function st_name(s) { return s=="UP"?"connected":s=="STOPPED"?"stopped":s=="DOWN"?"disconnected":s=="STARTING"?"starting":s=="FALLBACK"?"proxy bypasses the VPN":s=="DEGRADED"?"logged in, no traffic":s }
    # display width: wide characters count 2 (awk may count bytes or characters)
    function wid(s,  t) { t=s; gsub(/[ -~]/, "", t); return length(s)-length(t)+length(t)*2/length("→") }
    # how many list entries to keep: the full report uses its own number (0 = all), the default format 10
    function from1(n, m) { if (!full) m=10; return (m>0 && n>m) ? n-m+1 : 1 }
    function more(n, m) { if (!full && n>10) printf "  %d in total, latest 10 shown.\n  %s: ocm log report %d --full\n", n, (m?"More":"All"), days }
    { e=kv("e")+0 }
    $3=="STATUS" {
      from=kv("from"); to=kv("to"); held=kv("held")+0
      if (e>=cut) {
        st=(e-held<cut)? cut : e-held
        if (from!="INIT") tm[from]+= (e-st)
        # Consecutive abnormal states (DOWN->STARTING->DEGRADED...) are merged into one outage, with the reasons concatenated in order
        if (to ~ /^(DOWN|DEGRADED|FALLBACK|UNMANAGED)$/) {
          if (open>0) { why[open]=why[open] " ; " to ":" kv("reason") }
          else { n++; ts[n]=$1; fr[n]=from; tt[n]=to; why[n]=kv("reason") ((plpid!="" && kv("session_pid")==plpid) ? " [planned restart]" : ""); hf[n]=held; be[n]=e; sa[n]=kv("session_age"); open=n; y0[n]=kv("reason"); pl[n]=(plpid!="" && kv("session_pid")==plpid); gw0[n]=gwbad; if (xk!="" && e-xe<=60) ek[n]=xk; xk="" }
          if (gwbad || kv("gwtcp")=="FAIL") gwf[open]=1; if (kv("gwtcp")=="FAIL" && why[open]==y0[open]) gw0[open]=1
        }
        if (to=="UP" && open>0) { rec[open]=e-be[open]; open=0 }
        if (to=="STOPPED" && open>0 && kv("heal")!="1") { rec[open]=-1; open=0 }
        # Session end timeline: how long the session had lasted at the moment it left UP (manual stops marked separately)
        # Only a real session end counts (process exit/egress fallback/stopped); DEGRADED is a brief in-session fault, counted separately
        if (from=="UP" && to=="DEGRADED") blips++
        if (from=="UP" && to!="UP" && to!="DEGRADED") {
          a=kv("session_age")
          if (a ~ /^[0-9]+$/) {
            se++; se_ts[se]=$1; se_to[se]=to; se_age[se]=a+0; se_why[se]=kv("reason")
            se_man[se]=(md>0 && e-md<=60) ? 1 : 0
            se_pl[se]=(!se_man[se] && plpid!="" && kv("session_pid")==plpid) ? 1 : 0
            if (!se_man[se] && !se_pl[se] && a+0>=slo && a+0<=shi) near2h++
            if (!se_man[se] && !se_pl[se]) unplanned++
          }
        }
      }
      last_to=to; last_e=e
    }
    # State is unknown while the logger itself is down: on a normal stop, settle up to the stop time; on an abnormal exit (no stop line) do not count
    ($3=="SENTINEL" || $3=="WATCH") && $4=="stop" { if (last_to!="" && e>=cut) { st=(last_e<cut)?cut:last_e; if (last_to!="INIT") tm[last_to]+=e-st } ; last_to=""; last_e=0 }
    ($3=="SENTINEL" || $3=="WATCH") && $4=="start" { last_to=""; last_e=0; gwbad=0 }
    $3=="CHANGE" && / GW_REACH:/ { gwbad=(/ GW_REACH:1->0/) ? 1 : 0; if (gwbad && open>0) gwf[open]=1 }
    $3=="OC" && e>=cut {
      m=tolower($0)
      if (m ~ /dead peer|dpd/) c["DPD/peer lost"]++
      if (m ~ /reconnect/) c["reconnect"]++
      if (m ~ /terminat|session.*(end|expir)|expired/) c["session ended/expired"]++
      if (m ~ /esp/) c["ESP related"]++
      if (m ~ /fail|error|refused|denied|unauthor/) c["fail/error"]++
      if (m ~ /cancel|sigint|sigterm/) c["manual/signal exit"]++
      if (m ~ /establish/) c["tunnel established"]++
    }
    $3=="SUP" && e>=cut {
      if ($4=="exit") { sx++; sk[kv("kind")]++; if (kv("kind")!="watch-request") { if (open<=0) { xk=kv("kind"); xe=e } else if (ek[open]=="") ek[open]=kv("kind") } }
      if ($4=="up") { sup++; authstop=0 }
      if ($4=="stop") authstop=(kv("reason")=="failed:auth")
      if ($4=="paused" || $4=="rate-limited") ahP++
      if ($4=="fallback") { if ($5=="on") fbn++; else if ($5=="off") fbd+=kv("dur")+0; else if ($5=="unavailable") fbu++ }
      if ($4=="planned-restart" && $5 ~ /^session=/) { plc++; plpid=kv("pid") }
      if ($4 ~ /^(exit|up|paused|rate-limited|start|stop|child-died|fail|no-reconnect|fallback|planned-restart)$/) { ah++; ahs[ah]=$0 }
      next
    }
    $3=="WATCH" && $4=="restart-request" && e>=cut { wr++; ah++; ahs[ah]=$0; next }
    $3=="MARK" && $4=="AUTOHEAL" && e>=cut {
      ah++; ahs[ah]=$0
      if ($5=="trigger") ahT++
      if ($5 ~ /^result=ok/) ahOK++
      if ($5 ~ /^result=FAIL/) ahF++
      if ($5=="paused:" || $5=="rate-limited:") ahP++
      next
    }
    $3=="MARK" && e>=cut {
      if ($0 ~ /\[autoheal\]/) next
      mk++; mks[mk]=$0; if ($0 ~ /ocm-nc down|ocm stop|TEST:/) md=e
    }
    $3=="SESSION" && e>=cut { sm++; sms[sm]=$0 }
    $3=="CHANGE" && e>=cut { ch++; chs[ch]=$0 }
    END {
      if (last_to!="" && last_e>0) { st=(last_e<cut)?cut:last_e; tm[last_to]+= nowe-st }
      tot=0; for (k in tm) if (k!="STOPPED") tot+=tm[k]
      if (!full) {
        faults=n; for (i=1;i<=n;i++) { if ((i in rec) && rec[i]>best) best=rec[i]; if (pl[i]) { faults--; continue } last=i; w=cause(i); if (!(w in cn)) { cs++; cw[cs]=w } cn[w]++ }
        if (open>0 && !pl[open] && nowe-be[open]>best) best=nowe-be[open]
        got=0; for (k in tm) got=1
        if (!got && !n && !ah) { print "No records for this period."; exit 3 }
        printf "Last %d days\n", days
        if (last_to=="") print "Now     : unknown (watcher not recording)"
        else printf "Now     : %s (%s)\n", st_name(last_to), dur(nowe-last_e)
        if (!got) print "Online  : no samples"
        else if (tot<=0) print "Online  : stopped all the time"
        else printf "Online  : %.1f%% (time stopped not counted)\n", ("UP" in tm) ? 100*tm["UP"]/tot : 0
        printf "Drops   : %d", n
        if (n>faults) printf " (%d planned)", n-faults
        if (n) printf ", longest %s", dur(best)
        printf "\nReconn. : %d (planned %d, other %d)\n", sx, sk["planned"], sx-sk["planned"]
        if (faults>0) {
          # the 3 most frequent causes; wrapped when a line would exceed 44 columns
          ceg=cn["no internet"]; cgw=cn["gateway down"]; line="Causes  : "
          for (j=1;j<=3;j++) {
            m=0; for (i=1;i<=cs;i++) if (cn[cw[i]]>cn[cw[m]]+0) m=i
            if (!m) break
            w=sprintf("%s %d", cw[m], cn[cw[m]]); cn[cw[m]]=0
            if (j>1) { if (wid(line)+2+wid(w)>44) { print line ";"; line="          " } else line=line "; " }
            line=line w
          }
          print line
          printf "Latest  : %s, ", substr(ts[last],6,5) " " substr(ts[last],12,5)
          if (!(last in rec)) printf "still down (%s)\n", dur(nowe-be[last])
          else if (rec[last]<0) print "stopped before it recovered"
          else printf "lasted %s\n", dur(rec[last])
        }
        if (authstop) printf "Advice  : username or password rejected;\n          check it in [Manage VPN Accounts]\n"
        else if (faults>0 && ceg*2>=faults) printf "Advice  : mostly logged in but no internet;\n          run ocm doctor first\n"
        else if (faults>0 && cgw*2>=faults) printf "Advice  : mostly the VPN gateway is down;\n          a gateway or local network problem\n"
        else if (sk["server-terminated"]+sk["session-expired"]>=3 && !srs) printf "Advice  : the server ends sessions by time;\n          try [Planned restart] in Settings\n"
        else print "Advice  : nothing needs attention"
      } else {
      printf "Current status: %s (for %s)\n", (last_to==""?"unknown":last_to), (last_e>0?dur(nowe-last_e):"-")
      printf "Time in state:"
      for (k in tm) printf " %s=%s", k, dur(tm[k])
      if (tot>0 && ("UP" in tm)) printf "  | availability (excluding STOPPED) %.2f%%", 100*tm["UP"]/tot
      printf "\n"
      }
      printf "\nAnomalies/outages: %d\n", n
      for (i=from1(n,0);i<=n;i++) printf "  %s  %s→%s  session age %-10s recovered in %-12s reason %s\n", ts[i], fr[i], tt[i], (sa[i] ~ /^[0-9]+$/ ? dur(sa[i]+0) : "?"), (i in rec ? (rec[i]<0?"stopped":dur(rec[i])) : "not recovered yet"), why[i]
      more(n)
      printf "\nSession end timeline (time since auth when leaving UP; ≈2h = %s–%s):\n", dur(slo), dur(shi)
      if (!se) print "  (no session end records yet)"
      for (i=from1(se,0);i<=se;i++) printf "  %s  →%-9s session %-10s %s%s%s  %s\n", se_ts[i], se_to[i], dur(se_age[i]), (se_man[i]?"[manual] ":""), (se_pl[i]?"[planned] ":""), (!se_man[i] && !se_pl[i] && se_age[i]>=slo && se_age[i]<=shi ? "[≈2h!] " : ""), se_why[i]
      more(se)
      if (unplanned>0) printf "  %d non-manual ends, %d of them in the ≈2h window\n", unplanned, near2h
      if (plc>0) printf "  %d planned restarts (logged out and reconnected on purpose)\n", plc
      printf "  Brief in-session faults (DEGRADED, not disconnected): %d\n", blips
      printf "\nAuto reconnect: openconnect exited %d times", sx
      if (sx) { printf " ("; sep=""; for (k in sk) { printf "%s%s=%d", sep, k, sk[k]; sep=" " } printf ")" }
      printf ", back up %d times, soft reconnect requests %d, paused or rate-limited %d", sup, wr, ahP
      if (ahT) printf "; legacy autoheal triggered %d times (ok %d / failed %d)", ahT, ahOK, ahF
      printf " (last %d):\n", full?15:10
      if (!ah) print "  (none)"
      for (i=from1(ah,15); i<=ah; i++) print "  " ahs[i]
      more(ah,1)
      if (fbn || fbu) printf "Fallback proxy: engaged / switched %d times, total %s; all fallback proxies unreachable %d times\n", fbn, dur(fbd), fbu
      printf "\nSession milestones (last %d of %d):\n", full?12:10, sm
      for (i=from1(sm,12); i<=sm; i++) print "  " sms[i]
      more(sm,1)
      printf "\nopenconnect key message counts:\n"; nc=0
      for (k in c) { printf "  %-16s %d\n", k, c[k]; nc++ }
      if (!nc) print "  (none)"
      printf "\nField changes (last %d of %d):\n", full?15:10, ch
      for (i=from1(ch,15); i<=ch; i++) print "  " chs[i]
      more(ch,1)
      printf "\nManual marks (last 10 of %d):\n", mk
      for (i=from1(mk,10); i<=mk; i++) print "  " mks[i]
      more(mk,1)
    }' || rc=$?
  [ $rc != 3 ] || return 0
  echo
  echo "Recent incident snapshots:"; ls -1t "$INC_DIR"/*.txt 2>/dev/null | head -n 8 | sed 's/^/  /' || true
  echo
  echo "Dig deeper: grep -E 'STATUS|OC |CHANGE|INCIDENT' $EVENTS | tail -n 50"
  echo "            less $OCLOG    zcat -f $SAMPLES* | grep -v 'st=UP'"
}


# --- Scheduling & uninstall ---
# Keep a copy before writing crontab: the places below all use `... | crontab -`; if `crontab -l`
# returns empty for some reason (permissions, concurrent writes, command error), the whole crontab gets overwritten with nothing - on a production box that could
# be dozens of jobs. The backup is made only when crontab is non-empty, and failing to write it does not block what follows.
_CRON_BAK="/root/.oc_master-crontab.bak"
_backup_crontab() {
  # $1 = content to back up; defaults to the current crontab
  local cur=""
  if [ $# -gt 0 ]; then cur="$1"; else cur="$(crontab -l 2>/dev/null || true)"; fi
  [ -n "$cur" ] || return 0
  # crontab often contains passwords/tokens: the backup file uses 600, not 644 from the default umask
  if ( umask 077; printf '%s\n' "$cur" > "$_CRON_BAK" ) 2>/dev/null; then
    log_info "Backed up the current crontab to ${_CRON_BAK}"
  else
    log_warn "Failed to back up crontab (${_CRON_BAK} not writable), continuing."
  fi
  return 0
}

# Ask before uninstalling a dependency. The key difference:
#   installed by this script      -> default Y (the user installed it for this script)
#   already on the machine        -> warning + default N, so we do not delete something used for other purposes
# Returns 0 = user confirmed removal.
_ask_uninstall_dep() {
  local name="$1" desc="$2" ans=""
  if _dep_installed_by_us "$name"; then
    read -rp "Uninstall $name? ($desc, installed by this script) [Y/n]: " ans || ans=""
    [[ "$ans" =~ ^[nN]$ ]] && { log_info "Kept $name."; return 1; }
    return 0
  fi
  log_warn "$name was not installed by this script (you may have installed it yourself, or it has other uses)."
  read -rp "Are you sure you want to uninstall $name? [y/N]: " ans || ans=""
  if [[ "$ans" =~ ^[yY]$ ]]; then return 0; fi
  log_info "Kept $name."
  return 1
}

uninstall() {
  local y=""
  read -rp "⚠️  Are you sure you want to uninstall this script and all related configuration? [y/N]: " y || y=""
  [[ "$y" =~ ^[yY]$ ]] || { log_info "Cancelled"; exit 0; }
  log_info "Starting uninstall..."; stop_vpn
  uninstall_units; log "systemd units removed"
  local yl=""; read -rp "Also delete settings and diagnostic logs (${CONF_DIR}, ${LOG_DIR})? [y/N]: " yl || yl=""
  if [[ "$yl" =~ ^[yY]$ ]]; then rm -rf "$CONF_DIR" "$LOG_DIR" "$WATCH_LIB" "$RUN_DIR"; log "Settings and logs deleted"; else log_info "Kept ${CONF_DIR} and ${LOG_DIR}"; fi
  _backup_crontab
  crontab -l 2>/dev/null | grep -v "$SCRIPT_PATH" | crontab - 2>/dev/null || true; log "Scheduled tasks cleaned up"
  
  if command -v gost &>/dev/null; then
    if _ask_uninstall_dep gost "SOCKS5 server for Netns mode"; then
      # The official install.sh only knows the single --install argument and has no uninstall branch: passing --remove or similar
      # drops into the "choose a version" install menu (one interactive choice really reinstalls/upgrades it),
      # and when select fails non-interactively the old code still printed "uninstall attempted" - a lie.
      # gost is a single binary with no package manager record, so just delete the file.
      log_info "Uninstalling gost..."
      # Prefer stopping the one "started by this script" via the PID file: pkill -x gost matches the process name globally and would
      # also kill gost instances used for other purposes on the machine. So only when there is no PID record from this script and gost
      # really is still running do we ask, and let the user decide whether to kill all by name.
      local _gp=""
      if [ -f "$GOST_PID_FILE" ]; then
        _gp="$(cat "$GOST_PID_FILE" 2>/dev/null || echo "")"
        if [ -n "$_gp" ] && [ "$(cat /proc/${_gp}/comm 2>/dev/null)" = "gost" ]; then
          kill "$_gp" 2>/dev/null || true
        else
          _gp=""
        fi
      fi
      if [ -z "$_gp" ] && command -v pgrep &>/dev/null && pgrep -x gost >/dev/null 2>&1; then
        log_warn "Found a running gost process (not the one recorded by this script); it may be used for something else."
        local _gk=""
        read -rp "Kill all gost processes by name? [y/N]: " _gk || _gk=""
        [[ "$_gk" =~ ^[yY]$ ]] && { pkill -x gost 2>/dev/null || true; }
      fi
      rm -f "$(command -v gost 2>/dev/null)" 2>/dev/null || true
      if command -v gost &>/dev/null; then log_warn "Failed to uninstall gost, please delete it manually."
      else log "gost uninstalled."; fi
    fi
  fi
  
  if command -v socat &>/dev/null; then
    if _ask_uninstall_dep socat "port forwarding for Netns mode"; then
      if command -v apt-get &>/dev/null; then apt-get purge -y socat >/dev/null || true
      elif command -v yum &>/dev/null; then yum remove -y socat >/dev/null || true
      elif command -v dnf &>/dev/null; then dnf remove -y socat >/dev/null || true; fi
      if command -v socat &>/dev/null; then log_warn "Failed to uninstall socat, please remove it manually."
      else log "socat uninstalled."; fi
    fi
  fi

  log_warn "OpenConnect / ocproxy are common packages that other programs may also use; if unsure, choose N to keep them."
  read -rp "Uninstall the OpenConnect and ocproxy packages? [y/N]: " yn_oc || yn_oc=""
  if [[ "$yn_oc" =~ ^[yY]$ ]]; then
    if command -v apt-get &>/dev/null; then apt-get purge -y openconnect ocproxy >/dev/null || true
    elif command -v yum &>/dev/null; then yum remove -y openconnect ocproxy >/dev/null || true
    elif command -v dnf &>/dev/null; then dnf remove -y openconnect ocproxy >/dev/null || true; fi
    log "Attempted to uninstall OpenConnect/ocproxy."
  fi
  
  rm -f "$ACCOUNTS_FILE"; log "Accounts file deleted"
  # Old versions (the menu-10 era) may have left a forwarder preference file under /var/lib/oc-master; remove it too
  rm -f "$DEPS_MARK_FILE" "${DEPS_STATE_DIR}/forwarder"; rmdir "$DEPS_STATE_DIR" 2>/dev/null || true
  remove_shortcut
  log_info "Deleting script file: $SCRIPT_PATH"; rm -f "$SCRIPT_PATH"; log "Uninstall complete. Goodbye!"
}

# ============================================================================
#  Settings menu
# ----------------------------------------------------------------------------
#  target=cfg: change and save to settings.conf; target=ovr: this run only (the "t" before starting), not saved.
#  choice types are picked by number; common presets of int/text types are picked by letter, or a value can be typed directly.
# ============================================================================
_pause() { read -n1 -s -rp "${1:-Press any key to return...}" || true; echo; }

settings_edit_item() {
  local k="$1" target="${2:-cfg}" t="${SET_TYPE[$1]}" v="" a old j c
  local -a cs=()
  clear 2>/dev/null || true
  title "🔧 ${SET_TITLE[$k]}   ${C_GREY}($k)${C_RESET}"; sep
  _set_help "$k"; sep
  echo -e "Current: ${C_CYAN}$(cfg_label "$k")${C_RESET}"
  [ -n "${SET_CHOICES[$k]}" ] && IFS=',' read -r -a cs <<<"${SET_CHOICES[$k]}"
  case "$t" in
    choice)
      j=0; for c in "${cs[@]}"; do j=$((j+1)); printf '  %d) %s  %s\n' "$j" "${c#*:}" "$(echo -e "${C_GREY}[${c%%:*}]${C_RESET}")"; done
      read -rp "Choose a number (Enter keeps the current value): " a || return 0
      [ -z "$a" ] && return 0
      [[ "$a" =~ ^[0-9]+$ ]] && [ "$a" -ge 1 ] && [ "$a" -le ${#cs[@]} ] || { log_err "Invalid number"; _pause; return 0; }
      v=${cs[$((a-1))]%%:*} ;;
    listen)
      j=0; for c in "${cs[@]}"; do j=$((j+1)); printf '  %d) %s  %s\n' "$j" "${c#*:}" "$(echo -e "${C_GREY}[${c%%:*}]${C_RESET}")"; done
      echo "  3) Enter your own (separated by commas)"
      read -rp "Choose a number (Enter keeps the current value): " a || return 0
      case "$a" in
        "") return 0 ;;
        1|2) v=${cs[$((a-1))]%%:*} ;;
        3) read -rp "Listen addresses, e.g. 127.0.0.1,10.0.0.5 (Enter keeps the current value): " v || return 0; [ -n "$v" ] || return 0 ;;
        *) log_err "Invalid number"; _pause; return 0 ;;
      esac ;;
    int|text)
      local letters=abcdefghij
      j=0; for c in "${cs[@]}"; do printf '  %s) %s  %s\n' "${letters:$j:1}" "${c#*:}" "$(echo -e "${C_GREY}[${c%%:*}]${C_RESET}")"; j=$((j+1)); done
      if [ "$t" = text ]; then read -rp "Pick a letter preset, type a new value, or - to clear (Enter keeps the current value): " a || return 0
      else read -rp "Pick a letter preset or type a number (Enter keeps the current value): " a || return 0; fi
      [ -z "$a" ] && return 0
      if [[ "$a" =~ ^[a-j]$ ]]; then
        j=$(( $(printf '%d' "'$a") - 97 )); [ $j -lt ${#cs[@]} ] || { log_err "Invalid preset"; _pause; return 0; }
        v=${cs[$j]%%:*}
      elif [ "$t" = text ] && [ "$a" = - ]; then v=""
      else v="$a"; fi ;;
    account)
      accounts_list
      read -rp "Choose an account number (Enter keeps the current value): " a || return 0
      [ -z "$a" ] && return 0
      v="$a" ;;
    auth)
      local u="" p="" yn=""
      read -rp "Enable proxy authentication? [y/N]: " yn || return 0
      if [[ "$yn" =~ ^[yY]$ ]]; then
        read -rp "  Username: " u || return 0
        settings_validate SOCKS_USER "$u" && [ -n "$u" ] || { log_err "Invalid username"; _pause; return 0; }
        read -rsp "  Password: " p || return 0; echo
        settings_validate SOCKS_PASS "$p" && [ -n "$p" ] || { log_err "Invalid password"; _pause; return 0; }
      fi
      CFG[SOCKS_USER]=$u; CFG[SOCKS_PASS]=$p
      if [ "$target" = ovr ]; then OVR[SOCKS_USER]=$u; OVR[SOCKS_PASS]=$p
      else settings_save; unset 'OVR[SOCKS_USER]' 'OVR[SOCKS_PASS]'; _cfg_ev SOCKS_AUTH; fi
      log "Set: $(cfg_label SOCKS_AUTH)"; _settings_restart_note "$k" "$target"; _pause; return 0 ;;
  esac
  settings_validate "$k" "$v" || { _pause; return 0; }
  [ "$k" != LISTEN ] || v=$(listen_norm "$v")
  old=${CFG[$k]}; CFG[$k]=$v
  if [ "$target" = ovr ]; then
    OVR[$k]=$v; log "This run uses: $(cfg_label "$k")"
  else
    settings_save; unset "OVR[$k]"; _cfg_ev "$k" "$old" "$v"; log "Saved: $(cfg_label "$k")"
    case "$k" in WATCH|AUTOSTART) apply_service_prefs ;; esac
    _notify_watch_note "$k"
  fi
  _settings_restart_note "$k" "$target"
  _pause
}
_settings_restart_note() {
  [ "$2" = cfg ] || return 0
  case "$SET_NEEDS_RESTART" in *" $1 "*) svc_active && log_warn "VPN is running: this change takes effect after a restart (menu 2 or ocm restart).";; esac
  return 0
}

settings_menu() {
  local target="${1:-cfg}" n i k g lastg mark
  while true; do
    clear 2>/dev/null || true
    if [ "$target" = ovr ]; then title "⏳ This run only (not saved, applies to this start only)"; else title "🔧 Settings   ${C_GREY}${SETTINGS_FILE}${C_RESET}"; fi
    sep
    i=0; lastg=""
    for k in "${SET_KEYS[@]}"; do
      i=$((i+1)); g=${SET_GROUP[$k]}
      [ "$g" != "$lastg" ] && { echo -e "  ${C_GREY}── ${g} ──${C_RESET}"; lastg=$g; }
      mark=""; [ "$target" = ovr ] && [ -n "${OVR[$k]+x}" ] && mark=" ${C_YELLOW}(this run)${C_RESET}"
      echo -e "  $(printf '%2d' $i)) ${SET_TITLE[$k]}: ${C_CYAN}$(cfg_label "$k")${C_RESET}${mark}"
    done
    sep
    echo "  Pick a number to see its description and change it; 0 to go back"
    read -rp "Select: " n || return 0
    case "$n" in
      0|"") return 0 ;;
      *) [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#SET_KEYS[@]} ] || continue
         settings_edit_item "${SET_KEYS[$((n-1))]}" "$target" || true ;;
    esac
  done
}

# ============================================================================
#  Scheduled tasks (v8: automatic reconnect after disconnects is handled by the systemd supervisor; this only does scheduled start/stop)
# ============================================================================
manage_cron() {
  local c exp act cron_path="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
  if ! command -v crontab &>/dev/null; then
    clear 2>/dev/null || true; title "📅 Scheduled tasks"; sep
    log_err "cron/crontab is not installed; scheduled tasks are unavailable. You can first run: apt-get install -y cron"; sep; _pause "Press any key to return to the main menu..."; return 0
  fi
  while true; do
    clear 2>/dev/null || true; title "📅 Scheduled tasks"; sep
    crontab -l 2>/dev/null | grep -F "$SCRIPT_PATH" || log_info "  No scheduled tasks for this script."
    crontab -l 2>/dev/null | grep -q "_internal_check_health" && log_warn "  Found a legacy guard job (_internal_check_health): v8 replaces it with systemd auto reconnect; choosing 3 to remove it is recommended."
    sep
    echo "  1) Add scheduled start (ocm start with the saved settings)"
    echo "  2) Add scheduled stop (ocm stop)"
    echo "  3) Remove all scheduled tasks for this script (including legacy guard jobs)"
    echo "  4) Back to main menu"
    read -rp "Please select [1-4]: " c || return 0
    case "$c" in
      1|2) act=start; [ "$c" = 2 ] && act=stop
           read -rp "cron expression (min hour day month weekday, e.g. '0 8 * * 1-5' = weekdays at 8:00): " exp || continue
           [ "$(wc -w <<<"$exp")" -eq 5 ] || { log_err "5 fields are required"; _pause; continue; }
           # crontab validates the expression itself: when it refuses, existing jobs are untouched and its reason is shown; the old content is backed up once the write succeeded
           local old err; old=$(crontab -l 2>/dev/null || true)
           if ! err=$({ [ -z "$old" ] || printf '%s\n' "$old"; echo "$exp PATH=$cron_path $SCRIPT_PATH $act >/dev/null 2>&1"; } | crontab - 2>&1); then
             log_err "Not added: crontab does not accept this expression (${err%%$'\n'*})"; _pause; continue
           fi
           _backup_crontab "$old"
           log "Added: $exp → ocm $act"; _pause ;;
      3) _backup_crontab
         { crontab -l 2>/dev/null | grep -vF "$SCRIPT_PATH" || true; } | crontab - 2>/dev/null || true
         log "Removed."; _pause ;;
      4) return 0 ;;
      *) log_err "Invalid option"; sleep 1 ;;
    esac
  done
}

# ============================================================================
#  Main menu status area (reads local state only, no network requests, so the menu opens instantly)
# ============================================================================
show_status() {
  sep
  local ph; ph=$(get_phase)
  if svc_active; then
    case "$ph" in
      up)           title "  VPN status: ${C_GREEN}🟢 Running${C_RESET}  ${C_GREY}(managed by systemd)${C_RESET}" ;;
      reconnecting) title "  VPN status: ${C_YELLOW}🟡 Reconnecting${C_RESET}" ;;
      *)            title "  VPN status: ${C_YELLOW}🟡 ${ph:-starting}${C_RESET}" ;;
    esac
    if [ -f "$STATE_FILE" ]; then
      local MODE="" ACCOUNT_INDEX="" VPN_PROTOCOL="" SOCKS_PORT="" FORWARDER="" SOCKS_USER="" SOCKS_PASS="" KILL_SWITCH=""
      # shellcheck disable=SC1090
      . "$STATE_FILE" 2>/dev/null || true
      echo -e "    ${C_BOLD}Account:${C_RESET} $(account_field $(( ${ACCOUNT_INDEX:-0} + 1 )) 1 2>/dev/null || echo '?')   ${C_BOLD}Mode:${C_RESET} ${MODE:-?}   ${C_BOLD}Protocol:${C_RESET} ${VPN_PROTOCOL:-?}"
      state_listen; [ -n "$SOCKS_PORT" ] && [ -n "$L_UP" ] && echo -e "    ${C_BOLD}${L_PROTO}:${C_RESET} $(fmt_listen "$L_UP" "$SOCKS_PORT")${SOCKS_USER:+ (auth ${SOCKS_USER}:****)}${FORWARDER:+ ${C_GREY}by ${FORWARDER}${C_RESET}}"
      [ -z "$L_MISS" ] || echo -e "    ${C_YELLOW}$(listen_note $'\n      ')${C_RESET}"
    fi
    if is_vpn_running; then
      local _ag _sr; _ag=$(ps -o etimes= -p "$(cat "$PID_FILE")" 2>/dev/null | tr -d ' ') || true; _sr=$(_dur_to_s "${CFG[SESSION_RESTART]:-off}" 2>/dev/null || echo 0)
      echo -e "    ${C_BOLD}Session:${C_RESET} connected for $(fmt_dur "$_ag")$( [[ "$_ag" =~ ^[0-9]+$ ]] && [ "${_sr:-0}" -gt 0 ] && [ "$_ag" -lt "$_sr" ] && echo "   ${C_GREY}planned restart in $(fmt_dur $((_sr - _ag)))${C_RESET}")"
    fi
    if fb_line $'\n      '; then
      echo -e "    ${C_YELLOW}${FB_LINE}${C_RESET}"; [ $FB_LINE_OK = 1 ] || echo "      find out why: menu 12"
    elif [ -r "$FB_STATE_FILE" ]; then
      local fs fa fn; read -r fs fa fn < "$FB_STATE_FILE"
      echo -e "    ${C_YELLOW}Fallback proxy:${C_RESET} using [${fn}] ${fa} (switches back automatically when the VPN recovers)"
    elif [ "${KILL_SWITCH:-}" = proxy ] && [ -e "$EGRESS_BAD" ]; then echo -e "    ${C_YELLOW}Fallback proxy:${C_RESET} none reachable, retrying"
    fi
    if [ -z "$FB_LINE" ] && [ -r "$WATCH_LIB/current" ]; then
      local st ws rest eg=""; read -r st ws rest < "$WATCH_LIB/current"
      [ -f "$FB_STATE_FILE" ] || eg=$(grep -o ' eg=[0-9.]*' "$SAMPLES" 2>/dev/null | tail -n1 | cut -d= -f2 || true)
      local el; if el=$(egress_line $'\n      '); then echo -e "    ${C_YELLOW}${el}${C_RESET}"; echo "      find out why: menu 12"; else
      echo -e "    ${C_BOLD}Diagnosis:${C_RESET} ${st} ($(fmt_dur $(( $(now_s) - ws ))))${eg:+   last egress ${eg}}"
      case "$st $rest" in "UP "*" chk=none"*) [ "${CFG[EGRESS_CHECK]}" != auto ] || echo -e "    This VPN only takes some networks;\n    the internet egress is not checked." ;; esac
      fi
    fi
  else
    case "$ph" in
      failed:*) title "  VPN status: ${C_RED}🔴 Stopped (${ph#failed:})${C_RESET}  ${C_GREY}details: menu 4${C_RESET}" ;;
      *)        title "  VPN status: ${C_RED}🔴 Stopped${C_RESET}" ;;
    esac
    if is_vpn_running; then
      echo -e "    ${C_YELLOW}Found an openconnect not managed by systemd (started by an old version?). Choose 3 to stop it, then 1 to start.${C_RESET}"
    fi
    echo -e "    ${C_BOLD}Will use:${C_RESET} $(cfg_label ACCOUNT)  /  ${CFG[MODE]}  /  $(account_field "${CFG[ACCOUNT]}" 6 2>/dev/null || true)${CFG[PROTOCOL]}  /  $(cfg_label DATA_CHANNEL)"
  fi
  echo -e "    ${C_BOLD}Shortcut:${C_RESET} $(_shortcut_state)   ${C_GREY}ocm -h for command-line usage${C_RESET}"
  sep
}

status_menu() {
  local c
  while true; do
    clear 2>/dev/null || true; cmd_status -v || true; sep
    echo "  1) Diagnostic report (last 1 day)   2) Last 7 days   3) Last 30 days"
    echo "  4) Last 60 lines of openconnect output   5) Save an incident snapshot now   0) Back"
    read -rp "Select: " c || return 0
    case "$c" in
      1) cmd_report 1 | less -R -F -X || true ;;
      2) cmd_report 7 | less -R -F -X || true ;;
      3) cmd_report 30 | less -R -F -X || true ;;
      4) tail -n 60 "$OCLOG" 2>/dev/null || echo "(nothing yet)"; _pause ;;
      5) cmd_log snapshot menu || true; _pause ;;
      *) return 0 ;;
    esac
  done
}

main_menu() {
  local c
  clear 2>/dev/null || true
  echo -e "${C_BOLD}========================================================${C_RESET}"
  echo -e "${C_BOLD}  🚀 OpenConnect Master Manager v${VERSION} 🚀${C_RESET}"
  echo -e "${C_BOLD}========================================================${C_RESET}"
  settings_load
  show_status || true
  title "Main Menu:"
  echo -e "  ${C_GREEN}1) 🚀 Start VPN (current settings, confirm before starting)${C_RESET}"
  echo -e "  ${C_GREEN}2) 🔁 Restart VPN (apply new settings)${C_RESET}"
  echo -e "  ${C_RED}3) 🛑 Stop VPN${C_RESET}"
  echo -e "  4) 📊 Status details & diagnostic report"
  sep
  echo -e "  5) 🔧 Settings (mode / protocol / data channel / proxy / reconnect / logging...)"
  echo -e "  6) 🔐 Manage VPN accounts"
  echo -e "  7) 📅 Scheduled start / stop"
  echo -e "  8) 📦 Check/install dependencies"
  echo -e "  9) 🧪 ${C_CYAN}Test Netns IPv6 connectivity${C_RESET}"
  echo -e " 10) 🧹 Uninstall"
  echo -e " 11) 🔀 Manage fallback proxies (backup egress for the kill switch)"
  echo -e " 12) 🔍 Checkup: look here first when it fails"
  echo -e "  0) 🚪 Exit"
  echo
  read -rp "Please select [0-12]: " c || { echo; log_info "Standard input ended, exiting."; exit 0; }
  case "$c" in
    1) OVR=(); cmd_start 1 || true ;;
    2) OVR=(); cmd_start 1 1 || true ;;
    3) cmd_stop || true ;;
    4) status_menu ;;
    5) settings_menu ;;
    6) manage_accounts ;;
    7) manage_cron ;;
    8) manage_deps || true ;;
    9) if [ -f "$STATE_FILE" ] && grep -q "MODE=netns" "$STATE_FILE"; then test_netns_ipv6 || true; else log_err "Netns mode is not running, cannot test"; fi ;;
    10) uninstall; exit 0 ;;
    11) manage_proxies ;;
    12) cmd_doctor || true ;;
    0) exit 0 ;;
    *) log_err "Invalid option '$c'" ;;
  esac
  [[ "$c" =~ ^([1-3]|8|9|12)$ ]] && _pause "Press any key to return to the main menu..."
  return 0
}

# ============================================================================
#  Checkup (ocm doctor)
# ----------------------------------------------------------------------------
#  Read-only: installs nothing, creates and writes nothing, starts and stops nothing. So is_vpn_running (removes a broken PID file) and
#  _check_port_free / start_preflight (install packages) are off limits. The three slow checks (egress, gateway, fallback proxies) run at the same time, each with a time limit, 30 seconds at most in total.
# ============================================================================
# The check functions report one item with this. $1=E problem / W warning / O fine / N just information $2=text $3=what to do (optional). A \v in the text marks a line break
_doc() { printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}"; }
_doc_show() {
  local lv text hint
  while IFS=$'\t' read -r lv text hint; do
    case "$lv" in
      E) DOC_E=$((DOC_E+1)); printf '%b❌ %b' "$C_RED" "$C_RESET" ;; W) DOC_W=$((DOC_W+1)); printf '%b⚠️  %b' "$C_YELLOW" "$C_RESET" ;;
      O) printf '✅ ' ;; *) printf '➖ ' ;;
    esac
    printf '%s\n' "${text//\\v/$'\n'   }"
    [ -z "$hint" ] || printf '   → %s\n' "${hint//\\v/$'\n'     }"
  done
}
_doc_oc_alive() { local p; p=$(cat "$PID_FILE" 2>/dev/null); [[ "$p" =~ ^[0-9]+$ ]] && [ "$(cat "/proc/$p/comm" 2>/dev/null)" = openconnect ]; }
_doc_tcp() { timeout "$3" bash -c '> "/dev/tcp/$0/$1"' "$1" "$2" 2>/dev/null; }   # host port max-seconds (including the lookup)
# Name of a listener on the port that is not ours; returns 1 if there is none. $1=port $2=only this address (omitted = any)
_doc_holder() {
  local l p a f; f=" sport = :$1"
  while IFS= read -r l; do
    a=$(awk '{print $4}' <<<"$l"); a=${a%:*}
    if [ -n "${2:-}" ]; then case "$a" in "$2"|0.0.0.0|\*|"[::]") ;; *) continue ;; esac; fi
    p=$(grep -o 'pid=[0-9]*' <<<"$l" | head -n1 | cut -d= -f2)
    if [ $DOC_RUN = 1 ] && [ -n "$p" ]; then
      [ "$(cat "/proc/$p/comm" 2>/dev/null)" != ocproxy ] || continue
      if _is_socat "$p" && grep -qE "^$p( |\$)" "$SOCAT_PID_FILE" "$SOCAT_PID_FILE_V6" 2>/dev/null; then continue; fi
    fi
    a=$(cat "/proc/${p:-0}/comm" 2>/dev/null); echo "${a:-unknown program}"; return 0
  done < <(ss -Hlntp "$f" 2>/dev/null)
  return 1
}
_doc_vpn() {
  local ph why kind d=0 at="" p1 p2 dns=0 tcp=0; local -a in=()
  ph=$(get_phase)
  if [ $DOC_RUN = 0 ]; then
    if _doc_oc_alive; then _doc W "VPN: an openconnect not managed by ocm\vis running" "clean up with ocm stop, then ocm start"
    else _doc N "VPN: not running"; fi
    case "$ph" in
      failed:auth) _doc W "Last stop: username or password rejected" "check it in [Manage VPN Accounts],\vthen start" ;;
      failed:*)
        case "${ph#failed:}" in
          account) why="cannot read the account" ;; netns) why="cannot create the netns" ;; kill-switch) why="kill switch setup failed" ;;
          routes) why="SSH protection routes failed" ;; proxy) why="the proxy did not start" ;; *) why=${ph#failed:} ;;
        esac
        # no run.conf = not started by hand but at boot
        if [ -f "$RUN_PROFILE" ]; then _doc W "Last stop: start failed\v($why)" "full output:\v$LAUNCH_DIR/"
        else _doc W "Last stop: auto-connect at boot failed\v($why)" "full output:\v$LAUNCH_DIR/"; fi ;;
    esac
    return 0
  fi
  case "$ph" in
    up) ;;
    reconnecting) _doc W "VPN: reconnecting" "watch it: ocm log tail"; return 0 ;;
    stopping) _doc W "VPN: stopping"; return 0 ;;
    *) _doc W "VPN: connecting, not up yet" "watch it: ocm log tail"; return 0 ;;
  esac
  if _tun_default "$ST_MODE"; then d=1; fi
  kind=$(egress_kind "$ST_MODE" $d)
  if [ "$kind" = none ]; then
    if [ "${CFG[EGRESS_CHECK]}" = auto ]; then _doc O "VPN: connected (split tunnel, internet\vnot checked)"
    else _doc O "VPN: connected (internet check is off)"; fi
    return 0
  fi
  [ "$ST_MODE" = default ] || at="$(probe_addr "$L_UP"):$ST_PORT"
  if vpn_probe "$kind" "$at" "$ST_USER" "$ST_PASS" 5 $(($(now_s) + 9)); then
    if [ "$kind" = extra ]; then _doc O "VPN: connected, the extra URL works"; elif [ -f "$FB_STATE_FILE" ]; then _doc O "VPN: recovered, switching back once\vit proves stable"; else _doc O "VPN: connected, internet works"; fi
    return 0
  fi
  if [ "$kind" = extra ]; then _doc E "VPN: connected, but the extra URL fails" "check that the site itself works; to\vchange it: Settings → [Extra probe URL]"; return 0; fi
  if [ "$ST_MODE" = ocproxy ]; then _doc E "VPN: connected, but no internet" "$DOC_INTRA"; return 0; fi
  # Inside the tunnel, try a lookup and a direct connection separately to tell where it is stuck. dns only: the nss resolve module would bypass the namespace and ask the host
  [ "$ST_MODE" != netns ] || in=("$IP_CMD" netns exec "$NETNS_NAME")
  timeout 5 "${in[@]}" getent -s hosts:dns ahostsv4 www.gstatic.com >/dev/null 2>&1 & p1=$!
  timeout 5 "${in[@]}" bash -c '> /dev/tcp/1.1.1.1/443' >/dev/null 2>&1 & p2=$!
  if wait $p1; then dns=1; fi
  if wait $p2; then tcp=1; fi
  case "$dns$tcp" in
    10) _doc E "The VPN resolves names but cannot reach\vthe internet: maybe campus-only access,\vor the account permissions changed." "$DOC_INTRA" ;;
    01) _doc E "The VPN has internet, but DNS lookups\vfail." "maybe the DNS servers from the VPN;\vtry ocm restart first" ;;
    00) _doc E "The VPN provides no internet access." "$DOC_INTRA" ;;
    *) if [ "$EG_CODE" = 000 ]; then _doc E "The VPN itself has internet, but access\vthrough the proxy fails." "try ocm restart"
       else _doc E "The VPN reaches the internet, but the\vtest page returned $EG_CODE: maybe a web\vlogin is required first."; fi ;;
  esac
}
_doc_fb_note() { local n=""; [ $DOC_RUN = 1 ] && read -r _ _ n 2>/dev/null < "$FB_STATE_FILE" || true; [ -z "$n" ] || _doc N "Now on fallback proxy: $n"; }
_doc_systemd() {
  if ! command -v systemctl >/dev/null 2>&1 || ! [ -d /run/systemd/system ]; then _doc E "systemd: not in use here, the VPN cannot\vstart"
  elif ! [ -f "$UNIT_DIR/$SVC_MAIN" ]; then _doc W "systemd: the units are not installed yet" "installed automatically on first start"
  else _doc O "systemd: fine"; fi
}
_doc_deps() {
  local miss="" c bad=0; local -a need=(openconnect)
  case "$DOC_MODE" in
    netns) need+=(iptables gost); [ "${CFG[FORWARDER]}" != socat ] || need+=(socat) ;;
    ocproxy) need+=(ocproxy) ;; default) need+=(at) ;;
  esac
  for c in "${need[@]}" ss; do command -v "$c" >/dev/null 2>&1 || miss="$miss $c"; done
  [ -z "$miss" ] || { bad=1; _doc W "Dependencies: missing$miss" "installed automatically on start"; }
  command -v curl >/dev/null 2>&1 || { bad=1; _doc W "Dependencies: curl is missing, the\vinternet check cannot run" "install curl with the package manager"; }
  if [ "$DOC_MODE" = netns ] && _gost_old; then
    bad=1
    if [ "${CFG[KILL_SWITCH]}" = proxy ]; then _doc W "Fallback proxies need gost v3, but v2 is\vinstalled; the proxy will simply fail\vwhile the VPN is down." "$DOC_GOST"
    else _doc W "Dependencies: gost is v2: no HTTP proxy,\vand the proxy password shows up in the\vprocess arguments" "$DOC_GOST"; fi
  fi
  [ $bad = 1 ] || _doc O "Dependencies: complete"
}
_doc_perm() { # file label -> warns and returns 0 when the mode is not 600
  local m; m=$(stat -Lc %a "$1" 2>/dev/null) || return 1
  [ "$m" != 600 ] || return 1
  _doc W "$2: file mode $m, should be 600" "chmod 600 $1"
}
_doc_accounts() {
  local n=0 no=0 bad="" l d u p h pr
  while IFS= read -r l || [ -n "$l" ]; do
    no=$((no+1)); l=${l%$'\r'}; ! [[ "$l" =~ ^[[:space:]]*(#|$) ]] || continue
    n=$((n+1)); IFS='|' read -r d u p h _ pr <<<"$l"
    if [ -z "$u" ] || [ -z "$p" ] || [ -z "$h" ]; then bad="$bad, $no"; continue; fi
    case "$pr" in ""|anyconnect|pulse|nc|gp|fortinet|array) ;; *) bad="$bad, $no" ;; esac
  done < <(cat "$ACCOUNTS_FILE" 2>/dev/null)
  if [ $n = 0 ]; then _doc E "Accounts: none yet" "add one in main menu 6"; return 0; fi
  if [ -n "$bad" ]; then _doc E "Accounts: bad format in line ${bad#, }" "format of each line:\vname|user|password|host|group|protocol"
  else _doc O "Accounts: $n, default $(account_field "${CFG[ACCOUNT]}" 1 || echo "?")"; fi
  _doc_perm "$ACCOUNTS_FILE" "Accounts"; return 0
}
_doc_settings() {
  local k why bad=0 C_RED="" C_RESET=""
  for k in "${SET_KEYS[@]}" SOCKS_USER SOCKS_PASS; do
    case "$k" in SOCKS_AUTH) continue ;; ACCOUNT) [ "$(accounts_count)" -gt 0 ] || continue ;; esac
    why=$(settings_validate "$k" "${CFG[$k]}" 2>&1) && continue
    bad=1; _doc E "Settings: bad value for\v${SET_TITLE[$k]:-$k}" "${why#*] }"
  done
  _doc_perm "$SETTINGS_FILE" "Settings" || [ $bad = 1 ] || _doc O "Settings: fine"
}
_doc_route() {
  local r; r=$("$IP_CMD" -4 route show default 2>/dev/null | head -n1)
  if [ -n "$r" ]; then _doc O "Default route: present"
  else _doc E "Default route: none, this machine has no\vnetwork" "check the network setup: ip route"; fi
}
_doc_gateway() {
  local idx h port=443
  idx=$(sed -n 's/^ACCOUNT_INDEX=//p' "$STATE_FILE" 2>/dev/null)
  if [ $DOC_RUN = 1 ] && [[ "$idx" =~ ^[0-9]+$ ]]; then idx=$((idx+1)); else idx=${CFG[ACCOUNT]}; fi
  h=$(account_field "$idx" 4 2>/dev/null); h=${h#*://}; h=${h%%/*}; h=${h##*@}
  if [[ "$h" =~ ^([^:]+):([0-9]{1,5})$ ]]; then h=${BASH_REMATCH[1]}; port=${BASH_REMATCH[2]}; fi
  [ -n "$h" ] || return 0
  if ! timeout 5 getent ahosts "$h" >/dev/null 2>&1; then _doc E "Gateway: cannot resolve $h" "check the host name and the local DNS"
  elif ! _doc_tcp "$h" "$port" 5; then _doc E "Gateway: cannot connect to\v$h" "the gateway may be down, or the local\vnetwork is broken"
  else _doc O "Gateway: $h is reachable"; fi
}
_doc_dns() {
  [ "$DOC_MODE" = netns ] || return 0
  # same sources and criteria as netns_write_resolv
  if { cat /etc/resolv.conf /run/systemd/resolve/resolv.conf 2>/dev/null || true; } | awk '$1=="nameserver" { a=$2; gsub(/[][]/, "", a); if (a!="" && a !~ /^127\./ && a !~ /^::1(%|$)/) n++ } END { exit !n }'; then _doc O "DNS: fine"
  else _doc W "DNS: only loopback servers and no usable\vupstream; the netns will use 8.8.8.8"; fi
}
_doc_port() {
  local who; [ "$DOC_MODE" != default ] && command -v ss >/dev/null 2>&1 && settings_validate SOCKS_PORT "$DOC_PORT" >/dev/null 2>&1 || return 0
  # while running, the listen address item tells which address is taken. With no address listening yet, ocm is not using the port, so check it as usual
  if { [ $DOC_RUN = 0 ] || [ "$ST_HAVE" = 0 ] || [ -z "$L_UP" ]; } && who=$(_doc_holder "$DOC_PORT"); then _doc E "Port: $DOC_PORT is taken by another\vprogram ($who)" "stop it, or change [Proxy port]\vin Settings"
  elif [ $DOC_RUN = 1 ] && [ "$ST_HAVE" = 1 ] && [ -n "$L_UP" ]; then _doc O "Port: $DOC_PORT is in use by ocm"
  else _doc O "Port: $DOC_PORT is free"; fi
}
_doc_listen() {
  local a who bad=0 want=${CFG[LISTEN]} user=${CFG[SOCKS_USER]}; local -a as=()
  [ "$DOC_MODE" = netns ] || return 0
  if [ $DOC_RUN = 1 ] && [ "$ST_HAVE" = 1 ]; then want=$L_ADDR; user=$ST_USER; fi
  want=$(listen_norm "$want" 2>/dev/null) || return 0   # a bad value was already reported under Settings
  IFS=',' read -r -a as <<<"$want"
  for a in "${as[@]}"; do
    if ! _addr_here "$a"; then bad=1; _doc W "Listen address: $a\vis not on this host yet; it is added\vonce it appears."
    elif [ $DOC_RUN = 1 ] && [ "$(get_phase)" = up ] && [[ ",$L_UP," != *",$a,"* ]]; then
      bad=1
      if who=$(_doc_holder "$ST_PORT" "$a"); then _doc E "Listen address: port $ST_PORT on\v$a is taken by another\vprogram ($who)." "stop it; ocm listens again within 30 s"
      else _doc W "Listen address: $a\vis not listening yet" "added within 30 s, check again shortly"; fi
    fi
    [ -z "$user" ] || continue
    if [ "$a" = 0.0.0.0 ]; then bad=1; _doc W "Listen address: open on all interfaces\vwithout a password, anyone can use it." "set [Proxy authentication] in Settings"
    elif _ip_public "$a"; then bad=1; _doc W "Listen address: $a is public\vand has no password, anyone can use it." "set [Proxy authentication] in Settings"; fi
  done
  [ $bad = 1 ] || _doc O "Listen address: fine"
}
_doc_forward() {
  local r; [ $DOC_RUN = 1 ] && [ "$DOC_MODE" = netns ] && [ "$(get_phase)" = up ] || return 0
  r=$(timeout 5 "$IPTABLES_CMD" -w 3 -S FORWARD 2>/dev/null) || return 0
  if grep -q '^-P FORWARD DROP' <<<"$r" && ! { grep -E -- '--comment "?ocm-netns"?( |$)' <<<"$r" | grep -q -- "-i $VETH_HOST " && grep -E -- '--comment "?ocm-netns"?( |$)' <<<"$r" | grep -q -- "-o $VETH_HOST "; }; then
    _doc E "Forwarding: the firewall drops forwarded\vtraffic and the ocm rules are gone" "add them again: ocm restart"
  else _doc O "Forwarding: fine"; fi
}
_doc_fallback() {
  local l no=0 n=0 ok bad="" h want=${CFG[FALLBACK_PROXY]:-auto}; local -a t=()
  [ "$DOC_MODE" = netns ] && [ "${CFG[KILL_SWITCH]}" = proxy ] || return 0
  while IFS= read -r l || [ -n "$l" ]; do
    no=$((no+1)); l=${l%$'\r'}; ! [[ "$l" =~ ^[[:space:]]*(#|$) ]] || continue
    n=$((n+1)); proxy_parse "$l" || { bad="$bad, $no"; continue; }
    [ "$want" = auto ] || [ "$P_NAME" = "$want" ] || continue
    h=$P_HOST; case "${h,,}" in localhost|127.*) if [ $DOC_RUN = 1 ]; then h=$VETH_HOST_IP; fi ;; esac
    t+=("$h $P_PORT")
  done < <(cat "$PROXIES_FILE" 2>/dev/null)
  if [ $n = 0 ]; then _doc E "Fallback proxy: the list is empty" "add one: ocm proxy add"; return 0; fi
  [ -z "$bad" ] || _doc W "Fallback proxy: bad format in line\v${bad#, }, skipped" "format: ocm proxy format"
  [ ${#t[@]} -gt 0 ] || return 0
  # Only checks that they accept connections, nothing is fetched through them. In parallel, 3 seconds each at most
  ok=$( for l in "${t[@]}"; do { ! _doc_tcp "${l% *}" "${l#* }" 3 || echo x; } & done; wait )
  ok=$(grep -c x <<<"$ok")
  if [ "$ok" = 0 ]; then _doc W "Fallback proxy: none is reachable" "test them: ocm proxy test"
  else _doc O "Fallback proxy: $ok of ${#t[@]} reachable"; fi
}
_doc_shortcut() {
  local t; t=$(readlink -f "$SHORTCUT_PATH" 2>/dev/null)
  if [ -e "$SHORTCUT_PATH" ] && [ "$t" = "$SCRIPT_PATH" ]; then _doc O "ocm command: fine"
  elif [ -e "$SHORTCUT_PATH" ]; then _doc W "ocm command: points to another file\v$t" "use this script:\vln -sfn $SCRIPT_PATH $SHORTCUT_PATH"
  elif [ -L "$SHORTCUT_PATH" ]; then _doc W "ocm command: broken link, target is gone" "open the menu once to recreate it:\v$SCRIPT_PATH"
  else _doc W "ocm command: missing" "open the menu once to create it:\v$SCRIPT_PATH"; fi
}
_doc_watch() {
  local v
  if [ "${CFG[WATCH]}" != on ]; then _doc N "Watcher: off in Settings, outages are not\vhandled automatically"; return 0; fi
  [ -f "$UNIT_DIR/$SVC_WATCH" ] || return 0   # not installed yet: the systemd item says so
  v=$(cat "$WATCH_VER_FILE" 2>/dev/null)
  if ! systemctl is-active --quiet "$SVC_WATCH" 2>/dev/null; then _doc W "Watcher: enabled, but not running" "start it: ocm install-service"
  elif [ "$v" != "$VERSION" ]; then _doc W "Watcher: still an old version (${v:-unknown})" "update it: ocm install-service"
  else _doc O "Watcher: fine"; fi
}
_doc_disk() {
  local d=$LOG_DIR m; while ! [ -d "$d" ]; do d=$(dirname "$d"); done
  m=$(timeout 3 df -Pm "$d" 2>/dev/null | awk 'NR==2{print $4}'); [[ "$m" =~ ^[0-9]+$ ]] || return 0
  if [ "$m" -lt 20 ]; then _doc E "Disk: only $m MB left for the logs" "free some space:\vdf -h $d"
  elif [ "$m" -lt 200 ]; then _doc W "Disk: only $m MB left for the logs" "free some space:\vdf -h $d"
  else _doc O "Disk: enough space"; fi
}
# Returns 0 = no problems (warnings are fine), 1 = problems or not root. Runs in a subshell, so the settings held by the menu stay untouched
cmd_doctor() (
  set +e
  [ "$EUID" -eq 0 ] || { echo "The checkup needs root: sudo ocm doctor" >&2; exit 1; }
  local f1 f2 f3
  DOC_E=0; DOC_W=0; DOC_RUN=0
  DOC_INTRA="Internal network only?\vSet [Egress check] to\v[Extra probe URL only] with an internal\vsite, or to [Do not check]."
  DOC_GOST="remove the old gost, the next start\vinstalls v3: $(command -v gost)"
  settings_load; read_state
  if svc_active; then DOC_RUN=1; fi
  DOC_MODE=${CFG[MODE]}; DOC_PORT=${CFG[SOCKS_PORT]}
  if [ $DOC_RUN = 1 ] && [ -n "$ST_MODE" ]; then DOC_MODE=$ST_MODE; DOC_PORT=${ST_PORT:-$DOC_PORT}; fi
  ST_MODE=$DOC_MODE
  exec {f1}< <(_doc_vpn; _doc_fb_note) {f2}< <(_doc_gateway) {f3}< <(_doc_fallback)
  _doc_show <&"$f1"
  _doc_show < <(_doc_systemd; _doc_deps; _doc_accounts; _doc_settings; _doc_route)
  _doc_show <&"$f2"
  _doc_show < <(_doc_dns; _doc_port; _doc_listen; _doc_forward)
  _doc_show <&"$f3"
  _doc_show < <(_doc_shortcut; _doc_watch; _doc_disk)
  echo
  if [ $((DOC_E + DOC_W)) = 0 ]; then echo "No problems found."; else echo "Problems: $DOC_E, warnings: $DOC_W."; fi
  [ $DOC_E = 0 ]
)

# ============================================================================
#  Command line
# ============================================================================
usage() { cat <<EOF
OpenConnect Master Manager v${VERSION}

Usage: ocm [command] [options]
  (no arguments)           open the interactive menu
  start [options]          start with the saved settings (managed by systemd); options affect this run only
      -a, --account N|name     use account number N / the account with this name
      -m, --mode MODE          netns | default | ocproxy
      -p, --proto PROTO        anyconnect | pulse | nc | gp | fortinet | array
      -P, --port N             proxy port
          --listen ADDR        127.0.0.1 | 0.0.0.0 | IP,IP... (comma-separated)
          --tls-only | --dtls  data channel: TLS only (--no-dtls) / ESP·DTLS
          --fwd socat|iptables port forwarding method
          --kill-switch on|off|proxy  kill switch (proxy = use the fallback proxies while the VPN fails)
          --fallback NAME|auto fallback proxy choice (with --kill-switch proxy)
          --dns fast|system    DNS timeout policy
          --mtu N|auto         tunnel MTU
          --oc-args "..."      extra arguments for openconnect
          --save               save this run's options as the defaults
      -i, --interactive        show a summary and confirm before starting (what menu start does)
  stop                     stop the VPN (cleans up after openconnect logs out normally)
  restart [options]        stop, then start with the (new) settings
  status [-v]              run state, diagnostic verdict, recent events
  log report [days] [--full]  outage stats: conclusion first, then the latest entries (default 7 days); --full = everything
  log tail                 follow events and openconnect output live
  log snapshot [tag]       save an incident snapshot now
  log mark <text>          put a mark into the event log
  doctor                   checkup: configuration, network and VPN; what is wrong and what to do (changes nothing)
  heal on|off|status       auto reconnect switch
  notify test              send a test notification to check the notify command
  config list [-v]         list all settings (-v adds descriptions)
  config get KEY           read one setting
  config set KEY VALUE     change one setting (for proxy auth use SOCKS_USER / SOCKS_PASS)
                           better enter SOCKS_PASS in the [Settings] menu: on the command line it stays in the shell history
  accounts                 list accounts (passwords not shown)
  proxy list               list fallback proxies (passwords not shown)
  proxy add ['line']       add a fallback proxy: asks field by field without an argument (recommended, keeps the password out of the shell history); with an argument uses the file format (pipe or URL notation)
  proxy del index|name     delete a fallback proxy
  proxy test [index|name]  access once through the proxy from this host and show the egress IP (tests all without an argument)
  proxy format             format help for the fallback proxy file
  install-service          install/refresh the systemd units (done automatically on start)
  uninstall-service        remove the systemd units (settings and logs are kept)
  -V, --version            version
  -h, --help               this help

Files: settings ${SETTINGS_FILE}   accounts ${ACCOUNTS_FILE}   fallback proxies ${PROXIES_FILE}   logs ${LOG_DIR}
Exit codes: 0 success  1 failure  2 usage error  3 already running / state conflict  4 logged in but no internet access (the VPN stays up in the background)
Examples:
  ocm start -m netns -p nc -P 8585 --tls-only --save
  ocm log report 7
  ocm config set DEGRADED_WAIT 60
  ocm config set SESSION_RESTART 110m     # reconnect on purpose after 110 minutes (before a 2-hour limit)
  ocm proxy add && ocm config set KILL_SWITCH proxy
EOF
}

INTERACTIVE=0
_ovr() { settings_validate "$1" "$2" || exit 2; if [ "$1" = LISTEN ]; then OVR[LISTEN]=$(listen_norm "$2"); else OVR[$1]=$2; fi; }
parse_start_opts() {
  local idx
  while [ $# -gt 0 ]; do
    case "$1" in
      -a|--account) [ $# -ge 2 ] || { log_err "$1 requires an argument"; exit 2; }
                    idx=$(account_resolve "$2") || { log_err "Account not found: $2"; exit 2; }; OVR[ACCOUNT]=$idx; shift 2 ;;
      -m|--mode) [ $# -ge 2 ] || exit 2; _ovr MODE "$2"; shift 2 ;;
      -p|--proto|--protocol) [ $# -ge 2 ] || exit 2; _ovr PROTOCOL "$2"; shift 2 ;;
      -P|--port) [ $# -ge 2 ] || exit 2; _ovr SOCKS_PORT "$2"; shift 2 ;;
      --listen) [ $# -ge 2 ] || exit 2; _ovr LISTEN "$2"; shift 2 ;;
      --tls-only|--no-dtls) OVR[DATA_CHANNEL]=tls; shift ;;
      --dtls) OVR[DATA_CHANNEL]=dtls; shift ;;
      --fwd|--forwarder) [ $# -ge 2 ] || exit 2; _ovr FORWARDER "$2"; shift 2 ;;
      --kill-switch) [ $# -ge 2 ] || exit 2; _ovr KILL_SWITCH "$2"; shift 2 ;;
      --fallback) [ $# -ge 2 ] || exit 2; _ovr FALLBACK_PROXY "$2"; shift 2 ;;
      --dns) [ $# -ge 2 ] || exit 2
             case "$2" in fast|on) OVR[DNS_FAST]=on ;; system|off) OVR[DNS_FAST]=off ;; *) log_err "--dns must be fast|system"; exit 2;; esac; shift 2 ;;
      --mtu) [ $# -ge 2 ] || exit 2; _ovr MTU "$2"; shift 2 ;;
      --oc-args) [ $# -ge 2 ] || exit 2; _ovr OC_EXTRA "$2"; shift 2 ;;
      --save) OPT_SAVE=1; shift ;;
      -i|--interactive) INTERACTIVE=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) log_err "Unknown option: $1"; echo "Run ocm -h for usage" >&2; exit 2 ;;
    esac
  done
}

cmd_heal() {
  check_root; settings_load
  case "${1:-status}" in
    on|off) CFG[AUTO_RECONNECT]=$1; settings_save; ev "CONFIG AUTO_RECONNECT -> $1"
            log "Auto reconnect: $(cfg_label AUTO_RECONNECT) (a running supervisor applies the new value at the next disconnect)"
            [ "$1" = on ] && ! svc_active && [[ "$(get_phase)" == failed:* ]] && log_info "Last stopped because of $(get_phase); after checking the cause, start again with ocm start." ;;
    status) echo "Auto reconnect: $(cfg_label AUTO_RECONNECT)   VPN service: $(systemctl is-active "$SVC_MAIN" 2>/dev/null || true)   phase: $(get_phase)"
            grep -aE ' SUP (exit|paused|rate-limited|retry) | WATCH restart-request ' "$EVENTS" 2>/dev/null | tail -n 10 | cut -c1-200 | sed 's/^/  /' || true ;;
    *) log_err "Usage: ocm heal on|off|status"; return 2 ;;
  esac
}

cmd_config() {
  check_root; settings_load
  local sub="${1:-list}" k
  case "$sub" in
    list)
      for k in "${SET_KEYS[@]}"; do
        [ "$k" = SOCKS_AUTH ] && { printf '%-18s = %s\n' "SOCKS_USER" "${CFG[SOCKS_USER]}"; printf '%-18s = %s\n' "SOCKS_PASS" "$( [ -n "${CFG[SOCKS_PASS]}" ] && echo '****')"; continue; }
        printf '%-18s = %-24s # %s: %s\n' "$k" "$(case "$k" in OC_EXTRA) printf '%s' "${CFG[$k]}" | _redact_args oc ;; EXTRA_PROBE_URL) printf '%s' "${CFG[$k]}" | _redact_url ;; NOTIFY_CMD) cfg_label NOTIFY_CMD ;; *) printf '%s' "${CFG[$k]}" ;; esac)" "${SET_TITLE[$k]}" "$(cfg_label "$k")"
        [ "${2:-}" = -v ] && _set_help "$k" | sed 's/^/      /'
      done; return 0 ;;
    get) [ -n "${2:-}" ] && _is_cfg_key "$2" || { log_err "Unknown setting: ${2:-}"; return 2; }; printf '%s\n' "${CFG[$2]}" ;;
    set) [ $# -ge 3 ] || { log_err "Usage: ocm config set KEY VALUE"; return 2; }
         _is_cfg_key "$2" || { log_err "Unknown setting: $2 (see ocm config list)"; return 2; }
         local v="$3"; [ "$2" = ACCOUNT ] && { v=$(account_resolve "$3") || { log_err "Account not found: $3"; return 2; }; }
         settings_validate "$2" "$v" || return 2
         [ "$2" != LISTEN ] || v=$(listen_norm "$v")
         local old=${CFG[$2]}; CFG[$2]=$v; settings_save
         _cfg_ev "$2" "$old" "$v"
         log "$2 = $( [ "$2" = SOCKS_PASS ] && echo '****' || cfg_label "$2")"
         case "$2" in WATCH|AUTOSTART) apply_service_prefs ;; esac
         _notify_watch_note "$2"
         case "$SET_NEEDS_RESTART" in *" $2 "*) svc_active && log_warn "VPN is running: takes effect after a restart (ocm restart).";; esac
         [[ "$2" =~ ^SOCKS_(USER|PASS)$ ]] && svc_active && log_warn "VPN is running: takes effect after a restart (ocm restart)."
         return 0 ;;
    *) log_err "Usage: ocm config list [-v] | get KEY | set KEY VALUE"; return 2 ;;
  esac
}

# --- Script entry point ---
main_entry() {
  case "${1:-}" in
    "")            check_root; _ensure_shortcut; while true; do main_menu; done ;;
    -h|--help|help) usage ;;
    -V|--version|version) echo "OpenConnect Master Manager v${VERSION}" ;;
    start)         shift; parse_start_opts "$@"; cmd_start "$INTERACTIVE" ;;
    restart)       shift; parse_start_opts "$@"; cmd_start "$INTERACTIVE" 1 ;;
    stop)          cmd_stop ;;
    status)        shift; cmd_status "${1:-}" ;;
    log|logs)      shift; cmd_log "$@" ;;
    doctor)        [ $# = 1 ] || { log_err "Usage: ocm doctor"; exit 2; }; cmd_doctor ;;
    heal)          shift; cmd_heal "$@" ;;
    notify)        shift; cmd_notify "$@" ;;
    config)        shift; cmd_config "$@" ;;
    accounts)      check_root; accounts_list ;;
    proxy|proxies) shift; cmd_proxy "$@" ;;
    install-service)   check_root; settings_load; install_units && log "systemd units are ready: $SVC_MAIN / $SVC_WATCH" ;;
    uninstall-service) check_root; uninstall_units; log "systemd units removed (settings and logs kept)" ;;
    _supervise)    _supervise ;;
    _watch)        _watch ;;
    _recover_net)  check_root; _recover_net ;;   # systemd ExecStopPost: restore only, no output
    _internal_*)   echo "[$VR_TAG] The legacy cron guard has been replaced by systemd auto reconnect; remove that scheduled task in menu 7." >&2; exit 0 ;;
    *)             log_err "Unknown command: $1"; echo "Run ocm -h for usage" >&2; exit 2 ;;
  esac
}
main_entry "$@"
