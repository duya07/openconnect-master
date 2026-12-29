#!/bin/bash
# A：观察服务里真的执行通知命令（真时钟、真命令）：慢命令不拖慢采样，结果会收回来，环境与 ocm notify test 一样，内容不进参数和事件日志
. /tests/unit/_lib.sh
stub_systemctl; accounts 'A|u|p|a.example.com|'; W=/var/lib/oc-master/watch
cat > /tmp/cmd.sh <<'C'
env | grep -v '^OCM_EVENT=\|^OCM_MESSAGE=' | sort > /tmp/env.$OCM_EVENT; pwd >> /tmp/env.$OCM_EVENT; umask >> /tmp/env.$OCM_EVENT; echo "$OCM_EVENT" >> /tmp/got
C
printf 'ACCOUNT=1\nNOTIFY_AFTER=3m\nNOTIFY_CMD=%q\n' ': tok-LEAKCMD; . /tmp/cmd.sh; sleep 9' > "$SET"
echo "stopped 1" > /run/oc-master/phase
# 每秒采一次样；第 3 次起阶段是 failed:auth
cat > /tmp/w.sh <<'C'
. /opt/ocm/lib.sh
sample() { TICK=$((TICK+1)); echo "$SECONDS" >> /tmp/ticks; [ $TICK != 3 ] || echo "failed:auth $(now_s)" > "$PHASE_FILE"
  CAND=STOPPED; REASON=""; S_OCPID="-"; S_E=$(now_s); S_OCAGE=-; S_SESS=-; ST_HAVE=0; ST_MODE=""; LINE="ts st=$CAND"; S_EG="-"; S_GWTCP=5ms; S_GWIP=1.2.3.4; S_TUNIP=-; S_NAT=1; S_FWD=1; S_VETH=1; S_SOCKS=-; S_SOCKSMS=-; S_TPING=-; S_RX=-; S_TX=-; S_TUN=-; S_TUNST=-; S_GWPING=-; }
set +e; settings_load; IDLE_INTERVAL=1; FAST_INTERVAL=1; WATCH_STEP=1; _watch_loop
C
http_proxy=http://x:1 HOME=/nonexist FOO=bar bash /tmp/w.sh /opt/ocm/oc_master.sh >/tmp/w.out 2>&1 & P=$!
for _ in $(seq 100); do [ -s /tmp/got ] && break; sleep 0.1; done; require "观察服务执行了通知命令（$(tail -n1 /tmp/w.out)）" [ -s /tmp/got ]
A=$(wc -l < /tmp/ticks); check_eq "执行中：任何进程的参数里都没有命令内容" "" "$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' ' ' | grep -ao 'tok-[L]EAKCMD')"
sleep 5; N=$(( $(wc -l < /tmp/ticks) - A )); check "命令还没结束，采样照常（5 秒内 $N 次）" [ $N -ge 3 ]
check "这时还没有结果" bash -c '! grep -q "NOTIFY event=auth" /var/log/oc-master/events.log'
for _ in $(seq 100); do grep -q 'NOTIFY event=auth' "$LOGD/events.log" && break; sleep 0.1; done
check_eq "结束后收回结果，只记事件名和退出码" "NOTIFY event=auth rc=0" "$(grep -o 'NOTIFY .*' "$LOGD/events.log")"; sleep 3; check_eq "只执行一次" auth "$(cat /tmp/got)"
kill $P; wait $P 2>/dev/null
sed -i 's/; sleep 9/; true/' "$SET"; bash "$OCM" notify test >/dev/null 2>&1; require "notify test 也执行了" [ -s /tmp/env.test ]
check_eq "后台与 notify test 的环境一样" "$(cat /tmp/env.test)" "$(cat /tmp/env.auth)"
check_lacks "事件日志和状态文件不含命令内容" LEAKCMD "$(cat "$LOGD/events.log" "$W"/*)"
finish
