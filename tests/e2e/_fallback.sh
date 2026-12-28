# shellcheck shell=bash
# 回落代理用例的公共部分。出口按对端看到的来访地址分：10.77.0.x＝VPN，INET_IP＝回落代理，CL_IP＝本机（泄漏）
# shellcheck disable=SC2034  # BADF 由各用例使用
FBF=/run/oc-master/fallback; BADF=/run/oc-master/egress-bad
fb_why() { cl "sed -n 2p $FBF 2>/dev/null"; }
fb_why_is() { [ "$(fb_why)" = "$1" ]; }
fb_why_is_any() { [ -n "$(fb_why)" ]; }
fb_name() { cl "sed -n '1s/^[^ ]* [^ ]* //p' $FBF 2>/dev/null"; }
fb_name_is() { [ "$(fb_name)" = "$1" ]; }
fb_none() { clq "[ ! -e $FBF ]"; }
fb_confirm() { clq "[ \"\$(sed -n 3p $FBF)\" = confirm ]"; }
via_fb() { [ "$(via_proxy)" = "$INET_IP" ]; }
via_none() { [ -z "$(via_proxy)" ]; }
n_is() { [ "$(n_events "$1")" -ge "$2" ]; }
ev_at() { cl "grep -E '$1' $EV | tail -n1 | grep -o ' e=[0-9]*' | cut -d= -f2"; }   # 最近一次这种事件的时刻
drop_vpn() { gw 'pkill -STOP -x ocserv; pkill -STOP ocserv; true'; kill_oc KILL; }
vpn_back() { gw 'pkill -CONT ocserv; true'; }
# 持续请求：每次的时刻和出口写进 /tmp/ask.log
ask_start() { docker exec -d "$CL" bash -c 'while :; do r=$(curl -s --max-time 3 -x socks5h://127.0.0.1:8585 http://ip.test/) && [ -n "$r" ] || r=FAIL; echo "$(date +%s) $r"; sleep 0.2; done > /tmp/ask.log'; }
ask() { cl "awk -v a=$1 -v b=$2 '\$1>=a && \$1<=b {print \$2}' /tmp/ask.log"; }   # 一段时间里的出口
now() { cl 'date +%s'; }
