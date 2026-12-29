# shellcheck shell=bash
# e2e 公共部分：在宿主上只执行 docker 命令，被测脚本只在客户端容器里跑（由 tests/run.sh 启动）
[ -n "${RUN:-}" ] && [ -n "${NET:-}" ] && [ -n "${SLOT:-}" ] || { echo "请用 tests/run.sh e2e 运行" >&2; exit 2; }
# shellcheck source=../lib/assert.sh
. "$TESTS/lib/assert.sh"
GW="$RUN-$SLOT-gw"; CL="$RUN-$SLOT-cl"
GW_IP="$SUBNET3.$((10+SLOT))"; INET_IP="$SUBNET3.$((60+SLOT))"; CL_IP="$SUBNET3.$((110+SLOT))"
# shellcheck disable=SC2034  # b14：网关的新地址；其它：回落代理的地址
GW_IP2="$SUBNET3.$((210+SLOT))"
EV=/var/log/oc-master/events.log
# shellcheck disable=SC2034  # 各用例使用
GOOD='secret\1x'

gw() { docker exec "$GW" bash -c "$1"; }
cl() { docker exec "$CL" bash -c "$1"; }
clq() { cl "$1" >/dev/null 2>&1; }
rm_ct() { docker rm -f "$1" >/dev/null 2>&1; }
_e2e_exit() { local rc=$?; rm_ct "$CL"; rm_ct "$GW"; (exit $rc); _t_on_exit; }
trap _e2e_exit EXIT

# wait_for <秒> <命令...>：每秒试一次，成功返回 0
wait_for() { local n=$1; shift; local end=$((SECONDS+n)); while [ $SECONDS -lt $end ]; do "$@" && return 0; sleep 1; done; "$@"; }

