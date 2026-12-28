#!/bin/bash
# 对照：整机模式正常连接与停止，默认路由和 DNS 恢复原样
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_conf MODE=default
R0=$(cl 'ip -4 route show default'); D0=$(cl 'cat /etc/resolv.conf')
sup_start
check "30 秒内连上" wait_for 30 phase_is up
check_has "默认路由走隧道" "dev ocmtun0" "$(cl 'ip -4 route show default')"
check "ocm stop 退出码 0" clq 'ocm stop'
check_eq "默认路由恢复" "$R0" "$(cl 'ip -4 route show default')"
check_eq "DNS 恢复" "$D0" "$(cl 'cat /etc/resolv.conf')"
check_eq "SSH 保护规则清掉" 0 "$(cl 'ip rule | grep -c vps_return4')"
finish
