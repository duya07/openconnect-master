#!/bin/bash
# B14（重启顺序）：确认和启动前检查都通过之后才能停。只看行为：有没有调用 systemctl stop、原会话是否还在
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'
begin() { # 设置里的端口
  pkill -x socat; pkill -x openconnect; sleep 0.3
  settings 'ACCOUNT=1' 'MODE=netns' 'FORWARDER=socat' "SOCKS_PORT=$1" 'WATCH=off'; fake_session 1 8585
}
stops() { grep -cE '(^| )(stop|restart|kill)( .*)? ocm\.service' "$SCTL_LOG"; }
starts() { grep -cE '(^| )(start|restart)( .*)? ocm\.service' "$SCTL_LOG"; }

# 用一个空闲端口，免得和最后一条（自己占用的端口）混在一起
begin 8586; ui main_menu '2\n\nx'
require "对照：菜单 2 回车确认后会停止并重新启动（打桩能记录到）" [ "$(stops)" -ge 1 -a "$(starts)" -ge 1 ]

begin 8585; ui main_menu '2\nq\nx'
check_eq "菜单 2 选 q 取消：没有停止动作" 0 "$(stops)"
check "菜单 2 选 q 取消：原会话还在" alive "$FAKE_OC"

begin 9999; socat TCP4-LISTEN:9999,bind=127.0.0.1,fork TCP4:127.0.0.1:9 & sleep 0.5
ui 'parse_start_opts; main_entry restart' ''
require "启动前检查确实因端口被占失败" [ "$UI_RC" -ne 0 -a "$(starts)" -eq 0 ]
check_eq "restart 检查不通过：没有停止动作" 0 "$(stops)"
check "restart 检查不通过：原会话还在" alive "$FAKE_OC"

begin 8585; ui 'main_entry restart' ''
check "restart 不把自己占用的端口当冲突" [ "$(starts)" -ge 1 ]
finish
