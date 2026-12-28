#!/bin/bash
# F：诊断报告默认先给结论；--full 与改动前的输出逐字一致（report/full.* 由改动前的 v8.3.0 脚本生成）；两种格式数字对得上
. /tests/unit/_lib.sh
EV=$LOGD/events.log; T0=1700000000; settings 'ACCOUNT=1'
e() { printf '%(%Y-%m-%dT%H:%M:%S%z)T e=%s %s\n' $((T0+$1)) $((T0+$1)) "$2" >> "$EV"; }
st() { e "$1" "STATUS from=$2 to=$3 heal=${7:-0} held=$4 held_h=x session_age=${6:-500} session_age_h=x session_pid=${8:--} reason=${5:-ok} oc=- tun=-/- socks=- gwtcp=${9:-5ms}"; }
ex() { e "$1" "SUP exit session=1 rc=1 kind=$2 session_age=500 session_age_h=x was_up=1"; }
rep() { lib "now_s() { echo $((T0+${NOW:-86400})); }; cmd_report $*" 2>&1; }
fresh() { : > "$EV"; }
GONE="openconnect-gone(state-file-still-present)"
# 断一次：$1=时刻 $2=上次恢复的时刻 $3=断多久 $4=DOWN|DEGRADED $5=原因 $6=openconnect 退出分类 $7=gwtcp
drop() { st "$1" UP "$4" $(($1-$2)) "$5" 500 1 - "${7:-5ms}"; [ -z "$6" ] || ex $(($1+1)) "$6"; st $(($1+$3)) "$4" UP "$3"; }
if is_zh; then
  H="最近 1 天"; NOREC="这段时间没有记录。"; CAUSE="常见原因: "; LATEST="最近故障: "; ADV="建议    : "
  A1="账号或密码被拒，|先在「管理 VPN 账户」里核对"; A2="多数故障是能登录但上不了网，|先运行 ocm doctor"; A3="多数故障时连不上 VPN 网关，|可能是网关或本机网络的问题"; A4="服务器会定时断开会话，|可以在设置里开「定时重连」"; A5="没有需要处理的问题"
  C1="出口不通 3 次；网络中断 1 次"; DROPS() { echo "断线    : $1 次$2"; }; MAX="，最长 "; RE() { echo "重连    : $1 次（定时 $2，其它 $3）"; }; ON() { echo "在线    : $1%（不算人工停止的时间）"; }; NOW1() { echo "当前    : $1（$2）"; }; UPW=已连接; STW=已停止
  TOT() { echo "共 $1 条，只显示最近 10 条。"; }; LAST="持续 "; STILL="还没恢复（"; USAGE="用法：ocm log report [天数] [--full]"; OUTS="异常/断线次数："; PLAN="（定时重连 "; NEVER="一直停着，没有连接"; STOPD="没恢复就停止了"
else
  H="Last 1 days"; NOREC="No records for this period."; CAUSE="Causes  : "; LATEST="Latest  : "; ADV="Advice  : "
  A1="username or password rejected;|check it in [Manage VPN Accounts]"; A2="mostly logged in but no internet;|run ocm doctor first"; A3="mostly the VPN gateway is down;|a gateway or local network problem"; A4="the server ends sessions by time;|try [Planned restart] in Settings"; A5="nothing needs attention"
  C1="no internet 3; network drop 1"; DROPS() { echo "Drops   : $1$2"; }; MAX=", longest "; RE() { echo "Reconn. : $1 (planned $2, other $3)"; }; ON() { echo "Online  : $1% (time stopped not counted)"; }; NOW1() { echo "Now     : $1 ($2)"; }; UPW=connected; STW=stopped
  TOT() { echo "$1 in total, latest 10 shown."; }; LAST="lasted "; STILL="still down ("; USAGE="Usage: ocm log report [days] [--full]"; OUTS="Anomalies/outages: "; PLAN=" ("; NEVER="stopped all the time"; STOPD="stopped before it recovered"
fi
advice() { # 说明 期望（| 处换行）
  local w="$ADV${2%%|*}"; check_has "$1" "$w" "$R"; [[ "$2" != *"|"* ]] || check_has "$1（下一行）" "          ${2#*|}" "$R"; }
