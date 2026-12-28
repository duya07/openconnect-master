#!/bin/bash
# B2：整机模式存不下网络备份时，提示一次并照常连接；存得下时不提示
. "$(dirname "$0")/_lib.sh"
SAY="没能备份当前网络设置，VPN 异常退出时可能要手动恢复默认路由和 DNS。"
LOGS='cat /var/log/oc-master/launch/*-start.log'
told() { cl "$LOGS" | grep -cF "$SAY"; }
start() { OUT=$(cl 'ocm start 2>&1'); RC=$?; }
n_fail() { n_events ' NET save-failed '; }

gw_up; cl_up; cl_conf MODE=default; start
check_eq "正常：退出码 0" 0 "$RC"
check "正常：有备份" clq '[ -s /var/lib/oc-master/host-net.saved ]'
check_lacks "正常：没有提示" "$SAY" "$OUT"

# 存放备份的目录在一个写满的文件系统上
cl_up; cl_conf MODE=default
cl 'mkdir -p /var/lib/oc-master && mount -t tmpfs -o size=4k tmpfs /var/lib/oc-master && head -c 4096 /dev/zero > /var/lib/oc-master/fill' || error "造不出写满的磁盘"
require "确实写不进去" clq '! echo x > /var/lib/oc-master/x || ! [ -s /var/lib/oc-master/x ]'
start
require "确实没存下" [ "$(n_fail)" = 1 ]
check_eq "存不下：照样连上，退出码 0" 0 "$RC"
check_has "存不下：默认路由走隧道" "dev ocmtun0" "$(cl 'ip -4 route show default')"
check_has "存不下：启动输出里有提示" "$SAY" "$OUT"
for i in 2 3; do
  kill_oc TERM; up_n() { session_up $i; }
  require "第 $i 次连接" wait_for 40 up_n
done
require "每次重连都又试着存过" [ "$(n_fail)" = 3 ]
check_eq "重连两次后：同一次运行只提示一次" 1 "$(told)"
clq 'ocm stop'; start
require "第二次启动也没存下" [ "$(n_fail)" = 4 ]
check_has "重新启动：再提示一次" "$SAY" "$OUT"
finish
