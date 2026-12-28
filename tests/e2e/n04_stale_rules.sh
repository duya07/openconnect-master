#!/bin/bash
# 残留的转发规则（v8.2.0 在 0.0.0.0 下留的，状态文件已丢）：换成只监听本机后，别的机器必须连不上；停止后删净，不误删别人的规则
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up
far() { gw "curl -s --max-time 6 -x socks5h://$CL_IP:8585 http://www.example.com/" 2>/dev/null; }
rules() { cl 'iptables -t nat -S; iptables -S'; }
# 别人的规则：目标是其它地址；其中一条的地址以我们的地址开头，另一条带注释
cl "iptables -t nat -A PREROUTING -p tcp --dport 8586 -j DNAT --to-destination 192.168.200.20:8585
  iptables -t nat -A PREROUTING -p tcp --dport 8587 -m comment --comment 'my rule' -j DNAT --to-destination 10.1.2.3:8585
  iptables -t nat -A OUTPUT -p tcp -d 10.99.9.9 --dport 8585 -j DNAT --to-destination 10.1.2.3:8585
  iptables -t nat -A POSTROUTING -p tcp -d 10.1.2.3/32 --dport 8585 -j SNAT --to-source 192.168.200.1"
R0=$(rules)
# v8.2.0 _fwd_setup_iptables 在 0.0.0.0 下加的三条，原样；再加一条别的端口的（换过端口）
old_rules() {
  cl "D='-j DNAT --to-destination 192.168.200.2:8585'
    iptables -t nat -A OUTPUT -p tcp -m addrtype --dst-type LOCAL --dport 8585 \$D && iptables -t nat -A POSTROUTING -p tcp -d 192.168.200.2 --dport 8585 -j SNAT --to-source 192.168.200.1 &&
    iptables -t nat -A PREROUTING -p tcp --dport 8585 \$D && iptables -t nat -A PREROUTING -p tcp --dport 1080 -j DNAT --to-destination 192.168.200.2:1080" || error "旧规则加不上"; }
# 强杀并抹掉所有运行记录，只剩 iptables 规则
crash() {
  clq 'kill -9 $(cat /run/ocmtest-svc/ocm.service.pid); pkill -9 -x openconnect; pkill -9 -x gost; pkill -9 -x socat; ip netns del ocm_vpn_space; rm -f /run/oc_*; true'; sleep 1; }
n=0; again() { [ "$(n_events ' SUP up session=1 ')" -ge "$1" ]; }; up() { n=$((n+1)); sup_start; wait_for 30 again $n; }

for fw in socat iptables; do
  cl_conf FORWARDER=$fw LISTEN=127.0.0.1
  require "$fw：能连上" up; require "$fw：没有旧规则时别的机器连不上" [ -z "$(far)" ]
  old_rules; r=$(far); require "$fw 对照：有旧规则时别的机器连得上（$r）" [ "${r#10.77.0.}" != "$r" ]
  crash; require "$fw：旧规则还在，状态文件没了" cl '[ "$(iptables -t nat -S | grep -c "192.168.200.2:")" -ge 3 ] && [ ! -e /run/oc_manager.state ]'
  require "$fw：重新启动能连上" up
  check_eq "$fw：别的机器连不上" "" "$(far)"
  check "$fw：本机照常能用" proxy_via_vpn
  check_eq "$fw：别的端口的旧规则也清掉" 0 "$(cl 'iptables -t nat -S | grep -c 192.168.200.2:1080')"
  clq 'ocm stop'; check_eq "$fw：停止后规则恢复原样，别人的都在" "$R0" "$(rules)"
done

# 拆除时状态文件不在（只剩 PID 文件）：规则也要清掉
require "再次启动" up; old_rules; crash; clq 'echo 999999 > /run/oc_socat.pid; ocm stop'
check_eq "没有状态文件时停止：规则恢复原样，别人的都在" "$(grep -v MASQ <<<"$R0")" "$(rules | grep -v MASQ)"
finish
