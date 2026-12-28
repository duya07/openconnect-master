#!/bin/bash
# B1/B6：各种出口检查方式下 ocm start 的结果，以及观察服务的判定
. "$(dirname "$0")/_lib.sh"
start() { OUT=$(cl 'ocm start 2>&1'); RC=$?; }
last() { cl 'tail -n1 /var/log/oc-master/samples.log 2>/dev/null'; }
st_is() { [[ "$(last)" == *" st=$1 "* ]]; }
W=(WATCH=on SAMPLE_INTERVAL=5)
block() { gw "iptables -I INPUT -d $INET_IP -p tcp --dport 80 -j DROP"; }

gw_up 10.88.0.0/16
cl_up; cl_conf "${W[@]}"; start
check_eq "部分网段：start 退出码 0" 0 "$RC"
check_has "部分网段：说明不检查公网出口" "此 VPN 只接管部分网段，不检查公网出口。" "$OUT"
check "部分网段：观察服务判定 UP" wait_for 30 st_is UP
check_has "部分网段：不检查出口" "chk=none" "$(last)"
sleep 12; check "部分网段：持续判定 UP，不算出口变成本机" st_is UP
check_has "部分网段：状态页也说明" "此 VPN 只接管部分网段，不检查公网出口。" "$(cl 'ocm status')"
check_eq "部分网段：没有为判断出口发请求" "" "$(gw 'grep generate_204 /run/gw/http.log')"

cl_up; cl_conf "${W[@]}" EXTRA_PROBE_URL=http://10.88.0.1/x; start
check_eq "部分网段 + 附加地址可达：退出码 0" 0 "$RC"
check "部分网段 + 附加地址可达：UP" wait_for 30 st_is UP
cl_up; cl_conf "${W[@]}" EXTRA_PROBE_URL=http://10.88.0.1/broken; start
check_eq "附加地址返回 503：退出码 4" 4 "$RC"
check_has "附加地址返回 503：说明是附加地址" "已登录 VPN，但附加探测地址访问不了。" "$OUT"
why() { [[ "$(last)" == *"why=no-egress(extra:503)"* ]]; }
check "附加地址返回 503：原因以 no-egress 开头" wait_for 30 why

rm_ct "$GW"; gw_up; cl_up; gw "echo www.gstatic.com > /run/gw/hijack"; start
check_eq "gstatic 被劫持、备用地址正常：退出码 0" 0 "$RC"
cl_up; gw "echo cp.cloudflare.com >> /run/gw/hijack"; start
check_eq "两个地址都被劫持成 200：退出码 4" 4 "$RC"
gw ': > /run/gw/hijack'

cl_up; cl_conf "${W[@]}" FORWARDER=iptables; start
check_eq "iptables 转发：退出码 0" 0 "$RC"
check "iptables 转发：观察服务判定 UP" wait_for 30 st_is UP

cl_up; cl_conf MODE=default; start
check_eq "整机模式正常：退出码 0" 0 "$RC"
check_eq "整机模式正常：保底任务已撤" "" "$(cl 'atq')"

block
cl_up; cl_conf MODE=default "${W[@]}"; start
check_eq "整机模式出不了公网：退出码 4" 4 "$RC"
check_has "整机模式出不了公网：说明保底任务保留" "保底任务保留：到时会自动停止 VPN。" "$OUT"
check "整机模式出不了公网：保底任务还在" [ -n "$(cl 'atq')" ]
why() { [[ "$(last)" == *"why=no-egress(public:000)"* ]]; }
check "整机模式：观察服务也判 no-egress" wait_for 40 why

cl_up; cl_conf "${W[@]}" EGRESS_CHECK=off; start
check_eq "不检查：退出码 0" 0 "$RC"
check "不检查：公网不通也判 UP" wait_for 30 st_is UP
finish
