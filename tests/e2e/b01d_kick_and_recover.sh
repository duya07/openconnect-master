#!/bin/bash
# B1：按节奏的软重连不占每小时次数；等待期间隧道在线，出口恢复后能自己发现并清零。约 2.5 分钟
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_conf WATCH=on SAMPLE_INTERVAL=5 DEGRADED_WAIT=10 MAX_PER_HOUR=1
gw "iptables -I INPUT -i vpns+ -d $INET_IP -j DROP"
sup_start
require "隧道本身已建立" wait_for 30 session_up 1
kicked() { [ "$(n_events ' WATCH restart-request ')" -ge 1 ]; }
require "发起第 1 次软重连" wait_for 200 kicked
check "MAX_PER_HOUR=1 时仍能马上重连" wait_for 30 session_up 2
check_eq "没有触发每小时上限" 0 "$(n_events ' SUP rate-limited ')"
S=$(cl 'ocm status')
check_has "状态页说明" "已登录，但出不了公网（已持续" "$S"
check_has "状态页写出第几次重连" "第 1 次重连，下次约" "$S"
out() { cl 'cat /var/lib/oc-master/watch/outage'; }
P=$(cl 'cat /run/oc_manager.pid')
gw 'iptables -F INPUT'
recovered() { [[ "$(out)" == "0 1 "* ]]; }
check "出口恢复后判定故障结束" wait_for 60 recovered
check_eq "没有为此重连（隧道一直在线）" "$P" "$(cl 'cat /run/oc_manager.pid')"
check_lacks "状态页恢复正常" "出不了公网" "$(cl 'ocm status')"
clq 'ocm stop'; gone() { clq '[ ! -e /var/lib/oc-master/watch/outage ]'; }
check "停止后清掉故障状态" wait_for 40 gone
finish
