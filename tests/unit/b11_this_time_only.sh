#!/bin/bash
# B11：启动前按 t「只改本次」的值、命令行选项的值，不能在随后按 s 保存时写进设置文件
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'
menu_no() { lib "i=0; for k in \"\${SET_KEYS[@]}\"; do i=\$((i+1)); [ \"\$k\" = $1 ] && echo \$i; done"; }
PORT=$(menu_no SOCKS_PORT); MTU=$(menu_no MTU); AUTH=$(menu_no SOCKS_AUTH)
require "找得到菜单编号" [ -n "$PORT" ] && require "找得到菜单编号" [ -n "$MTU" ]
base() { settings 'ACCOUNT=1' 'SOCKS_PORT=8585' 'MTU=auto'; }
# 走一遍启动前的确认界面，最后回车=启动，再打印这次启动实际会用的值
FLOW='settings_load; apply_overrides; start_confirm; echo "EFFECTIVE port=${CFG[SOCKS_PORT]} mtu=${CFG[MTU]}"'
eff() { grep -o 'EFFECTIVE.*' <<<"$UI_OUT"; }

base; ui "$FLOW" "t\n$PORT\n9999\nx0\n\n"
require "只按 t 改端口，本次生效" [ "$(eff)" = "EFFECTIVE port=9999 mtu=auto" ]
check_eq "只按 t 不写设置文件" 8585 "$(saved SOCKS_PORT)"

base; ui "$FLOW" "t\n$PORT\n9999\nx0\ns\n$MTU\n1300\nx0\n\n"
require "s 里改的 MTU 已保存" [ "$(saved MTU)" = 1300 ]
check_eq "t 的端口没有随 s 一起保存" 8585 "$(saved SOCKS_PORT)"
check_eq "本次启动仍用 t 的端口" "EFFECTIVE port=9999 mtu=1300" "$(eff)"

base; ui "$FLOW" "t\n$PORT\n9999\nx0\ns\n$PORT\n7777\nx0\n\n"
check_eq "s 里改了同一项：设置文件以 s 为准" 7777 "$(saved SOCKS_PORT)"
check_eq "s 里改了同一项：本次也以 s 为准" "EFFECTIVE port=7777 mtu=auto" "$(eff)"

# SOCKS 认证是两个值一起改，走的是另一段代码
AFLOW='settings_load; apply_overrides; start_confirm; echo "EFFECTIVE auth=${CFG[SOCKS_USER]}:${CFG[SOCKS_PASS]}"'
base; ui "$AFLOW" "t\n$AUTH\ny\nusr1\npas1\nx0\n\n"
require "只按 t 改 SOCKS 认证，本次生效" [ "$(eff)" = "EFFECTIVE auth=usr1:pas1" ]
check_eq "只按 t 改 SOCKS 认证：不写设置文件" "" "$(saved SOCKS_USER)$(saved SOCKS_PASS)"
base; ui "$AFLOW" "t\n$AUTH\ny\nusr1\npas1\nx0\ns\n$AUTH\ny\nusr2\npas2\nx0\n\n"
check_eq "s 里又改了 SOCKS 认证：设置文件以 s 为准" "usr2:pas2" "$(saved SOCKS_USER):$(saved SOCKS_PASS)"
check_eq "s 里又改了 SOCKS 认证：本次也以 s 为准" "EFFECTIVE auth=usr2:pas2" "$(eff)"

base; ui "parse_start_opts -P 9999; $FLOW" "s\n$MTU\n1300\nx0\n\n"
require "s 里改的 MTU 已保存（命令行）" [ "$(saved MTU)" = 1300 ]
check_eq "命令行 -P 的端口没有随 s 一起保存" 8585 "$(saved SOCKS_PORT)"
finish
