#!/bin/bash
# 对照：ocproxy 模式能启动、代理可用、能停止
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_conf MODE=ocproxy
cl 'ocm start' >/dev/null 2>&1; check_eq "ocm start 退出码" 0 $?
check "代理流量从 VPN 地址出去" wait_for 10 proxy_via_vpn
check "ocm stop 退出码 0" clq 'ocm stop'
check_eq "停止后没有残留进程" "" "$(cl 'ps -eo comm= | grep -E "^(openconnect|ocproxy)$"')"
finish
