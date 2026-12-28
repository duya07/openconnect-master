# shellcheck shell=bash
# unit 公共部分：在断网的一次性容器里运行（由 tests/run.sh 启动，不要在宿主机上直接执行）
[ -f /.dockerenv ] && [ -d /src ] || { echo "只能在 tests/run.sh 建的容器里运行" >&2; exit 2; }
# shellcheck source=../lib/assert.sh
. /tests/lib/assert.sh
export TERM=dumb
OCM=/opt/ocm/oc_master.sh; LIB=/opt/ocm/lib.sh
ACC=/root/.vpn_accounts.env; SET=/etc/oc-master/settings.conf; LOGD=/var/log/oc-master
mkdir -p /opt/ocm /etc/oc-master /run/oc-master "$LOGD/incidents" /var/lib/oc-master/watch
cp /src/oc_master.sh "$OCM"; chmod +x "$OCM"
require "脚本末行是入口调用" [ "$(tail -n1 "$OCM")" = 'main_entry "$@"' ]
sed '$d' "$OCM" > "$LIB"

# lib <代码>：source 去掉入口的脚本后执行。errexit 关闭，用来测纯函数
lib() { bash -c '. /opt/ocm/lib.sh; set +e; eval "$1"' "$OCM" "$1"; }
# ui <代码> <输入>：同上，但保留脚本自己的 set -euo pipefail，输入按 printf 格式喂给标准输入。
# 输出（含标准错误）放进 UI_OUT，退出码放进 UI_RC
# shellcheck disable=SC2034  # UI_OUT、UI_RC 由各用例使用
ui() {
  # shellcheck disable=SC2059
  UI_OUT=$(printf "$2" | timeout 60 bash -c '. /opt/ocm/lib.sh; eval "$1"' "$OCM" "$1" 2>&1); UI_RC=$?
}
accounts() { printf '%s\n' "$@" > "$ACC"; chmod 600 "$ACC"; }
settings() { printf '%s\n' "$@" > "$SET"; chmod 600 "$SET"; }
saved() { lib "settings_load; printf '%s' \"\${CFG[$1]}\""; }

# systemctl 打桩：记录每次调用；is-active 由 /tmp/svc-active 是否存在决定
SCTL_LOG=/tmp/systemctl.log
stub_systemctl() {
  cat > /usr/local/bin/systemctl <<'S'
#!/bin/bash
echo "$*" >> /tmp/systemctl.log
[[ " $* " == *" --quiet "* ]] && exec >/dev/null
case " $* " in
  *" is-active "*) [ -e /tmp/svc-active ] && { echo active; exit 0; }; echo inactive; exit 3 ;;
  *" is-enabled "*) echo disabled; exit 1 ;;
  *" stop ocm.service "*) rm -f /tmp/svc-active; echo "stopped 1" > /run/oc-master/phase ;;
  *" restart ocm.service "*|*" start ocm.service "*) touch /tmp/svc-active; echo "up $(date +%s)" > /run/oc-master/phase ;;
esac
exit 0
S
  chmod +x /usr/local/bin/systemctl; : > "$SCTL_LOG"
}
# 造一个"正在运行"的会话：服务 active、阶段 up、state 与 pid 文件齐全，pid 指向一个名叫 openconnect 的假进程
fake_session() { # 账户序号 端口
  stub_systemctl; touch /tmp/svc-active
  mkdir -p /opt/fake; cp "$(readlink -f "$(command -v sleep)")" /opt/fake/openconnect
  /opt/fake/openconnect 600 & FAKE_OC=$!
  socat "TCP4-LISTEN:$2,bind=127.0.0.1,fork,reuseaddr" "TCP4:192.168.200.2:$2" >/dev/null 2>&1 & FAKE_SOCAT=$!
  echo "$FAKE_OC" > /run/oc_manager.pid; echo "$FAKE_SOCAT" > /run/oc_socat.pid
  printf 'MODE=netns\nACCOUNT_INDEX=%s\nVPN_PROTOCOL=anyconnect\nSOCKS_PORT=%s\nLISTEN_ADDR=127.0.0.1\nFORWARDER=socat\nKILL_SWITCH=on\n' "$(($1-1))" "$2" > /run/oc_manager.state
  echo "up $(date +%s)" > /run/oc-master/phase; sleep 1
  require "假会话的 openconnect 在运行" kill -0 "$FAKE_OC"
  require "假会话的端口 $2 在监听" kill -0 "$FAKE_SOCAT"
  require "脚本认为 VPN 在运行" lib 'svc_active && is_vpn_running'
}
alive() { kill -0 "$1" 2>/dev/null; }
is_zh() { [ "${OCM_LANG:-zh}" = zh ]; }
