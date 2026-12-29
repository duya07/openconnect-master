#!/bin/bash
# A：什么时候发通知。用假时钟走真的观察主循环：sample 按场景给结果，notify_exec 换成记一行，时刻都是相对 T0 的秒数
. /tests/unit/_lib.sh
W=/var/lib/oc-master/watch; NS=$W/notify-state; RP=/run/oc-master/run.conf; PH=/run/oc-master/phase; FB=/run/oc-master/fallback
if is_zh; then D="ocm：VPN 不通已超过"; L="（"; R="）"; WC="连不上 VPN"; WE="能登录，但出不了公网"; WX="附加探测地址访问不了"; WF="代理没有走 VPN"; WO="隧道或代理异常"; WB="，正在走回落代理"; REC="ocm：VPN 已恢复，本次故障"; AUTH="ocm：账号或密码被拒，已停止重连"; SF="ocm：自动连接失败"; NR="ocm：VPN 已断开，当前设置不会自动重连"
  declare -A SW=([account]="账户读取失败" [netns]="网络命名空间建不起来" [kill-switch]="断线保护设置失败" [routes]="SSH 保护路由设置失败" [proxy]="代理启动失败")
else D="ocm: VPN has been down for over"; L=" ("; R=")"; WC="cannot connect to the VPN"; WE="logged in, but no internet access"; WX="the extra probe URL is unreachable"; WF="the proxy is not using the VPN"; WO="tunnel or proxy problem"; WB=", using the fallback proxy"; REC="ocm: VPN is back, this outage lasted"; AUTH="ocm: username or password rejected, reconnecting stopped"; SF="ocm: automatic connection failed"; NR="ocm: VPN disconnected, the current settings do not reconnect"
  declare -A SW=([account]="cannot read the account" [netns]="cannot create the network namespace" [kill-switch]="cannot set up the kill switch" [routes]="cannot set up the SSH protection routes" [proxy]="cannot start the proxy"); fi
