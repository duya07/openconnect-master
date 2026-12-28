#!/bin/bash
# 停止后立刻又启动、观察服务没采到停止：状态页和 STATUS 事件的时长从新会话起算；同一会话内的软重连不清零，软重连节奏不变
# 用假时钟走真的观察主循环：sample 按场景给结果，sleep 只拨快时钟
. /tests/unit/_lib.sh
W=/var/lib/oc-master/watch; RP=/run/oc-master/run.conf; EVF=$LOGD/events.log
# 场景：每行「时刻 状态 openconnect的PID [这一刻之前写 run.conf 的时刻]」，时刻都是相对 T0 的秒数
T0=1700000000
sim() {
  printf '%s\n' "$1" > /tmp/scene; : > /tmp/kills; : > "$EVF"; rm -f "$W/outage" "$W/current" "$RP"
  echo "up 1" > /run/oc-master/phase; touch /run/oc_manager.state
  lib "T0=$T0; NOW=\$T0; echo \$T0 > /tmp/clock"'
    settings_defaults; N=0
    now_s() { cat /tmp/clock; }
    sleep() { :; }; svc_active() { return 0; }; snapshot() { :; }; disk_guard() { :; }; pgrep() { return 0; }
    kill() { [ "$1" = -0 ] || echo "$(( $(cat /tmp/clock) - T0 )) $*" >> /tmp/kills; }
    sample() {
      N=$((N+1)); TICK=$((TICK+1)); local l at pid rp; l=$(sed -n "${N}p" /tmp/scene); [ -n "$l" ] || { builtin kill -TERM $$; exit; }
      read -r at CAND pid rp <<<"$l"; echo $((T0+at)) > /tmp/clock; [ -z "$rp" ] || touch -d "@$((T0+rp))" "$RUN_PROFILE"
      S_E=$((T0+at)); S_OCPID=$pid; S_OCAGE=500; S_SESS=500; ST_HAVE=1; REASON=""; case "$CAND" in DEGRADED) REASON="no-egress(public:000)" ;; esac
      LINE="ts st=$CAND"; S_EG="-"; S_GWTCP=5ms; S_GWIP=1.2.3.4; S_TUNIP=-; S_NAT=1; S_FWD=1; S_VETH=1; S_SOCKS=204; S_SOCKSMS=1; S_TPING=-; S_RX=-; S_TX=-; S_TUN=tun0; S_TUNST=UP; S_GWPING=-
    }
    # 主循环里两次采样之间的等待：直接跳过
    local_src=$(declare -f _watch_loop | sed "s/left=.*end - .*/left=0;/"); [[ "$local_src" == *"left=0;"* ]] || exit 9
    eval "$local_src"
    _watch_loop' >/dev/null 2>&1
  local rc=$?; require "场景跑到了结尾（rc=$rc）" [ $rc = 0 ]
}
cur() { local s h _; read -r s h _ < "$W/current"; echo "$s $((h-T0))"; }
held() { grep -a "STATUS from=$1 to=$2 " "$EVF" | grep -o ' held=[0-9]*' | cut -d= -f2 | tr '\n' ' '; }

sim $'0 UP 100 -50\n30 UP 100\n7200 UP 100'
require "对照：没有换会话时，时长从头算到底" [ "$(cur)" = "UP 0" ]
check_eq "对照：没有多余的 STATUS 事件" "" "$(held UP UP)"

sim $'0 UP 100 -50\n7200 UP 100\n7230 UP 200 7210\n7260 UP 200'
check_eq "没采到停止就换了会话：已持续从新会话起算" "UP 7210" "$(cur)"
check_eq "上一次会话单独结算，只记一次" "7210 " "$(held UP UP)"
sim $'0 UP 100 -50\n7200 UP 100\n7230 UP 200 7210\n7300 STOPPED -'
check_eq "之后停止：STATUS 事件的 held 只算新会话" "90 " "$(held UP STOPPED)"
R=$(lib "now_s() { echo $((T0+7300)); }; cmd_report 7 --full")
check "诊断报告的在线时长不丢也不重复（7300 秒）" grep -q 'UP=2h01m' <<<"$R"

sim $'0 UP 100 -50\n7200 UP 100\n7230 UP 200\n7260 UP 201'
check_eq "同一会话内软重连（进程换了、run.conf 没变）：不清零" "UP 0" "$(cur)"
sim $'0 UP 100 -50\n60 STOPPED -\n120 UP 200 100\n150 UP 200'
check_eq "正常采到停止：从重新连上算起，不多记" "UP 120 " "$(cur) $(held UP UP)"
sim $'0 UP 100 -50\n60 STOPPED -\n120 STOPPED - 110\n150 STOPPED -'
check_eq "已停止时写了 run.conf（正在启动）：停止时长不清零" "STOPPED 60" "$(cur)"

# 节奏：出口变成本机时 20 秒后重连，看的是状态何时开始，换会话不重新等；出口不通时 90 秒
sim $'0 FALLBACK 100 -50\n10 FALLBACK 200 5\n22 FALLBACK 200'
check_eq "出口变成本机：换了会话也还是第 20 秒后重连" "22 -TERM 200" "$(cat /tmp/kills)"
S=$'0 DEGRADED 100 -50'; for i in $(seq 10 10 450); do S+=$'\n'"$i DEGRADED 100"; done
sim "$S"; check_eq "出口不通：第 90 秒、再过 5 分钟重连" "90 -TERM 100 390 -TERM 100 " "$(tr '\n' ' ' < /tmp/kills)"
finish
