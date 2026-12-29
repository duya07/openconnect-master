#!/bin/bash
# B2：整机模式下硬盘存不下网络备份时改存到内存里，照样能恢复；两处都存不下才提示，一次运行只提示一次，照常连接
. "$(dirname "$0")/_lib.sh"
SAY="没能备份当前网络设置，VPN 异常退出时可能要手动恢复默认路由和 DNS。"
LOGS='cat /var/log/oc-master/launch/*-start.log'
DISK=/var/lib/oc-master/host-net.saved; MEM=/run/oc-master/host-net.saved
told() { cl "$LOGS" | grep -cF "$SAY"; }
start() { OUT=$(cl 'ocm start 2>&1'); RC=$?; }
n_fail() { n_events ' NET save-failed '; }
route() { cl 'ip -4 route show default'; }

gw_up; cl_up; cl_conf MODE=default; R0=$(route); start
check_eq "正常：退出码 0" 0 "$RC"
check "正常：有备份" clq "[ -s $DISK ]"
check_lacks "正常：没有提示" "$SAY" "$OUT"
clq 'ocm stop'; check_eq "正常：停止后默认路由恢复" "$R0" "$(route)"

# 存放备份的目录在一个写满的文件系统上
cl_up; cl_conf MODE=default; D0=$(cl 'cat /etc/resolv.conf')
cl 'mkdir -p /var/lib/oc-master && mount -t tmpfs -o size=4k tmpfs /var/lib/oc-master && head -c 4096 /dev/zero > /var/lib/oc-master/fill' || error "造不出写满的磁盘"
require "确实写不进去" clq '! echo x > /var/lib/oc-master/x || ! [ -s /var/lib/oc-master/x ]'
start
require "硬盘上确实没存下" [ "$(n_fail)" = 1 ]
check_eq "硬盘存不下：照样连上，退出码 0" 0 "$RC"
check "硬盘存不下：内存里有备份" clq "[ -s $MEM ]"
check_lacks "硬盘存不下、内存存下了：不提示" "$SAY" "$OUT"
kill_oc KILL; up_n() { session_up 2; }; check "openconnect 被强杀后重新连上" wait_for 40 up_n
kill_oc KILL; clq 'ocm stop'
check_eq "硬盘存不下：强杀后停止，默认路由恢复" "$R0" "$(route)"
check_eq "硬盘存不下：强杀后停止，DNS 恢复" "$D0" "$(cl 'cat /etc/resolv.conf')"
check "恢复后内存里的备份已删除" clq "[ ! -e $MEM ]"

# 内存里也存不下：用同名目录占住临时文件。没有备份时路由由 vpnc-script 还原，Ubuntu 22.04 的不会，这里手动补上，只看提示
clq "mkdir -p $MEM.tmp/x"; cl_conf MODE=default BACKOFF=6
fix_route() { cl "ip -4 route show default | grep -q . || ip route add $R0"; }
N0=$(n_fail); start
require "两处都没存下" [ "$(n_fail)" = $((N0+2)) ]
check_eq "两处都存不下：照样连上，退出码 0" 0 "$RC"
check_has "两处都存不下：默认路由走隧道" "dev ocmtun0" "$(route)"
check_has "两处都存不下：启动输出里有提示" "$SAY" "$OUT"
for i in 2 3; do
  S0=$(n_events ' SUP up '); kill_oc TERM; sleep 2; fix_route; more() { [ "$(n_events ' SUP up ')" -gt "$S0" ]; }
  require "第 $i 次连接" wait_for 40 more
done
require "每次重连都又试着存过" [ "$(n_fail)" = $((N0+6)) ]
check_eq "重连两次后：同一次运行只提示一次" 1 "$(told)"
clq 'ocm stop'; fix_route; start
require "第二次启动也没存下" [ "$(n_fail)" = $((N0+8)) ]
check_has "重新启动：再提示一次" "$SAY" "$OUT"
finish
