#!/bin/bash
# B2：服务异常退出后运行 _recover_net 时，openconnect 可能还差一点才退完，要等它退完再恢复。
# 用一个准时在约 1 秒后退出的假 openconnect 造出这个时刻，不靠运气
. /tests/unit/_lib.sh
. /tests/unit/_hostnet.sh
mkdir -p /opt/fake; cp "$(readlink -f "$(command -v sleep)")" /opt/fake/openconnect
archive() { printf 'BOOT=%s\nROUTE=%s\n--- resolv.conf\nnameserver 192.0.2.53\n' "$(cat /proc/sys/kernel/random/boot_id)" "$ROUTE0" > "$SAVED"; }
fake_oc() { /opt/fake/openconnect "$1" & FAKE=$!; echo "$FAKE" > /run/oc_manager.pid; sleep 0.1; }
recover() { local t0=$SECONDS; OUT=$(bash "$OCM" _recover_net 2>&1); RC=$?; T=$((SECONDS-t0)); }

broken_net; archive; fake_oc 1
require "运行时假 openconnect 还没退出" lib is_vpn_running
recover
check_eq "openconnect 1 秒后才退出：默认路由恢复" "$ROUTE0" "$(route_now)"
check_eq "openconnect 1 秒后才退出：DNS 恢复" "nameserver 192.0.2.53" "$(dns_now)"
check "openconnect 1 秒后才退出：存档已删除" [ ! -e "$SAVED" ]
check_eq "无输出、返回 0" "0|" "$RC|$OUT"

broken_net; archive; fake_oc 60; recover
check "一直不退出：等到约 10 秒为止（用了 ${T}s）" [ "$T" -ge 9 -a "$T" -le 12 ]
check_eq "一直不退出：返回 0" 0 "$RC"
check_eq "一直不退出：不恢复路由" "" "$(route_now)"
check_has "一直不退出：不动 DNS" VPNC_GENERATED "$(dns_now)"
check "一直不退出：存档保留" [ -s "$SAVED" ]
check_has "一直不退出：记一条事件" "NET recover-skipped" "$(cat "$LOGD/events.log")"
kill "$FAKE"; wait "$FAKE" 2>/dev/null

broken_net; rm -f "$SAVED"; fake_oc 60; recover
check "没有存档：不等待" [ "$T" -le 2 ]
finish
