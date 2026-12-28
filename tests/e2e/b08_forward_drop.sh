#!/bin/bash
# B8：宿主 FORWARD 默认策略是 DROP（装了 Docker / ufw 时常见）也要能连上；放行规则不累积、停止后删净
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl 'iptables -P FORWARD DROP; iptables -A FORWARD -j DROP'
F0=$(cl 'iptables -S FORWARD')
sup_start
check "能连上" wait_for 30 phase_is up
check_eq "两条带 ocm-netns 注释的规则" 2 "$(cl 'iptables -S FORWARD | grep -c ocm-netns')"
clq 'kill -9 $(cat /run/ocmtest-svc/ocm.service.pid); pkill -9 -x openconnect'; sleep 1; sup_start
again() { [ "$(n_events " SUP up session=1 ")" -ge "$1" ]; }
check "supervisor 被强杀后重新启动能连上" wait_for 30 again 2
check_eq "重复启动不累积" 2 "$(cl 'iptables -S FORWARD | grep -c ocm-netns')"
# 状态文件和 netns 都没了、规则还在：启动时不会走残留清理，只能靠加规则前先删旧的
clq 'kill -9 $(cat /run/ocmtest-svc/ocm.service.pid); pkill -9 -x openconnect; pkill -9 -x gost; pkill -9 -x socat
  ip netns del ocm_vpn_space; rm -f /var/run/oc_manager.state /var/run/oc_manager.pid; true'; sleep 1
check "强杀后旧规则还留着" [ "$(cl 'iptables -S FORWARD | grep -c ocm-netns')" = 2 ]
sup_start; check "没有残留记录时启动能连上" wait_for 30 again 3
check_eq "没有残留记录时启动也不累积" 2 "$(cl 'iptables -S FORWARD | grep -c ocm-netns')"
clq 'ocm stop'
check_eq "停止后 FORWARD 恢复原样" "$F0" "$(cl 'iptables -S FORWARD')"
finish
