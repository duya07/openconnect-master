#!/bin/bash
# B1：出不了公网时，两次软重连之间至少隔 5 分钟（真实机器上 8 天踢了约 2300 次）。约 6 分钟
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_conf WATCH=on SAMPLE_INTERVAL=5 DEGRADED_WAIT=10
gw "iptables -I INPUT -i vpns+ -d $INET_IP -j DROP"
sup_start
require "隧道本身已建立" wait_for 30 session_up 1
kicks() { n_events ' WATCH restart-request '; }
kicked() { [ "$(kicks)" -ge "$1" ]; }
require "故障持续后会发起第 1 次软重连" wait_for 200 kicked 1
T0=$SECONDS
if wait_for 240 kicked 2; then fail "第 1 次软重连后 240 秒内不再踢" "第 2 次发生在 $((SECONDS-T0)) 秒后"; else pass "第 1 次软重连后 240 秒内不再踢"; fi
check_has "原因以 no-egress 开头" "no-egress" "$(events | grep 'WATCH restart-request' | tail -n1)"
finish