# 场景每行：时刻 状态 阶段[@写入时刻[+附注]] [选项...]。状态写 tick = 两次采样之间的轻量检查，不采样。
# 选项：rp=时刻:TTY（重写 run.conf） fb=1|0（回落代理在用） why=原因 rc=N（之后通知命令的结果） cmd=0|1（有没有填命令） jump=N（对时把时钟拨快 N 秒，开机秒数不变）
sim() { # 场景。KEEP=1 接着上一次的状态文件（观察服务重启）；BOOT=名字 开机标识；AFTER=时长；CMD=空 表示没填
  printf '%s\n' "$1" > /tmp/scene; [ -n "${KEEP:-}" ] || rm -f "$W"/* "$RP" "$FB" /tmp/last; [ -n "${KEEP:-}" ] || echo 0 > /tmp/nrc
  : > /tmp/sent; echo "${BOOT:-A}" > /tmp/boot; settings ACCOUNT=1 "NOTIFY_CMD=${CMD-x}" "NOTIFY_AFTER=${AFTER:-10m}"
  lib 'T0=1700000000; echo 0 > /tmp/clock; echo 0 > /tmp/jump; settings_load; N=0
    now_s() { echo $((T0 + $(cat /tmp/clock) + $(cat /tmp/jump))); }; up_s() { echo $((5000 + $(cat /tmp/clock))); }; nf_boot() { cat /tmp/boot; }
    sleep() { :; }; svc_active() { return 1; }; snapshot() { :; }; disk_guard() { :; }; pgrep() { return 1; }
    notify_exec() { echo "$(cat /tmp/clock) $1 $2" >> /tmp/sent; return "$(cat /tmp/nrc)"; }
    settle() { [ -z "$NF_PID" ] || while builtin kill -0 "$NF_PID" 2>/dev/null; do command sleep 0.01; done; }
    sample() {
      local l at ph o; TICK=$((TICK+1)); settle
      while :; do
        N=$((N+1)); l=$(sed -n "${N}p" /tmp/scene); [ -n "$l" ] || { builtin kill -TERM $$; exit; }
        read -r at CAND ph o <<<"$l"; echo "$at" > /tmp/clock
        case "$ph" in none) rm -f "$PHASE_FILE" ;; *@*+*) echo "${ph%@*} $((T0+$(o=${ph#*@}; echo "${o%+*}"))) ${ph#*+}" > "$PHASE_FILE" ;; *@*) echo "${ph%@*} $((T0+${ph#*@}))" > "$PHASE_FILE" ;; *) echo "$ph $((T0+1))" > "$PHASE_FILE" ;; esac
        case "$CAND" in UP) REASON=""; S_OCPID=100 ;; DEGRADED) REASON="gost-gone"; S_OCPID=100 ;; FALLBACK) REASON="x"; S_OCPID=100 ;; *) REASON=""; S_OCPID="-" ;; esac
        for o in $o; do case "$o" in
          rp=*) o=${o#rp=}; echo "#TTY=${o#*:}" > "$RUN_PROFILE"; touch -d "@$((T0+${o%:*}))" "$RUN_PROFILE" ;;
          fb=1) echo "1 192.0.2.1:1 x" > "$FB_STATE_FILE" ;; fb=0) rm -f "$FB_STATE_FILE" ;;
          why=*) REASON=${o#why=} ;; jump=*) echo "${o#jump=}" > /tmp/jump ;; rc=*) echo "${o#rc=}" > /tmp/nrc ;; cmd=0) CFG[NOTIFY_CMD]="" ;; cmd=1) CFG[NOTIFY_CMD]=x ;; esac; done
        [ "$CAND" = tick ] || break
        notify_tick; settle
      done
      S_E=$(now_s); S_OCAGE=500; S_SESS=500; ST_HAVE=1; ST_MODE=netns; LINE="ts st=$CAND"; S_EG="-"; S_GWTCP=5ms; S_GWIP=1.2.3.4; S_TUNIP=-; S_NAT=1; S_FWD=1; S_VETH=1; S_SOCKS=204; S_SOCKSMS=1; S_TPING=-; S_RX=-; S_TX=-; S_TUN=tun0; S_TUNST=UP; S_GWPING=-
    }
    src=$(declare -f _watch_loop | sed "s/left=.*end - .*/left=0;/"); [[ "$src" == *"left=0;"* ]] || exit 9
    eval "$src"; _watch_loop' >/tmp/sim.out 2>&1; local rc=$?; require "场景跑到了结尾（rc=$rc；$(tail -n1 /tmp/sim.out)）" [ $rc = 0 ]
}
sent() { cat /tmp/sent; }
ev_of() { cut -d' ' -f1,2 /tmp/sent | tr '\n' ' ' | sed 's/ $//'; }
seqs() { local i; for i in $(seq "$1" "$2" "$3"); do echo "$i $4"; done; }   # 从 间隔 到 其余

