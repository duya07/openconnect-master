#!/bin/bash
# A：自动重连关着时的通知。真 supervisor + 真观察服务：终端上启动、从没连上过不发；连上后不久断开照发；不在终端上启动、没连上过照发
. "$(dirname "$0")/_lib.sh"; . "$(dirname "$0")/_fallback.sh"
gw_up; cl_up
# shellcheck disable=SC2016
cl_conf WATCH=on SAMPLE_INTERVAL=5 AUTO_RECONNECT=off 'NOTIFY_CMD=echo "$OCM_EVENT" >> /tmp/got'
got() { cl 'cat /tmp/got 2>/dev/null' | tr '\n' ' '; }
n_got() { [ "$(got | wc -w)" -ge "$1" ]; }
handled() { clq 'grep -qxF "STOP=$(cat /run/oc-master/phase)" /var/lib/oc-master/watch/notify-state'; }
tty_start() { cl 'script -qec "ocm start" /dev/null' >/dev/null 2>&1; clq "grep -qx '#TTY=1' /run/oc-master/run.conf"; }
field3() { cl "awk '{print \$3}' /run/oc-master/phase"; }

# 先正常走一遍，让观察服务有状态文件：没有的话，第一次停止会被当成升级前的旧账，什么都不发
require "在终端上启动" tty_start; require "能连上" wait_for 30 phase_is up; require "观察服务在记录" wait_for 60 clq '[ -s /var/lib/oc-master/watch/notify-state ]'
kill_oc KILL; require "断开后停止，不重连" wait_for 30 phase_is stopped:no-reconnect; check_eq "连上过：阶段后面没有附注" "" "$(field3)"
check "连上后不久断开：照发" wait_for 150 n_got 1; check_eq "事件是 outage" "outage " "$(got)"

cl_account wrong; require "在终端上启动" tty_start; require "密码错，停止" wait_for 60 phase_is stopped:no-reconnect; check_eq "从没连上过：阶段后面有附注" never-up "$(field3)"
require "观察服务处理过" wait_for 150 handled; sleep 8; check_eq "终端启动、从没连上过：不发" "outage " "$(got)"

cl 'ocm start' >/dev/null 2>&1; require "不在终端上启动" clq "grep -qx '#TTY=0' /run/oc-master/run.conf"; require "同样停止" wait_for 60 phase_is stopped:no-reconnect
check "不在终端上启动、从没连上过：照发" wait_for 150 n_got 2
check_has "体检、状态页照常认得这个阶段" "stopped:no-reconnect" "$(cl 'ocm status' 2>&1)"
finish
