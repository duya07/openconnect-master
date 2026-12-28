#!/bin/bash
# B14：断线保护开着时，网关域名换到新地址后，重连要用新地址
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; sup_start
require "旧地址能连上" wait_for 30 session_up 1
gw "ip addr add $GW_IP2/24 dev eth0; echo $GW_IP2 > /run/gw/dns-ip; pkill -x dnsmasq; iptables -I INPUT -d $GW_IP -p tcp --dport 443 -j DROP"
resolved() { [ "$(cl "getent ahostsv4 gw.test | awk 'NR==1{print \$1}'")" = "$GW_IP2" ]; }
require "域名已解析到新地址" wait_for 15 resolved
require "新地址能连 TCP" clq "timeout 4 bash -c '>/dev/tcp/$GW_IP2/443'"
require "旧地址已连不上" clq "! timeout 4 bash -c '>/dev/tcp/$GW_IP/443'"
kill_oc KILL
check "重连到新地址" wait_for 60 session_up 2
OUT=$(cl 'ip netns exec ocm_vpn_space iptables -S OUTPUT')
check_has "断线保护放行新地址" "$GW_IP2/32" "$OUT"
check_lacks "断线保护不再放行旧地址" "-d $GW_IP/32" "$OUT"

# 断线保护关着时地址没有写死在任何地方：照样能连上新地址，也不往 netns 里加规则
gw "echo $GW_IP > /run/gw/dns-ip; pkill -x dnsmasq; iptables -F INPUT"
resolved_old() { [ "$(cl "getent ahostsv4 gw.test | awk 'NR==1{print \$1}'")" = "$GW_IP" ]; }
cl_up; cl_conf KILL_SWITCH=off; require "域名已改回旧地址" wait_for 15 resolved_old; sup_start
require "断线保护关：旧地址能连上" wait_for 30 session_up 1
gw "echo $GW_IP2 > /run/gw/dns-ip; pkill -x dnsmasq; iptables -I INPUT -d $GW_IP -p tcp --dport 443 -j DROP"
require "域名已解析到新地址" wait_for 15 resolved
kill_oc KILL
check "断线保护关：重连到新地址" wait_for 60 session_up 2
check_lacks "断线保护关：不加网关放行规则" "$GW_IP2" "$(cl 'ip netns exec ocm_vpn_space iptables -S OUTPUT')"
finish