# --- 故障与恢复 ---
sim "0 UP up
$(seqs 30 30 600 'DOWN reconnecting')
630 UP up
660 UP up"
check_eq "没满 10 分钟就恢复：不发" "" "$(sent)"
sim "0 UP up
$(seqs 30 30 1200 'DOWN reconnecting')
1230 UP up
1260 UP up
1290 UP up"
check_eq "满时长发一条，恢复发一条，时长是实际的" "630 outage $D 10m00s$L$WC$R
1260 recovered $REC 20m00s" "$(sent)"
sim "0 UP up
$(seqs 30 30 630 'DOWN reconnecting')
660 UP up
690 DOWN reconnecting
720 UP up
750 DOWN reconnecting
780 DOWN reconnecting"
check_eq "来回只通 1 次：不算恢复，也不重发" "630 outage" "$(ev_of)"
sim "0 UP up
$(seqs 30 30 330 'DOWN reconnecting')
360 UP up
$(seqs 390 30 660 'DOWN reconnecting')"
check_eq "中途只通 1 次：时长接着算" "630 outage" "$(ev_of)"
sim "0 UP up
$(seqs 30 30 330 'DOWN reconnecting')
360 UP up
390 UP up
$(seqs 420 30 990 'DOWN reconnecting')"
check_eq "恢复后再坏算新故障：不满时长不发" "" "$(sent)"
sim "0 UP up
$(seqs 30 30 630 'DOWN reconnecting')
660 UP up fb=1
690 UP up
720 UP up
750 UP up fb=0
780 UP up"
check_eq "还在走回落代理：不算恢复，切回后才发" "630 outage 780 recovered" "$(ev_of)"
sim "0 STOPPED starting
$(seqs 30 30 600 'STOPPED connecting')"
check_eq "从没连上过：从开始连接算起，也发" "600 outage" "$(ev_of)"
sim "0 UP up
30 DOWN reconnecting
$(seqs 60 30 600 'DOWN reconnecting jump=3600')
630 DOWN reconnecting"
check_eq "故障中对时把时钟拨快 1 小时：不提前发，时长也不受影响" "630 outage $D 10m00s$L$WC$R" "$(sent)"
AFTER=1m sim "0 DOWN up
179 DOWN up
180 DOWN up"
check_eq "设置文件里手改成 1 分钟：按最短 3 分钟" "180 outage" "$(ev_of)"

