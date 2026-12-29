#!/bin/bash
# B：普通掉线的切回；登录了却出不了公网时改按 egress；supervisor 被强杀后仍能接上；改出口检查立即切回；探测和选代理途中能马上停；停后没有残留。观察服务全程关着
. "$(dirname "$0")/_lib.sh"; . "$(dirname "$0")/_fallback.sh"
gw_up; gw 'ip addr add 1.1.1.1/32 dev lo'; fb_proxy 1080; cl_up; cl_conf KILL_SWITCH=proxy; proxies "甲|socks5|$GW_IP2|1080"
sup_start; require "能连上" wait_for 30 phase_is up; ask_start; T_A=$(now)
drop_vpn; require "普通掉线 → 接通，原因是 down" wait_for 30 fb_why_is down; check "走回落代理" wait_for 5 via_fb; check_eq "接通的事件带原因" 1 "$(n_events ' SUP fallback on .*reason=down')"
vpn_back; require "重新登录" wait_for 90 session_up "$(( $(cl "grep -c ' SUP retry ' $EV")+1 ))"; check "登录后测通 1 次就切回" wait_for 8 fb_none
D=$(( $(ev_at ' SUP fallback off ') - $(ev_at ' SUP up ') )); check "登录后几秒内切回（${D} 秒）" [ $D -le 6 ]; check_eq "切回的事件带原因" 1 "$(n_events ' SUP fallback off reason=down cause=vpn-up ')"; check "切回后走 VPN" proxy_via_vpn

# 掉线期间 VPN 那头又出不了公网：登录成功但连续 3 次不通 → 改按 egress
drop_vpn; require "再次掉线 → 接通" wait_for 30 fb_why_is down; no_public; vpn_back; require "又登录了" wait_for 90 phase_is up
sleep 3; check "没测通之前不切回" fb_why_is down; check "登录着也走回落代理" via_fb
check "连续 3 次不通 → 原因改为 egress" wait_for 60 fb_why_is egress; check "supervisor 自己写了 egress-bad" clq "[ -e $BADF ]"; check_eq "egress-bad 权限 600" 600 "$(cl "stat -c %a $BADF")"
check_eq "没有为此切换过" 1 "$(n_events ' SUP fallback off ')"; check "还走回落代理" via_fb

# 掉线期间观察服务写下了 egress-bad（这里手工写）：接着用，原因改成 egress
gw 'iptables -F INPUT'; require "VPN 恢复后切回" wait_for 100 fb_none; drop_vpn; require "第三次掉线 → 接通" wait_for 30 fb_why_is down; cl "echo '1 test' > $BADF"; check "掉线中见到 egress-bad → 原因改为 egress" wait_for 8 fb_why_is egress; check_eq "改原因的事件" 2 "$(n_events ' SUP fallback reason-changed .*from=down reason=egress')"
no_public; vpn_back; require "再次登录" wait_for 90 phase_is up; sleep 3; check "登录后保持回落" fb_why_is egress

# supervisor 被强杀，systemd 再拉起（替身不会自动拉起，这里手动）：重新登录后马上接上
cl 'kill -9 $(cat /run/ocmtest-svc/ocm.service.pid)'; sleep 1; check "强杀后故障记录还在" clq "[ -e $BADF ]"; N=$(n_events ' SUP fallback on '); cl 'systemctl start ocm.service'
require "拉起后重新登录" wait_for 60 phase_is up; check "登录后马上接上" wait_for 8 fb_why_is egress; check_eq "新接通的原因是 egress" $((N+1)) "$(n_events ' SUP fallback on ')"; check "又走回落代理" wait_for 5 via_fb

