#!/bin/bash
# B1：能登录但出不了公网时，ocm start 如实说明并以 4 退出，VPN 留在后台
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_conf WATCH=on   # 重连由观察服务发起，关着它就不会重试
gw "iptables -I INPUT -i vpns+ -d $INET_IP -j DROP"
T0=$SECONDS; OUT=$(cl 'ocm start 2>&1'); RC=$?; T=$((SECONDS-T0))
require "隧道本身已建立" session_up 1
require "经代理确实访问不了公网" [ -z "$(via_proxy)" ]
check_eq "退出码 4" 4 "$RC"
check_has "说明能登录但出不了公网" "已登录 VPN，但访问不了公网。" "$OUT"
check_has "说明后台会继续重试" "后台会继续重试，间隔逐步拉长到 1 小时。" "$OUT"
check_has "给出下一步" "查原因：ocm doctor    放弃：ocm stop" "$OUT"
check_lacks "不谎报已连接" "VPN 已连接" "$OUT"
check "整个 start 在 45 秒内结束（用了 ${T}s）" [ "$T" -le 45 ]
check "VPN 仍在后台运行" sup_alive
finish