# --- 原因 ---
AFTER=3m sim $'0 UP up\n30 DOWN reconnecting fb=1\n230 DOWN reconnecting'; check_eq "原因：走着回落代理" "$D 3m20s$L$WC$WB$R" "$(cut -d' ' -f3- /tmp/sent)"
why() { AFTER=3m sim "0 $1
180 $1"; check_eq "原因：$2" "$D 3m00s$L$2$R" "$(cut -d' ' -f3- /tmp/sent)"; }
why 'DEGRADED up why=no-egress(public:000)' "$WE"; why 'DEGRADED up why=no-egress(extra:000)' "$WX"; why 'FALLBACK up' "$WF"; why 'DEGRADED up' "$WO"
for p in starting connecting reconnecting; do why "DEGRADED $p" "$WC"; done   # 有 openconnect 进程，但还没登录上

# --- 停止 ---
sim "0 UP up
$(seqs 30 30 300 'DOWN reconnecting')
330 STOPPED stopped@330
$(seqs 450 120 1200 'STOPPED stopped@330')"
check_eq "人工停止：不发" "" "$(sent)"
sim "0 UP up rc=1
$(seqs 30 30 630 'DOWN reconnecting')
640 STOPPED stopped@640
760 STOPPED stopped@640
880 STOPPED stopped@640"
check_eq "人工停止：取消没发成功的补发，也不发恢复" "630 outage" "$(ev_of)"
sim "0 UP up
$(seqs 30 30 300 'DOWN reconnecting')
310 tick stopped@310
340 tick starting rp=340:0
$(seqs 360 30 660 'DOWN connecting')"
check_eq "停 30 秒后被定时任务启动：故障接着算" "630 outage" "$(ev_of)"
sim "0 UP up
$(seqs 30 30 300 'DOWN reconnecting')
310 tick stopped@310
400 STOPPED connecting rp=400:0
$(seqs 430 30 990 'DOWN connecting')
1000 DOWN connecting"
check_eq "停 90 秒、期间没采到样：故障从头算" "1000 outage" "$(ev_of)"
sim "0 UP up
$(seqs 30 30 300 'DOWN reconnecting')
310 STOPPED stopped@310
$(seqs 370 30 730 'STOPPED connecting rp=315:0')"
check_eq "停止时采到了、下次采样已过 60 秒：故障从头算" "" "$(ev_of)"
sim "0 UP up
$(seqs 30 30 300 'DOWN reconnecting')
310 tick stopped@310
315 tick starting rp=315:1
$(seqs 330 30 900 'DOWN connecting')
930 DOWN connecting"
check_eq "终端上重新启动：立即从头算" "930 outage" "$(ev_of)"
S="0 UP up"; for i in $(seq 1 6); do S+="
$((i*150)) tick stopped@$((i*150))
$((i*150+5)) tick starting rp=$((i*150+5)):0
$((i*150+30)) DOWN connecting
$((i*150+120)) DOWN reconnecting"; done
sim "$S"; check_eq "定时任务每两分半重启一次：照样发出来" "780 outage" "$(ev_of)"

# --- 停止类事件 ---
sim $'0 UP up rp=-900:1\n30 DOWN reconnecting\n60 STOPPED failed:auth@50\n180 STOPPED failed:auth@50\n300 STOPPED failed:auth@50'
check_eq "运行一段时间后密码被拒：立即发一条" "60 auth $AUTH" "$(sent)"
sim $'0 STOPPED none\n10 STOPPED connecting rp=5:1\n60 STOPPED failed:auth@125'; check_eq "终端启动后 120 秒内失败：不发" "" "$(sent)"
sim $'0 STOPPED none\n10 STOPPED connecting rp=5:1\n130 STOPPED failed:auth@126'; check_eq "终端启动后 121 秒失败：发" "130 auth" "$(ev_of)"
sim $'0 STOPPED none\n10 STOPPED connecting rp=5:0\n60 STOPPED failed:auth@50'; check_eq "定时任务启动后马上失败：发" "60 auth" "$(ev_of)"
for k in "${!SW[@]}"; do sim $'0 STOPPED none\n10 STOPPED starting\n30 STOPPED failed:'"$k@20"; check_eq "开机自连失败（$k）" "30 start-failed $SF$L${SW[$k]}$R" "$(sent)"; done
sim $'0 UP up rp=-9:1\n30 DOWN up\n40 STOPPED stopped:no-reconnect@38\n160 STOPPED stopped:no-reconnect@38'; check_eq "不自动重连：立即发" "40 outage $NR" "$(sent)"
# 不自动重连：终端上启动、从没连上过、120 秒内，三条都满足才不发
nr() { sim "0 STOPPED none
10 STOPPED connecting rp=5:$1
130 STOPPED stopped:no-reconnect@$2"; }
nr 1 50+never-up; check_eq "不自动重连，终端启动后没连上过：不发" "" "$(sent)"; check "也不算发过" grep -qx 'DONE=' "$NS"
nr 1 65; check_eq "不自动重连，终端启动、连上后 60 秒断开：照发" "130 outage $NR" "$(sent)"
nr 0 50+never-up; check_eq "不自动重连，定时任务启动、没连上过：照发" "130 outage $NR" "$(sent)"
nr 1 126+never-up; check_eq "不自动重连，终端启动后 121 秒才失败：照发" "130 outage $NR" "$(sent)"
sim "0 UP up
$(seqs 30 30 630 'DOWN reconnecting')
660 STOPPED failed:auth@650
780 UP up rp=700:0
810 UP up"
check_eq "故障以密码被拒结束：之后不再发恢复" "630 outage 660 auth" "$(ev_of)"

# --- 停止类限频 ---
cron_auth() { local i s=""; for i in "$@"; do s+="
$i STOPPED connecting rp=$i:0
$((i+60)) STOPPED failed:auth@$((i+50))"; done; echo "$s"; }
sim "0 STOPPED none$(cron_auth 100 400 700)"; check_eq "定时任务反复启动、密码一直错：只发一条" "160 auth" "$(ev_of)"
KEEP=1 sim "1000 STOPPED failed:auth@750$(cron_auth 1100)"; check_eq "观察服务重启后限频仍有效" "" "$(sent)"
KEEP=1 BOOT=B sim "0 STOPPED none$(cron_auth 100)"; check_eq "机器重启后重新算" "160 auth" "$(ev_of)"
sim "0 STOPPED none$(cron_auth 100)
400 UP up rp=390:0
430 UP up$(cron_auth 700)"; check_eq "中间恢复过再错：又发一条" "160 auth 760 auth" "$(ev_of)"
sim "0 STOPPED none$(cron_auth 100)
400 UP up rp=390:0$(cron_auth 700)"; check_eq "中间只通 1 次：不算恢复，不再发" "160 auth" "$(ev_of)"
sim "0 STOPPED none$(cron_auth 100)
300 STOPPED connecting rp=300:1
450 STOPPED failed:auth@440"; check_eq "终端上启动过：重新算" "160 auth 450 auth" "$(ev_of)"
sim "0 STOPPED none
300 STOPPED connecting rp=300:1
350 STOPPED failed:auth@340$(cron_auth 600)"; check_eq "终端启动马上失败没发：不算发过" "660 auth" "$(ev_of)"
sim "0 STOPPED none$(cron_auth 100)
400 STOPPED failed:account@390$(cron_auth 700)
900 STOPPED failed:account@890"; check_eq "先密码被拒、后账户读不出：各发一条" "160 auth 400 start-failed" "$(ev_of)"
sim "0 STOPPED none rc=1$(cron_auth 100)
170 tick failed:auth@150
235 tick failed:auth@150
300 tick failed:auth@150
365 tick failed:auth@150
500 STOPPED failed:auth@150 rc=0$(cron_auth 700)"; check_eq "三次都没发成功：不算发过，下次再停时重新试" "160 auth 235 auth 365 auth 760 auth" "$(ev_of)"

# --- 补发 ---
F="0 UP up rc=22
$(seqs 30 30 630 'DOWN reconnecting')"
sim "$F
$(seqs 640 10 1000 'DOWN reconnecting')"
check_eq "失败后隔 60 秒补发，最多 2 次" "630 outage 700 outage 770 outage" "$(ev_of)"
sim "$F
640 DOWN reconnecting rc=0
$(seqs 650 10 1000 'DOWN reconnecting')"; check_eq "补发成功就停" "630 outage 700 outage" "$(ev_of)"
sim "$F
640 UP up rc=0
650 UP up
$(seqs 660 10 900 'UP up')"; check_eq "补发前恢复：取消旧的，只发恢复" "630 outage 650 recovered" "$(ev_of)"
sim "0 STOPPED none rc=1$(cron_auth 100)
$(seqs 170 5 400 'tick failed:auth@150')"; check_eq "停止状态下补发不等下一次采样" "160 auth 230 auth 295 auth" "$(ev_of)"

# --- 观察服务或机器重启、升级 ---
O="0 UP up
$(seqs 30 30 660 'DOWN reconnecting')"
sim "$O"; KEEP=1 sim "$(seqs 700 30 1500 'DOWN reconnecting')"; check_eq "故障中观察服务重启：不重发" "" "$(sent)"
KEEP=1 sim $'1600 UP up\n1630 UP up\n1660 UP up'; check_eq "观察服务停机期间恢复的：启动后补一条" "1630 recovered $REC 26m10s" "$(sent)"
KEEP=1 sim $'1700 UP up\n1730 UP up'; check_eq "恢复通知也不重发" "" "$(sent)"
sim "0 UP up
$(seqs 30 30 330 'DOWN reconnecting')"; KEEP=1 sim "$(seqs 360 30 660 'DOWN reconnecting')"; check_eq "故障中途观察服务重启：时长接着算" "630 outage" "$(ev_of)"
sim $'0 UP up\n60 STOPPED failed:auth@50\n70 STOPPED failed:auth@50'; KEEP=1 sim $'200 STOPPED failed:auth@50'; check_eq "停止通知在观察服务重启后不重发" "" "$(sent)"
sim $'0 UP up\n60 STOPPED failed:auth@50'; KEEP=1 sim $'100 STOPPED failed:auth@50\n125 STOPPED failed:auth@50\n200 STOPPED failed:auth@50'; check_eq "命令执行到一半、没收到结果就重启：宁可重发一次" "125 auth" "$(ev_of)"
for p in failed:auth failed:netns stopped:no-reconnect; do sim "0 STOPPED $p@-500
120 STOPPED $p@-500"; check_eq "刚升级上来：$p 是旧账，不发" "" "$(sent)"; done
sim $'0 STOPPED failed:auth@-500\n100 STOPPED connecting rp=90:0\n160 STOPPED failed:auth@150'; check_eq "升级后新的失败照发" "160 auth" "$(ev_of)"
sim "$O"; KEEP=1 BOOT=B sim $'5 STOPPED failed:netns@3\n65 STOPPED failed:netns@3'; check_eq "机器重启后开机自连失败：照发" "5 start-failed" "$(ev_of)"
sim "$O"; KEEP=1 BOOT=B sim $'5 UP up\n35 UP up'; check_eq "机器重启后不提以前的故障" "" "$(sent)"
sim "$O"; echo 'START=垃圾' > "$NS"; KEEP=1 sim $'700 DOWN up\n730 UP up\n760 UP up'; check_eq "状态文件坏了：当空的" "" "$(sent)"; check "坏文件被换成好的" grep -q '^START=0$' "$NS"
check_eq "状态文件权限" 600 "$(stat -c %a "$NS")"; check "没有留下临时文件" [ ! -e "$NS.tmp" ]

# --- 没填命令 ---
: > "$LOGD/events.log"; CMD="" sim "0 UP up
$(seqs 30 30 900 'DOWN reconnecting')
930 UP up
960 UP up
990 STOPPED failed:auth@980"; check_eq "没填命令：什么都不发" "" "$(sent)"; check_lacks "没填命令：事件日志里也没有" NOTIFY "$(cat "$LOGD/events.log")"
CMD="" sim "0 UP up
$(seqs 30 30 900 'DOWN reconnecting')
930 DOWN reconnecting cmd=1"; check_eq "故障中途填上命令：照发" "930 outage $D 15m00s$L$WC$R" "$(sent)"
CMD="" sim $'0 UP up\n60 STOPPED failed:auth@50\n180 STOPPED failed:auth@50 cmd=1\n300 STOPPED failed:auth@50'; check_eq "没填命令时的停止：记为已处理，之后填上也不翻旧账" "" "$(sent)"

# --- cmd_stop 收尾、RUN_PROFILE 的 #TTY 行 ---
stub_systemctl; rm -f /run/oc_manager.pid /run/oc_manager.state
for p in up reconnecting starting stopping; do echo "$p 1" > $PH; lib cmd_stop >/dev/null 2>&1; check_eq "supervisor 被强杀、阶段停在 $p：停止后是 stopped" stopped "$(cut -d' ' -f1 $PH)"; done
for p in failed:auth stopped:no-reconnect stopped; do echo "$p 1" > $PH; lib cmd_stop >/dev/null 2>&1; check_eq "停止后保留 $p" "$p 1" "$(cat $PH)"; done
touch /tmp/svc-active; echo "up 1" > $PH; lib 'systemctl() { case "$1" in is-active) return 0 ;; esac; }; cmd_stop' >/dev/null 2>&1; check_eq "没停掉：不写 stopped" "up 1" "$(cat $PH)"; rm -f /tmp/svc-active
lib 'settings_defaults; LAUNCH_LOG=x; run_profile_write' > /dev/null; check "不在终端上启动：#TTY=0" grep -qx '#TTY=0' $RP
script -qec 'bash -c ". /opt/ocm/lib.sh; settings_defaults; LAUNCH_LOG=x; run_profile_write" /opt/ocm/oc_master.sh' /dev/null >/dev/null; check "在终端上启动：#TTY=1" grep -qx '#TTY=1' $RP
finish
