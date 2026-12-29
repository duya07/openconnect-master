#!/bin/bash
# A：通知命令的设置与执行。存盘一字不差、处处不显示内容；固定环境；不进进程参数；超时后子进程一并结束；ocm notify test 的各种结果
. /tests/unit/_lib.sh
stub_systemctl; accounts 'A|u|p|a.example.com|'
if is_zh; then SETD="已设置"; EMPTY="（空）"; FMT="通知时长格式：10m / 1h30m / 纯数字（分钟），最短 3 分钟"; OFF="诊断日志关着，不会发通知。"; OK="通知命令执行成功。没收到的话，检查命令里的地址和令牌。"; BAD="通知命令失败（退出码 7）。可以直接在终端运行它，看报错。"; TMO="通知命令 20 秒没有结束，已中止。"; NONE="还没有设置通知命令。"; MSG="ocm：这是一条测试通知"; TITLE="ocm 通知"
else SETD="set"; EMPTY="(empty)"; FMT="Notify delay format: 10m / 1h30m / bare number (minutes), at least 3 minutes"; OFF="The diagnostic log is off, no notifications will be sent."; OK="The notify command succeeded. If nothing arrived, check the address and token in it."; BAD="The notify command failed (exit code 7). Run it in a terminal to see the error."; TMO="The notify command did not finish within 20 seconds and was aborted."; NONE="No notify command is set."; MSG="ocm: this is a test notification"; TITLE="ocm notification"; fi
no() { lib "i=0; for k in \"\${SET_KEYS[@]}\"; do i=\$((i+1)); [ \"\$k\" = $1 ] && echo \$i; done"; }
nt() { NT=$(bash "$OCM" notify "$@" 2>&1); NT_RC=$?; }
cmdset() { printf 'ACCOUNT=1\nNOTIFY_CMD=%q\n' "$1" > "$SET"; chmod 600 "$SET"; }   # 不经参数写进设置

# 旧设置文件没有这两项
settings ACCOUNT=1; check_eq "旧设置：命令为空" "" "$(saved NOTIFY_CMD)"; check_eq "旧设置：时长默认 10m" 10m "$(saved NOTIFY_AFTER)"
L=$(bash "$OCM" config list 2>&1); check "没设置：列表显示空" grep -qF "NOTIFY_CMD         = $EMPTY" <<<"$L"
nt test; check_eq "没设置：退出码 1" 1 "$NT_RC"; check_has "没设置：说明" "$NONE" "$NT"
for a in "" "foo" "test x"; do # shellcheck disable=SC2086
  nt $a; check_eq "notify「$a」：用法错误" 2 "$NT_RC"; done

# 存盘再读一字不差，处处不显示
C=$'a="$HOME/中 文"; b=\'tok-LEAKCMD\'; echo "$a" | sed \'s#\\\\#/#g\' && printf "%s\\n" `id` $((1+1)) > /dev/null; # 感叹号! * ? ~ '
OUT=$(bash "$OCM" config set NOTIFY_CMD "$C" 2>&1); check_eq "config get 一字不差" "$C" "$(bash "$OCM" config get NOTIFY_CMD)"
OUT2=$(bash "$OCM" config set DEGRADED_WAIT 60 2>&1; bash "$OCM" config set DEGRADED_WAIT 90 2>&1); check_eq "改别的设置后再读仍一字不差" "$C" "$(bash "$OCM" config get NOTIFY_CMD)"
L=$(bash "$OCM" config list -v 2>&1); check "列表显示已设置" grep -qE "^NOTIFY_CMD +=.* $SETD " <<<"$L"
ui 'settings_load; settings_menu' '0\n'; M=$UI_OUT; ui 'settings_load; settings_edit_item NOTIFY_CMD' '\n'; M2=$UI_OUT; check_has "菜单显示已设置" "$SETD" "$(grep -F "$(no NOTIFY_CMD))" <<<"$M")"
check_lacks "config set 的回显不显示命令内容" LEAKCMD "$OUT"; check_lacks "改别的设置时也不显示" LEAKCMD "$OUT2"; check_lacks "列表不显示命令内容" LEAKCMD "$L"; check_lacks "菜单不显示命令内容" LEAKCMD "$M$M2"
ui 'settings_load; settings_edit_item NOTIFY_CMD' 'curl -K "/root/x y" --data "t=$OCM_MESSAGE" # tok-LEAKCMD2\n\n'; check_eq "菜单里填的一字不差" 'curl -K "/root/x y" --data "t=$OCM_MESSAGE" # tok-LEAKCMD2' "$(saved NOTIFY_CMD)"; check_has "菜单保存后的回显" "$SETD" "$UI_OUT"
check_lacks "事件日志不含命令内容" "LEAKCMD" "$(cat "$LOGD/events.log")"; check "事件日志记了改过" grep -q 'CONFIG NOTIFY_CMD' "$LOGD/events.log"
bash "$OCM" config set NOTIFY_CMD $'a\nb' >/dev/null 2>&1; check_eq "含换行：拒绝" 2 "$?"
ui 'settings_load; settings_edit_item NOTIFY_CMD' '\055\n\n'; check_eq "菜单里输入 - 清空" "" "$(saved NOTIFY_CMD)"