gw_up() { # [只下发的网段]
  docker run -d --init --name "$GW" --network "$NET" --ip "$GW_IP" --cap-add NET_ADMIN --device /dev/net/tun \
    -e GW_IP="$GW_IP" -e INET_IP="$INET_IP" -e ROUTES="${1:-}" -v "$TESTS":/tests:ro "$IMAGE" bash /tests/e2e/gw.sh >/dev/null || error "网关容器起不来"
}
# 新建（或重建）客户端容器。OCM_SRC 选脚本，默认中文版
cl_up() {
  rm_ct "$CL"
  docker run -d --init --name "$CL" --network "$NET" --ip "$CL_IP" --cap-add NET_ADMIN --cap-add SYS_ADMIN \
    --security-opt apparmor=unconfined --security-opt seccomp=unconfined --device /dev/net/tun \
    -v "$TESTS":/tests:ro -v "${OCM_SRC:-$OCM_ZH}":/src/oc_master.sh:ro "$IMAGE" sleep infinity >/dev/null || error "客户端容器起不来"
  cl "mount -o remount,rw /proc/sys
      mkdir -p /opt/ocm /etc/oc-master && install -m 755 /src/oc_master.sh /opt/ocm/oc_master.sh && ln -s /opt/ocm/oc_master.sh /usr/local/bin/ocm
      install -m 755 /tests/lib/systemctl /usr/local/bin/systemctl
      ip route add default via $GW_IP; echo 'nameserver $INET_IP' > /etc/resolv.conf" || error "客户端容器初始化失败"
  PIN=""; _pin() { PIN=$(cl "echo | gnutls-cli --insecure -p 443 $GW_IP 2>/dev/null | grep -o 'pin-sha256:[^ ]*' | head -1"); [ -n "$PIN" ]; }
  wait_for 30 _pin || error "网关 30 秒内没有就绪" "$(docker logs "$GW" 2>&1 | tail -n 5)"
  require "客户端能解析 gw.test" clq 'getent ahostsv4 gw.test'
  cl_account "$GOOD"; cl_conf
}
cl_account() { printf 'gw|u1|%s|%s|\n' "$1" "${2:-gw.test}" | docker exec -i "$CL" bash -c 'cat > /root/.vpn_accounts.env; chmod 600 /root/.vpn_accounts.env'; }
# 写设置文件；参数 KEY=值 追加覆盖（后写的生效）
# shellcheck disable=SC2120  # 不带参数 = 全用默认值
cl_conf() {
  { printf '%s\n' ACCOUNT=1 MODE=netns PROTOCOL=anyconnect KILL_SWITCH=on FORWARDER=socat SOCKS_PORT=8585 LISTEN=127.0.0.1 \
      'BACKOFF=2\ 2\ 2' RECONNECT_TIMEOUT=20 WATCH=off "OC_EXTRA=--servercert\\ $PIN"
    local a; for a in "$@"; do printf '%s=%q\n' "${a%%=*}" "${a#*=}"; done
  } | docker exec -i "$CL" bash -c 'cat > /etc/oc-master/settings.conf; chmod 600 /etc/oc-master/settings.conf'
}
# 按 systemd 的方式启动 / 查询 supervisor（systemctl 替身），跳过 ocm start 的等待
sup_start() { cl 'ocm install-service >/dev/null && systemctl start ocm.service' || error "supervisor 起不来"; }
sup_alive() { clq 'systemctl is-active ocm.service'; }
phase() { cl "awk '{print \$1; exit}' /run/oc-master/phase 2>/dev/null"; }
phase_is() { [ "$(phase)" = "$1" ]; }
events() { cl "cat $EV 2>/dev/null"; }
n_events() { cl "grep -cE '$1' $EV 2>/dev/null" || true; }
session_up() { [ "$(n_events " SUP up session=$1 ")" -ge 1 ]; }
kill_oc() { cl "pkill -$1 -x openconnect"; }
gw_restart() { gw 'pkill -9 -x ocserv; pkill -9 ocserv; true'; }
# 经代理访问，返回对端看到的来访地址；经 VPN 时应是 10.77.0.x
via_proxy() { cl "curl -s --max-time 8 -x socks5h://127.0.0.1:8585 http://${1:-www.example.com}/" 2>/dev/null; }
proxy_via_vpn() { [[ "$(via_proxy "${1:-}")" == 10.77.0.* ]]; }
# 回落代理：监听在 GW_IP2（和"公网"、网关都不同的地址）。同一端口再调用一次就是重新开起来
fb_proxy() { # 端口 [用户:密码]
  gw "ip addr add $GW_IP2/32 dev lo 2>/dev/null; gost -L socks5://${2:+$2@}$GW_IP2:$1 >/dev/null 2>&1 & sleep 1; kill -0 \$!" || error "网关上的回落代理起不来"; }
fb_proxy_off() { gw "pkill -f 'gost -L socks5://.*$GW_IP2:$1'"; }
proxies() { printf '%s\n' "$@" | docker exec -i "$CL" bash -c 'cat > /etc/oc-master/proxies.conf; chmod 600 /etc/oc-master/proxies.conf'; }
cl_lib() { cl 'sed "\$d" /opt/ocm/oc_master.sh > /opt/ocm/lib.sh'; }
# 隧道里连不上公网，DNS 和网关照常
no_public() { gw "iptables -I INPUT -i vpns+ -d $INET_IP -p tcp --dport 80 -j DROP; iptables -I INPUT -i vpns+ -d 1.1.1.1 -j DROP"; }
evidence() { # 失败时附上关键日志
  local l
  while IFS= read -r l; do note "$l"; done < <(cl "echo \"phase=\$(cat /run/oc-master/phase 2>/dev/null)  supervisor=\$(systemctl is-active ocm.service)\"
    grep -aE ' (SUP|WATCH|STATUS) ' $EV 2>/dev/null | tail -n ${1:-8} | cut -d' ' -f3- | cut -c1-220
    echo '-- openconnect:'; tail -n 5 /run/oc-master/oc-session.log 2>/dev/null | cut -c1-160" 2>/dev/null)
}
finish() { [ "$T_FAIL" = 0 ] || evidence 12; T_DONE=1; exit "$T_FAIL"; }