wid() { python3 -c 'import sys,unicodedata as u; print(max([sum(2 if u.east_asian_width(c) in "WF" else 1 for c in l.rstrip("\n")) for l in sys.stdin] or [0]))'; }
head_ok() { local t n; t=$(sed '/^$/,$d' <<<"$R"); n=$(wc -l <<<"$t"); check "$1：结论不超过 12 行（$n 行）、44 列（$(wid <<<"$t") 列）" [ "$n" -le 12 -a "$(wid <<<"$t")" -le 44 ]; }

# --full 与改动前逐字一致
cp /tests/unit/report/events.txt "$EV"; NOW=100000 rep 7 --full > /tmp/full
check "--full 与改动前逐字一致" cmp /tests/unit/report/full.$OCM_LANG /tmp/full
NOW=100000 rep --full 7 > /tmp/full2; check "参数顺序不影响" cmp /tmp/full /tmp/full2
R=$(NOW=100000 rep 7); F=$(cat /tmp/full); head_ok "综合日志"
# 结论里的数字从 --full 里取出来再比（综合日志 13 次断线，其中 5 次定时重连）
n=$(grep -F "$OUTS" <<<"$F" | grep -o '[0-9]*$'); avail=$(grep -o '[0-9.]*%' <<<"$F" | head -1)
check_eq "对照：--full 有 13 次断线" 13 "$n"
check_has "断线次数一致，并写明定时重连" "$(DROPS "$n" "${PLAN}5")" "$R"
check_has "最长一次一致" "${MAX}1m57s" "$R"; check "对照：--full 里最长也是 1m57s" grep -q ' 1m57s ' <<<"$F"
check_has "在线占比一致（$avail）" "$(ON "$(printf '%.1f' "${avail%\%}")")" "$R"
ox=$(grep -oE '(openconnect 退出|openconnect exited) [0-9]+' <<<"$F" | grep -oE '[0-9]+$'); pl=$(grep -o 'planned=[0-9]*' <<<"$F" | cut -d= -f2)
check_has "重连次数一致" "$(RE "$ox" "$pl" $((ox-pl)))" "$R"
check_has "当前状态" "$(NOW1 "$STW" 2h38m)" "$(NOW=$((86400+7200+4303+9517)) rep 7)"

# 五种建议
fresh; st 0 INIT UP 0; drop 1000 0 60 DEGRADED 'no-egress(public:000)' ""; drop 5000 1060 60 DEGRADED 'no-egress(public:000)' watch-request; drop 9000 5060 750 DEGRADED 'no-egress(public:000)' ""; drop 20000 9750 30 DOWN "$GONE" network; R=$(rep 1)
advice "出口不通占一半以上" "$A2"; check_has "标题" "$H" "$R"; check_has "常见原因按次数排" "$CAUSE$C1" "$R"; check_has "最近故障" "$LATEST$(date -d "@$((T0+20000))" '+%m-%d %H:%M')" "$R"; check_has "最近故障时长" "${LAST}30s" "$R"; check_has "最长一次" "${MAX}12m30s" "$R"; check_has "当前" "$(NOW1 "$UPW" 18h26m)" "$R"; head_ok "出口不通"
fresh; st 0 INIT UP 0; drop 1000 0 60 DEGRADED 'no-egress(public:000)' ""; drop 5000 1060 60 DOWN "$GONE" network; R=$(rep 1); advice "正好一半也算" "$A2"
drop 9000 5060 60 DOWN "$GONE" network; R=$(rep 1); advice "不到一半：不给这条建议" "$A5"
fresh; st 0 INIT UP 0; drop 1000 0 60 DOWN "$GONE" network FAIL; drop 5000 1060 60 DEGRADED tun-missing "" FAIL; R=$(rep 1); advice "网关连不上占一半以上" "$A3"; head_ok "网关连不上"
fresh; st 0 INIT UP 0; e 999 "CHANGE GW_REACH:1->0(tcp=-,ping=-)"; drop 1000 0 60 DOWN "$GONE" network -; R=$(rep 1); advice "网关解析不到（没有 gwtcp）也算网关连不上" "$A3"
fresh; st 0 INIT UP 0; drop 1000 0 60 DOWN "$GONE" server-terminated; drop 5000 1060 60 DOWN "$GONE" session-expired; R=$(rep 1); advice "服务器断开只有 2 次：不给建议" "$A5"
drop 9000 5060 60 DOWN "$GONE" server-terminated; R=$(rep 1); advice "服务器断开满 3 次" "$A4"; head_ok "服务器断开"
settings 'ACCOUNT=1' 'SESSION_RESTART=110m'; R=$(rep 1); advice "已经开了定时重连：不再建议" "$A5"; settings 'ACCOUNT=1'
e 9100 "SUP paused reason=auth authfails=3"; e 9101 "SUP stop reason=failed:auth sessions=3"; R=$(rep 1); advice "最近一次停止是认证失败：排第一" "$A1"; head_ok "认证失败"
e 9200 "SUP up session=1 took=3s pid=9"; R=$(rep 1); advice "后来又连上了：不再说密码被拒" "$A4"
e 9300 "SUP stop reason=failed:auth sessions=3"; e 9400 "SUP stop reason=requested sessions=1"; R=$(rep 1); advice "再后来是正常停止：不说密码被拒" "$A4"

