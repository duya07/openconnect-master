#!/bin/bash
# 多地址监听（iptables）：宿主 FORWARD 是 DROP 时别的机器也能用；发往别的机器的流量不被劫持；规则丢了自动补、不累积、停止后删净；旧版本的四个状态键能清
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up
cl 'for i in 5 6; do ip addr add 10.99.0.$i/32 dev lo; done; iptables -P FORWARD DROP; iptables -A FORWARD -j DROP'
gw 'socat TCP4-LISTEN:8585,fork,reuseaddr EXEC:/run/gw/http.sh >/dev/null 2>&1 &'
at() { cl "curl -s --max-time 6 -x socks5h://$1:8585 http://www.example.com/" 2>/dev/null; }
at_vpn() { [[ "$(at "$1")" == 10.77.0.* ]]; }
far() { gw "curl -s --max-time 6 -x socks5h://$1:8585 http://www.example.com/" 2>/dev/null; }
far_vpn() { [[ "$(far "$1")" == 10.77.0.* ]]; }
rules() { cl 'iptables -t nat -S; iptables -S'; }
ours() { rules | grep -c -- '--dport 8585'; }
R0=$(rules)

# 旧值的规则文本不变
D='-j DNAT --to-destination 192.168.200.2:8585'
cl_conf FORWARDER=iptables LISTEN=127.0.0.1; sup_start; require "127.0.0.1 能连上" wait_for 30 phase_is up
check "127.0.0.1 能用" at_vpn 127.0.0.1
check_eq "127.0.0.1 的规则不变，没有外部入口" "-A OUTPUT -d 127.0.0.1/32 -p tcp -m tcp --dport 8585 $D" "$(rules | grep -E '^-A (OUTPUT|PREROUTING).*8585')"
clq 'ocm stop'; check_eq "停止后规则恢复原样（127.0.0.1）" "$R0" "$(rules)"
cl_conf FORWARDER=iptables LISTEN=0.0.0.0; sup_start; require "0.0.0.0 能连上" wait_for 30 phase_is up
check_eq "0.0.0.0 的规则不变" "-A PREROUTING -p tcp -m tcp --dport 8585 $D
-A OUTPUT -p tcp -m addrtype --dst-type LOCAL -m tcp --dport 8585 $D" "$(rules | grep -E '^-A (OUTPUT|PREROUTING).*8585')"
check "0.0.0.0 + FORWARD 为 DROP：别的机器能用" far_vpn "$CL_IP"
clq 'ocm stop'; check_eq "停止后规则恢复原样（0.0.0.0）" "$R0" "$(rules)"

cl_conf FORWARDER=iptables "LISTEN=127.0.0.1,10.99.0.5,$CL_IP,10.99.0.7"
OUT=$(cl 'ocm start 2>&1'); RC=$?
check_eq "一个地址暂缺：start 退出码 0" 0 "$RC"; check_has "说明哪个还没监听" "还没监听：10.99.0.7，出现后自动补上。" "$OUT"
for a in 127.0.0.1 10.99.0.5 "$CL_IP"; do check "本机经 $a 能用" at_vpn "$a"; done
check "FORWARD 为 DROP：别的机器经 $CL_IP 能用" far_vpn "$CL_IP"
check_eq "没填的本机地址连不上" "" "$(at 10.99.0.6)"
check_eq "本机发往别的机器同一端口的流量不被劫持" "$CL_IP" "$(cl "curl -s --max-time 6 http://$GW_IP:8585/")"
N=$(ours); gw 'ip addr add 10.99.0.5/32 dev lo'
check_eq "填过的地址换到别的机器后，流量到那台机器" "$CL_IP" "$(cl "ip addr del 10.99.0.5/32 dev lo; ip route add 10.99.0.5/32 via $GW_IP; curl -s --max-time 6 http://10.99.0.5:8585/")"
cl 'ip route del 10.99.0.5/32; ip addr add 10.99.0.5/32 dev lo; ip addr add 10.99.0.7/32 dev lo'
check "暂缺的地址出现后 45 秒内自动补上" wait_for 45 at_vpn 10.99.0.7
check "离开过的地址回来后也能用" wait_for 45 at_vpn 10.99.0.5
check_eq "多一个地址只多两条规则" $((N+2)) "$(ours)"

N=$(ours); cl 'for c in PREROUTING OUTPUT POSTROUTING; do iptables -t nat -S $c | grep -- "--dport 8585" | while read -r l; do iptables -t nat ${l/#-A/-D}; done; done; iptables -S FORWARD | grep -- "--dport 8585" | while read -r l; do iptables ${l/#-A/-D}; done'
require "对照：规则删掉后别的机器用不了" [ -z "$(far "$CL_IP")" ]
check "规则丢了 45 秒内自动补上" wait_for 45 far_vpn "$CL_IP"; check_eq "补齐且不重复" "$N" "$(ours)"
check "补规则记了事件" [ "$(n_events ' SUP forward-rule-lost ')" -ge 1 ]
clq 'kill -9 $(cat /run/ocmtest-svc/ocm.service.pid); pkill -9 -x openconnect'; sleep 1; sup_start
again() { [ "$(n_events ' SUP up session=1 ')" -ge "$1" ]; }; check "强杀后重新启动能连上" wait_for 30 again 4
check_eq "重复启动不累积" "$N" "$(ours)"
clq 'ocm stop'; check_eq "停止后规则恢复原样（多个地址）" "$R0" "$(rules)"

# 旧版本留下的状态文件：四个不带编号的键
cl "a='-p tcp -m addrtype --dst-type LOCAL --dport 8585 $D' b='-p tcp --dport 8585 $D' c='-p tcp -d 192.168.200.2 --dport 8585 -j SNAT --to-source 192.168.200.1' d='-p tcp -d 192.168.200.2 --dport 8585 -j ACCEPT'
  iptables -t nat -A OUTPUT \$a; iptables -t nat -A PREROUTING \$b; iptables -t nat -A POSTROUTING \$c; iptables -I FORWARD \$d
  printf \"MODE=netns\nSOCKS_PORT=8585\nLISTEN_ADDR=0.0.0.0\nFORWARDER=iptables\nRULE_DNAT_OUTPUT='%s'\nRULE_DNAT_PREROUTING='%s'\nRULE_SNAT='%s'\nRULE_FORWARD='%s'\n\" \"\$a\" \"\$b\" \"\$c\" \"\$d\" > /run/oc_manager.state"
require "旧规则造好了" [ "$(ours)" = 4 ]
clq 'ocm stop'; check_eq "旧版本的四个键都能清理" "$R0" "$(rules)"
finish
