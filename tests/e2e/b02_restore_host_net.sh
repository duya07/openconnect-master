#!/bin/bash
# B2：整机模式下 openconnect（或连同 supervisor）被强杀后，ocm stop 要把默认路由和 DNS 恢复原样
. "$(dirname "$0")/_lib.sh"
gw_up
prep() { # 起一个整机模式会话并记下原来的网络
  cl_up; cl_conf MODE=default BACKOFF=60
  [ "${1:-}" != link ] || cl "mkdir -p /run/res && cat /etc/resolv.conf > /run/res/real.conf && umount /etc/resolv.conf && rm -f /etc/resolv.conf && ln -s /run/res/real.conf /etc/resolv.conf" || error "换成符号链接失败"
  R0=$(cl 'ip -4 route show default'); D0=$(cl 'cat /etc/resolv.conf')
  sup_start; require "整机模式能连上" wait_for 30 phase_is up
  require "默认路由已走隧道" clq 'ip -4 route show default | grep -q "dev ocmtun0"'
  require "resolv.conf 已被 VPN 改写" clq 'grep -q VPNC_GENERATED /etc/resolv.conf'
}
verify() {
  check_eq "$1：默认路由恢复" "$R0" "$(cl 'ip -4 route show default')"
  check_eq "$1：DNS 恢复" "$D0" "$(cl 'cat /etc/resolv.conf')"
  check_eq "$1：SSH 保护规则清掉" 0 "$(cl 'ip rule | grep -c vps_return4')"
}
sup_start_nopost() { cl 'systemctl start ocm.service' || error "supervisor 起不来"; }
crash() { cl 'pkill -9 -x openconnect; kill -9 $(cat /run/ocmtest-svc/ocm.service.pid)'; sleep 2; }
retrying() { [ "$(n_events ' SUP retry ')" -ge 1 ]; }

prep; kill_oc KILL; require "进入退避等待" wait_for 15 retrying
clq 'ocm stop'; verify "强杀 openconnect 后停止"

# ExecStopPost 也会恢复网络；这里先去掉它，单独验证 ocm stop 这条路
prep link; cl "sed -i /^ExecStopPost=/d /etc/systemd/system/ocm.service; systemctl stop ocm.service; ip rule | grep -c vps" >/dev/null; sup_start_nopost
require "整机模式能连上" wait_for 30 phase_is up
cl 'kill -9 $(cat /run/ocmtest-svc/ocm.service.pid); pkill -9 -x openconnect'; sleep 2
require "supervisor 也没了" [ "$(cl 'ps -eo args= | grep -c "[_]supervise"')" = 0 ]
clq 'ocm stop'; verify "supervisor 也被强杀后停止"
check_eq "resolv.conf 仍是原来的符号链接" /run/res/real.conf "$(cl 'readlink /etc/resolv.conf')"

# supervisor 异常退出时由 systemd 的 ExecStopPost 恢复，不需要用户做任何事
prep; crash
check_eq "只靠 ExecStopPost：默认路由恢复" "$R0" "$(cl 'ip -4 route show default')"
check_eq "只靠 ExecStopPost：DNS 恢复" "$D0" "$(cl 'cat /etc/resolv.conf')"
OUT=$(cl 'ocm _recover_net 2>&1'); check_eq "没有需要恢复的：无输出、返回 0" "0|" "$?|$OUT"

# 没有 ExecStopPost（例如断电后手动启动）：重新启动时先恢复，再连接
prep; cl "sed -i /^ExecStopPost=/d /etc/systemd/system/ocm.service; systemctl stop ocm.service" ; sup_start_nopost
require "整机模式能连上" wait_for 30 phase_is up
crash; require "默认路由确实丢了" [ -z "$(cl 'ip -4 route show default')" ]
sup_start_nopost; sleep 2
check "重新启动后能连上" wait_for 40 phase_is up
clq 'ocm stop'; verify "重新启动再停止"
check_eq "恢复后存档已删除" "" "$(cl 'ls /var/lib/oc-master/host-net.saved 2>/dev/null')"

# 机器重启过：旧路由可能已不适用，不恢复；DNS 仍是 VPN 写的才写回
cl "mkdir -p /var/lib/oc-master; printf 'BOOT=other\nROUTE=default via 198.51.100.1 dev eth0\n--- resolv.conf\nnameserver 192.0.2.53\n' > /var/lib/oc-master/host-net.saved; ip route del default; printf '#@VPNC_GENERATED@\nnameserver 10.77.0.1\n' > /etc/resolv.conf; ocm _recover_net"
check_eq "重启过：不恢复旧路由" "" "$(cl 'ip -4 route show default')"
check_eq "重启过：DNS 写回" "nameserver 192.0.2.53" "$(cl 'cat /etc/resolv.conf')"
check_eq "重启过：存档已删除" "" "$(cl 'ls /var/lib/oc-master/host-net.saved 2>/dev/null')"

# 本机原本就没有 resolv.conf：不算存档失败，路由照样存、照样恢复
cl_up; cl "umount /etc/resolv.conf; rm -f /etc/resolv.conf"
require "resolv.conf 确实没有了" clq '[ ! -e /etc/resolv.conf ]'
cl "sed '\$d' /opt/ocm/oc_master.sh > /tmp/lib.sh; bash -c '. /tmp/lib.sh; set +e; hostnet_save'"
R0=$(cl 'ip -4 route show default')
check_has "没有 resolv.conf：仍存下路由" "ROUTE=default via" "$(cl 'cat /var/lib/oc-master/host-net.saved 2>/dev/null')"
check_lacks "没有 resolv.conf：不算写入失败" "save-failed" "$(events)"
cl "ip route del default; printf '#@VPNC_GENERATED@\nnameserver 10.77.0.1\n' > /etc/resolv.conf; ocm _recover_net"
check_eq "没有 resolv.conf：默认路由恢复" "$R0" "$(cl 'ip -4 route show default')"
check "没有 resolv.conf：不会写出 0 字节的文件" clq '[ -s /etc/resolv.conf ]'
finish