for v in 3m 3 10m 1h30m 90; do bash "$OCM" config set NOTIFY_AFTER $v >/dev/null 2>&1; check_eq "时长 $v：接受" "0 $v" "$? $(saved NOTIFY_AFTER)"; done
for v in off 0 2m 2 "" abc 10s; do R=$(bash "$OCM" config set NOTIFY_AFTER "$v" 2>&1); check_eq "时长「$v」：拒绝" "2 90" "$? $(saved NOTIFY_AFTER)"; check_has "时长「$v」：说明" "$FMT" "$R"; done
R=$(bash "$OCM" config set WATCH off 2>&1); check_lacks "没设通知命令：关诊断日志不提示" "$OFF" "$R"
R=$(bash "$OCM" config set NOTIFY_CMD true 2>&1); check_has "诊断日志关着时填命令：提示" "$OFF" "$R"
R=$(bash "$OCM" config set WATCH on 2>&1); check_lacks "打开诊断日志：不提示" "$OFF" "$R"; R=$(bash "$OCM" config set WATCH off 2>&1); check_has "填了命令再关诊断日志：提示" "$OFF" "$R"

# 执行
: > "$LOGD/events.log"
cmdset 'printf "%s|%s|%s|%s|%s|%s" "$OCM_EVENT" "$OCM_TITLE" "$OCM_MESSAGE" "$OCM_HOST" "$PWD" "$HOME" > /tmp/got; readlink /proc/self/fd/0 > /tmp/fd0; : tok-LEAKCMD'
nt test; check_eq "成功：退出码 0" 0 "$NT_RC"; check_has "成功：说明" "$OK" "$NT"; check_eq "收到的变量和工作目录" "test|$TITLE|$MSG|$(hostname)|/|/root" "$(cat /tmp/got)"; check_eq "标准输入是 /dev/null" /dev/null "$(cat /tmp/fd0)"
cmdset 'env | sort > "/tmp/env.$(cat /tmp/envno)"; umask >> "/tmp/env.$(cat /tmp/envno)"'
echo 1 > /tmp/envno; (cd /tmp || exit; umask 077; export http_proxy=http://x:1 HTTPS_PROXY=y all_proxy=z LANG=xx c=1 rc=2 p=3 t0=4 HOME=/nonexist FOO='多 行'; PATH=/opt/evil:$PATH bash "$OCM" notify test >/dev/null 2>&1)
echo 2 > /tmp/envno; env -i PATH=/usr/bin:/bin:/usr/sbin:/sbin bash "$OCM" notify test >/dev/null 2>&1
require "两次都执行了" [ -s /tmp/env.1 -a -s /tmp/env.2 ]; check_eq "从哪里启动，命令看到的环境都一样" "$(cat /tmp/env.2)" "$(cat /tmp/env.1)"
check_eq "环境里只有这几项" "HOME LANG OCM_EVENT OCM_HOST OCM_MESSAGE OCM_TITLE PATH PWD SHLVL _" "$(grep -o '^[A-Za-z_]*=' /tmp/env.1 | tr -d = | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')"
cmdset 'echo "$(whoami)"; exit 7'; nt test; check_eq "失败：退出码 1" 1 "$NT_RC"; check_has "失败：带命令的退出码" "$BAD" "$NT"
cmdset 'exit 124'; nt test; check_lacks "命令自己返回 124：不当成超时" "$TMO" "$NT"
cmdset 'nosuchcmd-tok-LEAKCMD'; nt test; check_eq "命令不存在：退出码 1" 1 "$NT_RC"; check_lacks "不显示命令的输出" "LEAKCMD" "$NT"

# 进程参数：运行中扫一遍全部进程，再看快照（子进程的参数里有令牌，快照要去掉）
cmdset ': tok-LEAKCMD; touch /tmp/running; read -t 4 < <(sleep 9); true'; bash "$OCM" notify test >/dev/null 2>&1 & N=$!
for _ in $(seq 50); do [ -e /tmp/running ] && break; sleep 0.1; done; require "通知命令正在运行" [ -e /tmp/running ]
check_eq "任何进程的参数里都没有命令内容" "" "$(cat /proc/[0-9]*/cmdline 2>/dev/null | tr '\0' ' ' | grep -ao 'tok-[L]EAKCMD')"; wait $N
cmdset 'rm -f /tmp/running; touch /tmp/running; bash -c "sleep 12; : ocm tok-LEAKCMD"'; rm -f /tmp/running; bash "$OCM" notify test >/dev/null 2>&1 & N=$!
for _ in $(seq 50); do pgrep -f 'sleep 12; : ocm tok-[L]EAKCMD' >/dev/null && break; sleep 0.1; done; require "对照：这时 ps 看得到子进程的令牌" bash -c 'ps -eo args | grep -q "ocm tok-[L]EAKCMD"'
S=$(lib 'read_state; snapshot t' 2>/dev/null); require "快照生成了" [ -s "$S" ]; check_lacks "快照里没有" "LEAKCMD" "$(cat "$S")"; check_has "快照照常列出别的进程" "oc_master.sh notify test" "$(cat "$S")"; wait $N

# 超时：不理会 TERM 的子进程也要结束
cmdset '(trap "" TERM; echo $BASHPID > /tmp/kid; while :; do sleep 1; done) & wait'; rm -f /tmp/kid; T0=$SECONDS; nt test; T=$((SECONDS-T0))
check_eq "超时：退出码 1" 1 "$NT_RC"; check_has "超时：说明" "$TMO" "$NT"; check "约 20 秒中止（$T 秒）" [ $T -ge 19 -a $T -le 27 ]; require "子进程起来过" [ -s /tmp/kid ]; sleep 0.3; check_eq "子进程一并结束（容器里没人回收，僵尸算已结束）" "" "$(ps -o stat= -p "$(cat /tmp/kid)" | grep -v '^Z')"
check_eq "事件只记事件名和退出码" "event=test rc=0 event=test rc=7 event=test rc=124" "$(grep -o 'NOTIFY .*' "$LOGD/events.log" | sed 's/NOTIFY //' | awk '!s[$0]++' | grep -v 'rc=127' | tr '\n' ' ' | sed 's/ $//')"; check_lacks "事件日志不含命令内容" "LEAKCMD" "$(cat "$LOGD/events.log")"
finish
