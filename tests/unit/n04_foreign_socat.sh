#!/bin/bash
# PID 文件里的 PID 被别人的 socat 用了：对账时照常拉起自己的监听，对账和停止都不杀别人的；自己的（含旧版本起的）照样认得
. /tests/unit/_lib.sh
PF=/run/oc_socat.pid
other() { socat "TCP4-LISTEN:$1,bind=127.0.0.1,fork,reuseaddr" TCP4:127.0.0.1:9 >/dev/null 2>&1 & O=$!; sleep 0.5; require "别人的 socat 在运行（$1）" alive "$O"; }
mine() { ss -Hlntp 'sport = :8585' | grep -o 'pid=[0-9]*' | cut -d= -f2; }
sync() { lib '_fwd_sync socat 8585 127.0.0.1; echo "rc=$? up=$_FWD_UP"'; }

other 9001; echo "$O 127.0.0.1" > $PF; R=$(sync); M=$(mine)
check_eq "占着要用的地址：对账报告已监听" "rc=0 up=127.0.0.1" "$R"
check "占着要用的地址：自己的监听真的拉起来了" [ -n "$M" -a "$M" != "$O" ]
sleep 0.3; check "对账没有杀别人的进程" alive "$O"
check_eq "PID 文件改记自己的" "$M 127.0.0.1" "$(cat $PF)"
sync >/dev/null; check_eq "对照：再对账一次，自己的进程不变" "$M" "$(mine)"
echo "$O 10.9.9.9" >> $PF; sync >/dev/null; sleep 0.5; check "记在不再需要的地址上：对账不杀别人的" alive "$O"
printf '%s 127.0.0.1\n%s 10.9.9.9\n' "$M" "$O" > $PF; echo "$O" > $PF.v6
lib '_fwd_teardown_socat'; sleep 0.5
check "停止时不杀别人的" alive "$O"; check_eq "对照：停止时自己的被结束" "" "$(mine)"

# 旧版本起的 socat，PID 文件里只有 PID
socat TCP4-LISTEN:8585,bind=127.0.0.1,fork,reuseaddr TCP4:192.168.200.2:8585 >/dev/null 2>&1 & V=$!; sleep 0.5; echo "$V" > $PF; rm -f $PF.v6
lib '_fwd_teardown_socat'; sleep 0.5; check "旧版本起的照样能停掉" bash -c "! kill -0 $V 2>/dev/null"

# 会话在运行时检查端口：监听的是别人的 socat，即使 PID 对得上也算被占用
pkill -x socat; sleep 0.3; fake_session 1 8585
check "对照：自己的 socat 在监听，不算冲突" lib '_port_usable 8585'
kill "$FAKE_SOCAT"; sleep 0.3; other 8585; echo "$O" > $PF
check_eq "别人的 socat 在监听：算冲突" 1 "$(lib '_port_usable 8585; echo $?')"
finish