# 没有记录 / 没有故障 / 还没恢复 / 没恢复就停止 / 一直停着
fresh; check_eq "没有记录：只写一句" "$NOREC" "$(rep 7)"; e 0 "WATCH start v8.3.0 pid=1"; check_eq "只有观察服务启动、没有采样：也只写一句" "$NOREC" "$(rep 7)"
rm -f "$EV"; check_eq "日志文件不存在：只写一句" "$NOREC" "$(rep 7)"
fresh; st 0 INIT UP 0; R=$(rep 1); check_has "没有故障：0 次" "$(DROPS 0 "")" "$R"; check_lacks "没有故障：省略常见原因" "$CAUSE" "$R"; check_lacks "没有故障：省略最近故障" "$LATEST" "$R"; advice "没有故障" "$A5"; check_has "没有故障：100%" "$(ON 100.0)" "$R"
fresh; st 0 INIT UP 0; st 80000 UP DOWN 80000 "$GONE"; R=$(rep 1); check_has "还没恢复：写明已多久" "${STILL}1h46m" "$R"; check_has "还没恢复：也算进最长" "${MAX}1h46m" "$R"
st 80100 DOWN STOPPED 100; R=$(rep 1); check_has "没恢复就停止" "$STOPD" "$R"
fresh; st 0 INIT STOPPED 0; R=$(rep 1); check_has "一直停着" "$NEVER" "$R"
# 定时重连不算故障
fresh; st 0 INIT UP 0; e 6600 "SUP planned-restart session=1 age=6600 limit=6600 limit_h=x pid=77"; ex 6602 planned; st 6603 UP DOWN 6603 "$GONE" 6600 1 77; st 6610 DOWN UP 7; R=$(rep 1)
check_has "只有定时重连：断线里注明" "$(DROPS 1 "${PLAN}1")" "$R"; check_lacks "只有定时重连：不算故障" "$CAUSE" "$R"

# 列表：10 条不提示，11 条提示共几条
many() { local i l=0; fresh; st 0 INIT UP 0; for ((i=1;i<=$1;i++)); do drop $((i*1000)) $l 60 DOWN "$GONE" network; l=$((i*1000+60)); done; R=$(rep 1); }
lines() { grep -c ' UP→DOWN ' <<<"$R"; }
many 10; check_eq "10 条：全列" 10 "$(lines)"; check_lacks "10 条：不提示" "$(TOT 10)" "$R"
many 11; check_eq "11 条：只列 10 条" 10 "$(lines)"; check_has "11 条：写明共 11 条" "$(TOT 11)" "$R"; check_has "11 条：给出完整命令" "ocm log report 1 --full" "$R"
check_lacks "11 条：去掉的是最早那条" "$(date -d "@$((T0+1000))" '+%Y-%m-%dT%H:%M:%S')" "$R"; check_eq "--full 列全 11 条" 11 "$(rep 1 --full | grep -c ' UP→DOWN ')"

# 参数
for a in abc '7 8' '--ful' '-1' '7 --full x' ''"''"; do O=$(lib "cmd_log report $a; echo rc=\$?" 2>&1); check_has "参数「$a」：返回 2" "rc=2" "$O"; check_has "参数「$a」：说明用法" "$USAGE" "$O"; done
fresh; st 0 INIT UP 0; check_eq "不带参数＝7 天；08 按十进制" "7 8" "$(for a in "" 08; do rep $a | head -1 | grep -o '[0-9]*'; done | tr '\n' ' ' | sed 's/ $//')"
ui 'cmd_log report 7' ''; check_eq "正常返回 0（保留 set -e）" 0 "$UI_RC"; fresh; ui 'cmd_log report 7' ''; check_eq "没有记录也返回 0" 0 "$UI_RC"
finish
