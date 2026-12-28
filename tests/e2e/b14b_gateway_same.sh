#!/bin/bash
# B14：断线保护开着时，重连前解析网关失败、或旧地址仍在解析结果里，都继续用旧地址
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; sup_start
require "能连上" wait_for 30 session_up 1
out_rules() { cl 'ip netns exec ocm_vpn_space iptables -S OUTPUT'; }
R0=$(out_rules); require "断线保护放行的是旧地址" grep -qF -- "-d $GW_IP/32" <<<"$R0"
addrs() { cl "getent ahostsv4 gw.test | awk '/STREAM/{print \$1}' | paste -sd' '"; }
same() { # 说明
  check_eq "$1：防火墙例外不变" "$R0" "$(out_rules)"
  check_eq "$1：没有当成换了地址" "" "$(events | grep gateway-moved)"
}

# 解析不到
gw 'touch /run/gw/dns-off; pkill -x dnsmasq'
no_dns() { [ -z "$(addrs)" ]; }
require "网关域名已解析不到" wait_for 15 no_dns
kill_oc KILL
check "解析失败：用旧地址重新连上" wait_for 40 session_up 2
require "重连期间一直解析不到" no_dns
same "解析失败"

# 多个地址：新地址排第一位且连不上，旧地址排第二位
cl "echo 'precedence ::ffff:$GW_IP2/128 100' > /etc/gai.conf"
gw "ip addr add $GW_IP2/24 dev eth0; iptables -I INPUT -d $GW_IP2 -p tcp --dport 443 -j DROP; echo '$GW_IP2 $GW_IP' > /run/gw/dns-ip; rm /run/gw/dns-off"
both() { [ "$(addrs)" = "$GW_IP2 $GW_IP" ]; }
require "解析出两个地址，新地址在前" wait_for 15 both
require "新地址连不上" clq "! timeout 4 bash -c '>/dev/tcp/$GW_IP2/443'"
kill_oc KILL
check "多个地址：用旧地址重新连上" wait_for 40 session_up 3
same "多个地址"
finish
