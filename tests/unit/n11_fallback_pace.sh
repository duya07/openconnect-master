#!/bin/bash
# B：登录着的时候多久测一次、几次才切回、什么时候改按出不了公网。用假时钟走真的 fb_up_tick；代理、转发规则、探测结果是替身。真 VPN 的部分在 e2e n08、n09
. /tests/unit/_lib.sh
BAD=$(lib 'echo "$EGRESS_BAD"'); FB=$(lib 'echo "$FB_STATE_FILE"')
# sim <原因 down|egress|none> <每次探测的结果，0=通，用完后重复最后一个> <走几秒> [每秒执行的代码，秒数在 $s]
# 输出 /tmp/probes（每次探测在第几秒）、/tmp/evs（事件）、/tmp/states（状态文件第 2、3 行的变化）
sim() {
  rm -f "$BAD" "$FB"; : > /tmp/probes; : > /tmp/evs; : > /tmp/states; tr ' ' '\n' <<<"$2" > /tmp/plan; [ "$1" = down ] || echo "1 x" > "$BAD"
  W=$1 N=$3 EACH=${4:-:} lib 'set +e; settings_defaults; FB_MODE=1; EVER_UP=1; PLANNED_SENT=0; SUP_STOP=0; FB_DEF=1; LIVE[EGRESS_CHECK]=auto; LIVE_AT=x; s=0; P=0
    now_s() { echo $((1000000+s)); }; cfg_stamp() { echo x; }; ev() { echo "$s $*" >> /tmp/evs; }; sup_log() { :; }; _fb_redirect() { :; }; _fb_gost_up() { return 0; }; sup_run() { "$@"; }; _tcp_probe() { return 0; }
    fb_engage() { FB_ACTIVE=1; FB_NAME=a; FB_ADDR=192.0.2.9:1080; FB_SINCE=$(now_s); FB_WHY=$(fb_reason); FB_OK=0; fb_state_write; echo "$s engage $FB_WHY" >> /tmp/evs; }
    _fb_probe_start() { local r; P=$((P+1)); echo "$s" >> /tmp/probes; r=$(sed -n "${P}p" /tmp/plan); [ -n "$r" ] || r=$(tail -n1 /tmp/plan); ( exit "$r" ) & FB_PROBE=$!; sleep 0.1; }
    [ "$W" = none ] || fb_engage; last=""
    while [ $s -le "$N" ]; do eval "$EACH"; fb_up_tick; now=$(sed -n 2,3p "$FB_STATE_FILE" 2>/dev/null | tr "\n" " "); [ "$now" = "$last" ] || echo "$s ${now:-无}" >> /tmp/states; last=$now; s=$((s+1)); done' >/tmp/sim.out 2>&1
}
probes() { tr '\n' ' ' < /tmp/probes; }; st() { sed 's/ *$//' /tmp/states | tr '\n' ';'; }; evs() { grep -c "$1" /tmp/evs; }

sim down 0 20; check_eq "普通掉线：登录后马上测，通 1 次就切回" "0 down;1 无;" "$(st)"
check_has "切回的事件带原因" "SUP fallback off reason=down cause=vpn-up proxy=a" "$(cat /tmp/evs)"; check_eq "切回后不再测" "0 " "$(probes)"
sim down "1 1 0" 20; check_eq "普通掉线：没通之前每 5 秒测一次" "0 5 10 " "$(probes)"; check_eq "普通掉线：不通 2 次后通了，照样切回，不改原因" "0 down;11 无;" "$(st)"
sim down 1 80; check_eq "普通掉线：连续 3 次不通，改按出不了公网" "0 down;11 egress;" "$(st)"; check "同时写下 egress-bad" [ -e "$BAD" ]; check_eq "改了以后每 30 秒测一次" "0 5 10 41 71 " "$(probes)"; check_eq "没有切换过" 0 "$(evs 'fallback off')"
sim down 1 40 'PLANNED_SENT=1'; check_eq "正在定时重连：不通不计数，不改原因" "0 down;" "$(st)"
sim down 1 40 '[ $s != 3 ] || echo "1 x" > "$EGRESS_BAD"'; check_eq "见到观察服务写的 egress-bad：马上改原因" "0 down;3 egress;" "$(st)"

sim egress 0 70; check_eq "出不了公网：每 30 秒测一次" "0 30 " "$(probes)"; check_eq "出不了公网：第 1 次通进入确认期，第 2 次才切回" "0 egress;1 egress confirm;31 无;" "$(st)"; check "切回时删掉 egress-bad" [ ! -e "$BAD" ]
sim egress "0 1 0 0" 130; check_eq "只通 1 次不切回，中间断过要重新数" "0 egress;1 egress confirm;31 egress;61 egress confirm;91 无;" "$(st)"
sim none 1 5; check_eq "登录着见到 egress-bad：接通" "0 egress;" "$(st)"
sim egress 1 20 '[ $s != 7 ] || LIVE[EGRESS_CHECK]=off'; check_eq "运行中改成不检查：马上切回" "0 egress;7 无;" "$(st)"; check "也删掉 egress-bad" [ ! -e "$BAD" ]; check_has "事件写明为什么" "reason=egress cause=check-not-public" "$(cat /tmp/evs)"
finish
