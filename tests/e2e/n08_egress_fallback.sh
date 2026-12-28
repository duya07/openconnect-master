#!/bin/bash
# B：能登录但出不了公网 → 走回落代理 → 重新登录后保持 → 连续 2 次通才切回；代理断了换下一个，全断则失败；定时重连不切回。全程持续请求，出口不能是本机。约 6 分钟
. "$(dirname "$0")/_lib.sh"; . "$(dirname "$0")/_fallback.sh"
gw_up; gw 'ip addr add 1.1.1.1/32 dev lo'; fb_proxy 1080; fb_proxy 1081; cl_up
cl "sed -i 's/^SESSION_RESTART_MIN=600/SESSION_RESTART_MIN=20/' /opt/ocm/oc_master.sh; grep -q '^SESSION_RESTART_MIN=20' /opt/ocm/oc_master.sh" || error "改不了定时重连的下限"
cl_conf KILL_SWITCH=proxy WATCH=on SAMPLE_INTERVAL=5 DEGRADED_WAIT=10; proxies "甲|socks5|$GW_IP2|1080" "乙|socks5|$GW_IP2|1081"
sup_start; require "能连上" wait_for 30 phase_is up; ask_start
require "对照：正常时走 VPN" proxy_via_vpn; require "对照：不经代理就是本机地址（泄漏能看出来）" [ "$(cl "curl -s --max-time 5 http://ip.test/")" = "$CL_IP" ]
T_BAD=$(now); no_public
require "出不了公网 → 接通回落代理" wait_for 200 fb_why_is egress
check "事件写明原因，不带密码" [ "$(n_events ' SUP fallback on proxy=甲 .*reason=egress')" -ge 1 ]
check "对应的 egress-bad 在" clq "[ -e $BADF ]"; check "经代理能上网了，走的是回落代理" via_fb; T_ON=$(now)
require "重新登录成功" wait_for 60 session_up 2; sleep 12
check "重新登录后保持回落" fb_why_is egress; check "阶段是已连接" phase_is up; check "仍走回落代理" via_fb
D=$(cl 'ocm doctor 2>&1'); check_has "体检：说清 VPN 卡在哪" "❌ VPN 能解析域名，但连不上公网：" "$D"; check_has "体检：说现在走谁" "➖ 现在走回落代理：甲" "$D"; check_lacks "体检：不说能访问公网" "能访问公网" "$D"
S=$(cl 'ocm status 2>&1'); check_has "ocm status：出不了公网、走回落代理" "出不了公网，正在走回落代理：" "$S"; check_lacks "ocm status：不再说已登录但" "已登录，但" "$S"
 check_eq "没有切回过" 0 "$(n_events ' SUP fallback off ')"

# 在线期间代理断了：换下一个；全断：请求失败；恢复：再接上
fb_proxy_off 1080; check "甲断了 → 换到乙" wait_for 40 fb_name_is 乙; check "换代理的事件带原因" [ "$(n_events ' SUP fallback on proxy=乙 .*reason=egress')" -ge 1 ]; check "走的是乙" wait_for 5 via_fb
fb_proxy_off 1081; check "全断了 → 停用" wait_for 40 fb_none; T_NO=$(now); check "全断：egress-bad 还在，会继续找" clq "[ -e $BADF ]"; sleep 6; check "全断：请求失败" via_none; T_NO2=$(now)
fb_proxy 1081; check "乙恢复 → 又接上" wait_for 40 fb_name_is 乙; check "又走回落代理" wait_for 5 via_fb

# 定时重连：正常登出再登录，不切回
N=$(n_events ' SUP up '); OFF=$(n_events ' SUP fallback off '); cl 'ocm config set SESSION_RESTART 1m' >/dev/null 2>&1
require "遇到定时重连" wait_for 120 n_is ' SUP exit .*kind=planned' 1; cl 'ocm config set SESSION_RESTART off' >/dev/null 2>&1
require "定时重连后又登录了" wait_for 40 n_is ' SUP up ' $((N+1)); sleep 8; check "定时重连后仍走回落代理" fb_why_is egress; check_eq "定时重连没有引起切回" "$OFF" "$(n_events ' SUP fallback off ')"

# 恢复：只通 1 次不切；连续 2 次、相隔 30 秒才切
gw 'iptables -F INPUT'; require "测通第 1 次：进入确认期" wait_for 60 fb_confirm; check "确认期还走回落代理" via_fb
unconfirmed() { [ "$(cl "sed -n 2,3p $FBF")" = egress ]; }; no_public; check "第 2 次没通：不切回，确认标记撤掉，重新数" wait_for 50 unconfirmed; sleep 3; check "没切回" fb_why_is egress; check_eq "只通 1 次没有切回" "$OFF" "$(n_events ' SUP fallback off ')"
gw 'iptables -F INPUT'; require "再次测通第 1 次" wait_for 60 fb_confirm; T1=$(now)
S=$(cl 'ocm status 2>&1'); D=$(cl 'ocm doctor 2>&1'); check_has "确认期 ocm status" "VPN 已恢复，确认稳定后切回；" "$S"; check_has "确认期体检" "✅ VPN：已恢复，确认稳定后切回" "$D"; check_has "确认期体检：现在走谁" "➖ 现在走回落代理：乙" "$D"
require "连续 2 次通：切回" wait_for 60 fb_none; T2=$(ev_at ' SUP fallback off '); check "两次相隔约 30 秒（$((T2-T1))）" [ $((T2-T1)) -ge 25 -a $((T2-T1)) -le 45 ]
check "切回后走 VPN" proxy_via_vpn; check "egress-bad 删掉了" clq "[ ! -e $BADF ]"; check_eq "切回的事件带原因" 1 "$(n_events ' SUP fallback off reason=egress cause=vpn-up ')"
sleep 4; T_END=$(now)

# 出口：全程没有本机地址；各阶段符合预期
require "请求一直在发" [ "$(cl 'wc -l < /tmp/ask.log')" -gt 200 ]
check_eq "全程出口都不是本机，也没有意料之外的地址" "" "$(ask "$T_BAD" "$T_END" | grep -v "^FAIL$\|^10\.77\.0\.\|^${INET_IP//./\\.}\$" | sort | uniq -c)"
check_eq "接通之前（VPN 不通）全部失败" "FAIL" "$(ask $((T_BAD+4)) $((T_ON-20)) | sort -u)"
check_eq "代理全断期间全部失败" "FAIL" "$(ask $((T_NO+1)) $((T_NO2-1)) | sort -u)"
check "切回途中两种出口都出现过" [ "$(ask $((T2-10)) $((T2+4)) | grep -v FAIL | cut -d. -f1 | sort -u | wc -l)" = 2 ]
P=$(cl 'ocm log report 7 --full'); check_has "日志报告照常统计" "回落代理" "$P"
finish
