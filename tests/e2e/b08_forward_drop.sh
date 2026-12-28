#!/bin/bash
# B8：宿主 FORWARD 默认策略是 DROP（装了 Docker / ufw 时常见）也要能连上；放行规则不累积、停止后删净
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl 'iptables -P FORWARD DROP; iptables -A FORWARD -j DROP'
F0=$(cl 'iptables -S FORWARD')
sup_start
check "能连上" wait_for 30 phase_is up
check_eq "两条带 ocm-netns 注释的规则" 2 "$(cl 'iptables -S FORWARD | grep -c ocm-netns')"
clq 'kill -9 $(cat /run/ocmtest-svc/ocm.service.pid); pkill -9 -x openconnect'; sleep 1; sup_start
again() { [ "$(n_events " SUP up session=1 ")" -ge 2 ]; }
check "supervisor 被强杀后重新启动能连上" wait_for 30 again
check_eq "重复启动不累积" 2 "$(cl 'iptables -S FORWARD | grep -c ocm-netns')"
clq 'ocm stop'
check_eq "停止后 FORWARD 恢复原样" "$F0" "$(cl 'iptables -S FORWARD')"
finish