# 探测进行中停止。找进程的写法带方括号，免得匹配到 pgrep 自己的命令行
probing() { clq "pgrep -f '[c]url.*http_code' >/dev/null"; }; stopping() { [[ "$(phase)" == stop* ]]; }
require "正在探测" wait_for 40 probing; T0=$(cl 'date +%s%N'); docker exec -d "$CL" ocm stop; until stopping; do sleep 0.1; [ $SECONDS -lt 600 ] || break; done; T1=$(cl 'date +%s%N')
MS=$(( (T1-T0)/1000000 )); check "探测途中停止：2 秒内开始停（${MS} 毫秒）" [ $MS -le 2000 ]; check "停下来了" wait_for 30 phase_is stopped; sleep 1
left() { cl "ls -A /run/oc-master | grep -v '^run.conf\$\|^phase\$\|^launch\|^watch\|^oc-session.log\$'; ls /run/netns 2>/dev/null; pgrep -a 'gost|curl|socat|openconnect' | grep -v 'ip.test\|8585 http'; ip link show | grep -o 'veth_ocm[a-z_]*'; iptables-save | grep 'ocm\|192.168.200'"; }
check_eq "停后没有残留的文件、进程、网卡、规则" "" "$(left)"

# 代理黑洞、正在挨个试的时候停止。这次直接停服务，不经过 ocm stop：残留要由 supervisor 自己清干净
for i in 1 2 3 4 5 6; do echo "黑$i|socks5|$GW_IP2|$((2000+i))"; done | docker exec -i "$CL" bash -c 'cat > /etc/oc-master/proxies.conf'; gw "iptables -I INPUT -p tcp --dport 2001:2006 -j DROP"
sup_start; require "又连上" wait_for 30 phase_is up; cl "echo '1 test' > $BADF"; picking() { clq "pgrep -f '[d]ev/tcp/$GW_IP2/200' >/dev/null"; }; require "正在挨个试代理" wait_for 20 picking
T0=$(cl 'date +%s%N'); docker exec -d "$CL" systemctl stop ocm.service; until stopping; do sleep 0.1; [ $SECONDS -lt 600 ] || break; done; MS=$(( ($(cl 'date +%s%N')-T0)/1000000 )); check "试代理途中停止：2 秒内开始停（${MS} 毫秒）" [ $MS -le 2000 ]
check "也停下来了" wait_for 30 phase_is stopped; sleep 1; check_eq "停后同样没有残留" "" "$(left)"
gw 'iptables -D INPUT -p tcp --dport 2001:2006 -j DROP'

# 运行中改出口检查：不看公网了就立即切回
proxies "甲|socks5|$GW_IP2|1080"; sup_start; require "再连上" wait_for 30 phase_is up; cl "echo '1 test' > $BADF"; require "接通" wait_for 20 fb_why_is egress
cl 'ocm config set EGRESS_CHECK off' >/dev/null 2>&1; check "改成不检查 → 几秒内切回" wait_for 6 fb_none; check "egress-bad 也删掉" clq "[ ! -e $BADF ]"; check_eq "事件写明为什么切回" 1 "$(n_events ' SUP fallback off reason=egress cause=check-not-public ')"
cl "echo '1 test' > $BADF"; sleep 5; check "不看公网时不接通" fb_none
drop_vpn; require "这时普通掉线仍接通" wait_for 30 fb_why_is_any; vpn_back; require "登录" wait_for 90 phase_is up; check "登录即切回，不等测通" wait_for 4 fb_none; T_C=$(now)
leg "全程（掉线、强杀、停止、改设置）" "$T_A" "$T_C" FAIL FB VPN

# 断线保护是「开」或「关」：有 egress-bad 也绝不接通
for k in on off; do
  cl 'ocm stop' >/dev/null 2>&1; cl_conf KILL_SWITCH=$k; N=$(n_events ' SUP fallback on '); sup_start; require "KILL_SWITCH=$k 能连上" wait_for 30 phase_is up; cl "echo '1 test' > $BADF"; sleep 13
  check "KILL_SWITCH=$k：不接通" fb_none; check_eq "KILL_SWITCH=$k：没有接通的事件" "$N" "$(n_events ' SUP fallback on ')"; check "KILL_SWITCH=$k：不走回落代理" bash -c '! [ "$1" = "$2" ]' _ "$(via_proxy)" "$INET_IP"
done
finish
