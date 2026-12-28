#!/bin/bash
# B5：开机时网关域名解析不到、或还没有默认路由，要等，不能直接放弃
. "$(dirname "$0")/_lib.sh"
gw_up
svc_log() { cl 'cat /run/ocmtest-svc/ocm.service.log'; }

cl_up; gw 'touch /run/gw/dns-off; pkill -x dnsmasq'
require "网关域名确实解析不到" [ -z "$(cl 'getent ahostsv4 gw.test')" ]
sup_start; sleep 12
check "解析不到：进程还在等" sup_alive
check_eq "解析不到：阶段是 connecting" connecting "$(phase)"
check_has "解析不到：日志写明在等什么" "网关 gw.test 暂时解析不到" "$(svc_log)"
gw 'rm -f /run/gw/dns-off'
check "解析恢复后自动连上" wait_for 60 phase_is up

for m in netns default; do
  cl_up; cl_conf MODE=$m; cl 'ip route del default'
  sup_start; sleep 12
  check "没有默认路由（$m）：进程还在等" sup_alive
  check_eq "没有默认路由（$m）：阶段是 connecting" connecting "$(phase)"
  check_has "没有默认路由（$m）：日志写明在等什么" "还没有默认路由" "$(svc_log)"
  cl "ip route add default via $GW_IP"
  check "路由出现后自动连上（$m）" wait_for 60 phase_is up
done

cl_up; cl 'ip route del default'; sup_start; sleep 8
T0=$SECONDS; clq 'ocm stop'
check "等待期间 ocm stop 5 秒内结束" [ $((SECONDS-T0)) -le 5 ]
check_eq "停止后阶段" stopped "$(phase)"

cl_up; cl ': > /root/.vpn_accounts.env'; sup_start; sleep 3
check_eq "账户缺失仍以 3 退出，不等待" 3 "$(cl 'cat /run/ocmtest-svc/ocm.service.rc')"
finish
