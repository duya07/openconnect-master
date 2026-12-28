#!/bin/bash
# 多地址监听（socat）：每个地址都能用、没填的连不上；暂缺的地址出现后自动补；进程死了只补它自己；全部暂缺时 VPN 照连；端口被占仍算失败
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up
cl 'for i in 5 6 8; do ip addr add 10.99.0.$i/32 dev lo; done'
at() { cl "curl -s --max-time 6 -x 'socks5h://$1:8585' http://www.example.com/" 2>/dev/null; }
at_vpn() { [[ "$(at "$1")" == 10.77.0.* ]]; }
pid_of() { cl "awk -v a='$1' '\$2==a{print \$1}' /run/oc_socat.pid"; }
new_pid() { local p; p=$(pid_of "$1"); [ -n "$p" ] && [ "$p" != "$2" ] && clq "kill -0 $p"; }
up_is() { [ "$(cl "sed -n 's/^LISTEN_UP=//p' /run/oc_manager.state")" = "$1" ]; }

PROFILE=$(cl "sed -n 's/^RUN_PROFILE=//p' /src/oc_master.sh | cut -d'\"' -f2 | sed 's|\${RUN_DIR}|/run/oc-master|'"); require "知道本次设置放在哪" [ -n "$PROFILE" ]
cl_conf LISTEN=127.0.0.1,10.99.0.5,10.99.0.7
OUT=$(cl 'ocm start 2>&1'); RC=$?
check_eq "一个地址暂缺：start 退出码 0" 0 "$RC"
check_has "列出已监听的地址" "SOCKS5 / HTTP 127.0.0.1:8585, 10.99.0.5:8585" "$OUT"
check_has "说明哪个还没监听" "还没监听：10.99.0.7，出现后自动补上。" "$OUT"
check "127.0.0.1 能用" at_vpn 127.0.0.1; check "10.99.0.5 能用" at_vpn 10.99.0.5
check_eq "没填的本机地址连不上" "" "$(at 10.99.0.6)"
P1=$(pid_of 127.0.0.1); P5=$(pid_of 10.99.0.5); require "PID 文件每行「PID 地址」" [ -n "$P1" -a -n "$P5" ]
cl 'ip addr add 10.99.0.7/32 dev lo'
check "暂缺的地址出现后 45 秒内自动补上" wait_for 45 at_vpn 10.99.0.7
check "补上后状态文件更新" wait_for 5 up_is 127.0.0.1,10.99.0.5,10.99.0.7
check_eq "补上记一次日志" 1 "$(n_events ' SUP listen-added addr=10.99.0.7')"; check_eq "暂缺只记一次日志" 1 "$(n_events ' SUP listen-missing ')"
check_eq "补地址不影响已有的进程" "$P1 $P5" "$(pid_of 127.0.0.1) $(pid_of 10.99.0.5)"
clq "kill -9 $P5"
check "杀掉 10.99.0.5 的 socat 后重新拉起" wait_for 15 new_pid 10.99.0.5 "$P5"; check "重新拉起后能用" at_vpn 10.99.0.5
check_eq "另一个地址的进程不变" "$P1" "$(pid_of 127.0.0.1)"
cl 'ip addr del 10.99.0.7/32 dev lo'; check "地址消失后从已监听里去掉" wait_for 45 up_is 127.0.0.1,10.99.0.5
check "其余地址照常" at_vpn 10.99.0.5

# 会话在运行时改成一个端口被占的地址再重启：检查不通过，原会话不动
cl 'socat TCP4-LISTEN:8585,bind=10.99.0.8,fork TCP4:127.0.0.1:9 >/dev/null 2>&1 & echo $! > /tmp/other'; sleep 1
OUT=$(cl 'ocm restart --listen 127.0.0.1,10.99.0.8 2>&1'); RC=$?
check "新地址的端口被别的程序占用：重启失败" [ "$RC" -ne 0 ]; check_has "并说明端口被占" "端口 8585 已被占用" "$OUT"; check_eq "原会话没有被停掉" "$P1" "$(pid_of 127.0.0.1)"
clq 'ocm stop'; check_eq "停止后只剩别的程序的 socat" "$(cl 'cat /tmp/other')" "$(cl 'pgrep -x socat')"

# 换设置后直接起 supervisor：先删掉上一次 ocm start 留下的本次设置，否则它优先
fresh() { cl "rm -f $PROFILE"; cl_conf "$@"; }
# 开机自连不经过启动前检查：唯一的地址端口被占，仍算失败，不当成暂缺
fresh LISTEN=10.99.0.8; sup_start; settled() { case "$(phase)" in failed:*|up) return 0 ;; *) return 1 ;; esac; }; wait_for 30 settled
check_eq "唯一的地址端口被占：按代理启动失败停下" failed:proxy "$(phase)"
clq 'kill $(cat /tmp/other)'; clq 'ocm stop'; check_eq "失败后没有残留 socat" "" "$(cl 'pgrep -x socat')"

# 0.0.0.0：附带的 IPv6 进程死了也只补它自己
fresh LISTEN=0.0.0.0; sup_start; require "0.0.0.0 能连上" wait_for 30 phase_is up
P4=$(pid_of 0.0.0.0); P6=$(pid_of ::); require "IPv4、IPv6 各一个进程" [ -n "$P4" -a -n "$P6" ]
check "没单独填的本机地址也能用" at_vpn 10.99.0.6; check "IPv6 入口能用" at_vpn '[::1]'
clq "kill -9 $P6"; check "杀掉 IPv6 的 socat 后重新拉起" wait_for 15 new_pid :: "$P6"; check "IPv6 入口恢复" at_vpn '[::1]'
check_eq "IPv4 的进程不变" "$P4" "$(pid_of 0.0.0.0)"
clq 'ocm stop'; check_eq "停止后没有残留 socat" "" "$(cl 'pgrep -x socat')"

# 全部暂缺：VPN 照连，观察服务不误判、不软重连
cl_conf LISTEN=10.99.0.9 WATCH=on SAMPLE_INTERVAL=5 DEGRADED_WAIT=30
OUT=$(cl 'ocm start 2>&1'); RC=$?
check_eq "全部暂缺：start 退出码 0" 0 "$RC"
check_has "说清代理暂时不能用" "VPN 已连接，但监听地址都还没出现：10.99.0.9。代理暂时不能用，地址出现后自动补上。" "$OUT"
check_lacks "不说代理可用" "VPN 已连接：SOCKS5" "$OUT"
sleep 100; S=$(cl 'cat /var/log/oc-master/samples.log')
check_has "观察服务判为正常" " st=UP " "$(tail -n 1 <<<"$S")"
check_lacks "观察服务不报 socks-not-listening" socks-not-listening "$S"; check_eq "没有因此重连" 0 "$(n_events ' SUP up session=2 ')"
cl 'ip addr add 10.99.0.9/32 dev lo'; check "地址出现后代理能用" wait_for 45 at_vpn 10.99.0.9
finish
