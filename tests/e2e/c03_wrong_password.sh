#!/bin/bash
# 对照：首次启动密码错，立即停止且只试一次（防止锁号）
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_account wrong; sup_start
check "20 秒内停止" wait_for 20 phase_is failed:auth
check_eq "只尝试登录一次" 1 "$(n_events ' SUP exit ')"
check_has "原因记为 auth" "kind=auth" "$(events)"
finish
