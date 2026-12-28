#!/bin/bash
# B：观察服务因「只是出不了公网」软重连时，在结束 openconnect 之前写 egress-bad；别的情况都不写。用假时钟走真的观察主循环
. /tests/unit/_lib.sh
BAD=$(lib 'echo "$EGRESS_BAD"'); STF=/run/oc_manager.state
# sim <REASON> [状态] [追加的设置]：正常一次之后一直异常，每 30 秒采一次样，共 5 分钟。/tmp/kills 每行：时刻、那一刻 egress-bad 在不在
sim() {
  settings DEGRADED_WAIT=90 "${3:-ACCOUNT=1}"; rm -f "$BAD" /var/lib/oc-master/watch/*; : > /tmp/kills
  printf 'MODE=%s\nKILL_SWITCH=%s\nSOCKS_PORT=8585\n' "${MODE:-netns}" "${KS:-proxy}" > $STF; echo "up 1" > /run/oc-master/phase
  R=$1 C=${2:-DEGRADED} M=${MODE:-netns} B=$BAD lib 'echo 1000000 > /tmp/clock; settings_load
    now_s() { cat /tmp/clock; }; sleep() { :; }; svc_active() { return 0; }; snapshot() { :; }; disk_guard() { :; }; pgrep() { return 0; }
    kill() { [ "$1" = -0 ] || echo "$(( $(cat /tmp/clock) - 1000000 )) $([ -e "$B" ] && echo 有 || echo 没有)" >> /tmp/kills; }
    sample() {
      TICK=$((TICK+1)); [ $TICK -le 11 ] || { builtin kill -TERM $$; exit; }
      S_E=$((1000000 + TICK*30)); echo $S_E > /tmp/clock; CAND=$C; REASON=$R; [ $TICK -gt 1 ] || { CAND=UP; REASON=""; }; ST_MODE=$M
      S_OCPID=100; S_OCAGE=500; S_SESS=500; ST_HAVE=1; LINE="ts st=$CAND"; S_EG="-"; S_GWTCP=5ms; S_GWIP=1.2.3.4; S_TUNIP=-; S_NAT=1; S_FWD=1; S_VETH=1; S_SOCKS=204; S_SOCKSMS=1; S_TPING=-; S_RX=-; S_TX=-; S_TUN=tun0; S_TUNST=UP; S_GWPING=-
    }
    src=$(declare -f _watch_loop | sed "s/left=.*end - .*/left=0;/"); [[ "$src" == *"left=0;"* ]] || exit 9
    eval "$src"; _watch_loop' >/dev/null 2>&1; local rc=$?; require "场景跑到了结尾（rc=$rc）" [ $rc = 0 ]
}
kicks() { wc -l < /tmp/kills; }
no() { # 说明 REASON [状态] [设置]：照样软重连，但不写
  sim "$2" "${3:-DEGRADED}" "${4:-ACCOUNT=1}"; require "对照：$1，照样软重连" [ "$(kicks)" -ge 1 ]; check "$1：不写" [ ! -e "$BAD" ]; }

sim 'no-egress(public:000)'; require "对照：发起了软重连" [ "$(kicks)" -ge 1 ]
check "只是出不了公网：写了" [ -e "$BAD" ]; check_eq "结束 openconnect 之前就写好" "有" "$(head -n1 /tmp/kills | cut -d' ' -f2)"
check_eq "权限 600" 600 "$(stat -c %a "$BAD")"; check "内容是时间和原因" grep -qE '^10[0-9]{5} no-egress\(public:000\)$' "$BAD"; check "没有留下临时文件" [ ! -e "$BAD.tmp" ]
sim 'no-egress(public:200)'; check "测试网页返回别的状态码：也写" [ -e "$BAD" ]
no "前面夹带别的原因" 'tun-down,no-egress(public:000)'
no "后面夹带别的原因" 'no-egress(public:000),x'
no "附加探测地址不通" 'no-egress(extra:000)'
no "别的故障" 'gost-gone'
no "代理没走 VPN" 'socks-egress==host-egress(192.0.2.1)' FALLBACK
KS=on no "断线保护是「开」" 'no-egress(public:000)'; KS=off no "断线保护是「关」" 'no-egress(public:000)'; MODE=default no "整机模式" 'no-egress(public:000)'
sim 'no-egress(public:000)' DEGRADED AUTO_RECONNECT=off; check_eq "自动重连关着：不软重连" 0 "$(kicks)"; check "自动重连关着：不写" [ ! -e "$BAD" ]

# 观察服务关着：设置里 WATCH=off 时它不会被启动，也就没有人写
stub_systemctl; touch /etc/systemd/system/ocm-watch.service
lib 'CFG[WATCH]=off; CFG[AUTOSTART]=off; apply_service_prefs'; check "WATCH=off：观察服务被停用" grep -q '^disable --now ocm-watch.service' /tmp/systemctl.log
check_lacks "WATCH=off：不会启动观察服务" " start ocm-watch.service" " $(cat /tmp/systemctl.log)"

# 清理：重新启动、停止都删
echo "1 x" > "$BAD"; rm -f $STF; lib 'cmd_stop' >/dev/null 2>&1; check "停止后删掉" [ ! -e "$BAD" ]
accounts 'A|u|p|a.example.com|'; settings ACCOUNT=1 KILL_SWITCH=on; echo "1 x" > "$BAD"
lib 'start_preflight() { :; }; install_units() { :; }; start_follow() { return 1; }
  systemctl() { case "$1" in is-active) return 3 ;; start) if [ -e "$EGRESS_BAD" ]; then echo 还在; else echo 没了; fi > /tmp/at-start ;; esac; return 0; }; cmd_start' >/dev/null 2>&1
check_eq "重新启动：起服务之前就删掉" "没了" "$(cat /tmp/at-start 2>/dev/null)"
finish
