#!/bin/bash
# 对照：netns + 断线保护 + 正确密码。能连上、代理真的走 VPN、停止后不留残余。中英两版各跑一遍
. "$(dirname "$0")/_lib.sh"
gw_up
for v in zh en; do
  OCM_SRC=$OCM_ZH; [ $v = en ] && OCM_SRC=$OCM_EN
  cl_up; sup_start
  check "[$v] 30 秒内连上" wait_for 30 phase_is up
  check "[$v] 代理流量从 VPN 地址出去" wait_for 10 proxy_via_vpn
  check "[$v] ocm stop 退出码 0" clq 'ocm stop'
  check_eq "[$v] 停止后没有残留进程" "" "$(cl 'ps -eo comm= | grep -E "^(openconnect|gost|socat)$"')"
  check "[$v] 停止后 netns、网卡、NAT 规则都清掉" clq '! ip netns list | grep -q ocm_ && ! ip link show veth_ocm_h && ! iptables -t nat -S | grep -q 192.168.200'
  check "[$v] 停止后阶段是 stopped" phase_is stopped
done
finish
