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
finish
