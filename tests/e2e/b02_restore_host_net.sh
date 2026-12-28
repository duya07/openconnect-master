#!/bin/bash
# B2：整机模式下 openconnect（或连同 supervisor）被强杀后，ocm stop 要把默认路由和 DNS 恢复原样
. "$(dirname "$0")/_lib.sh"
gw_up
prep() { # 起一个整机模式会话并记下原来的网络
  cl_up; cl_conf MODE=default BACKOFF=60
  [ "${1:-}" != link ] || cl "mkdir -p /run/res && cat /etc/resolv.conf > /run/res/real.conf && umount /etc/resolv.conf && rm -f /etc/resolv.conf && ln -s /run/res/real.conf /etc/resolv.conf" || error "换成符号链接失败"
  R0=$(cl 'ip -4 route show default'); D0=$(cl 'cat /etc/resolv.conf')
  sup_start; require "整机模式能连上" wait_for 30 phase_is up
  require "默认路由已走隧道" clq 'ip -4 route show default | grep -q "dev ocmtun0"'
  require "resolv.conf 已被 VPN 改写" clq 'grep -q VPNC_GENERATED /etc/resolv.conf'
}
verify() {
  check_eq "$1：默认路由恢复" "$R0" "$(cl 'ip -4 route show default')"
  check_eq "$1：DNS 恢复" "$D0" "$(cl 'cat /etc/resolv.conf')"
  check_eq "$1：SSH 保护规则清掉" 0 "$(cl 'ip rule | grep -c vps_return4')"
}
retrying() { [ "$(n_events ' SUP retry ')" -ge 1 ]; }

prep; kill_oc KILL; require "进入退避等待" wait_for 15 retrying
clq 'ocm stop'; verify "强杀 openconnect 后停止"

prep link; cl 'kill -9 $(cat /run/ocmtest-svc/ocm.service.pid); pkill -9 -x openconnect'; sleep 2
require "supervisor 也没了" [ "$(cl 'ps -eo args= | grep -c "[_]supervise"')" = 0 ]
clq 'ocm stop'; verify "supervisor 也被强杀后停止"
check_eq "resolv.conf 仍是原来的符号链接" /run/res/real.conf "$(cl 'readlink /etc/resolv.conf')"
finish
