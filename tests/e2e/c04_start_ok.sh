#!/bin/bash
# 对照：出口正常时 ocm start 退出码 0，打印「VPN 已连接」
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up
OUT=$(cl 'ocm start 2>&1'); RC=$?
check_eq "ocm start 退出码" 0 "$RC"
check_has "打印已连接" "VPN 已连接" "$OUT"
check_has "探针 204" "204" "$OUT"
check "代理流量从 VPN 地址出去" proxy_via_vpn
cl 'ocm start' >/dev/null 2>&1; check_eq "已在运行时再 start，退出码 3" 3 $?
finish
