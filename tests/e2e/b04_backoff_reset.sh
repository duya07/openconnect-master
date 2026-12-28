#!/bin/bash
# B4：短会话的退避要累加；会话稳定满 300 秒后再断，退避从头开始。真实等待，约 6 分钟
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_conf 'BACKOFF=2 4 6 8'; sup_start
delay_of() { cl "grep ' SUP retry ' $EV | sed -n '${1}s/.*delay=\\([0-9]*\\)s.*/\\1/p'"; }
have_retry() { [ -n "$(delay_of "$1")" ]; }
drop() { kill_oc KILL; require "第 $1 次断开已处理" wait_for 15 have_retry "$1"; }
require "第 1 次会话连上" wait_for 30 session_up 1; sleep 2; drop 1
require "第 2 次会话连上" wait_for 30 session_up 2; sleep 2; drop 2
check_eq "刚连上就断：退避累加" "2 4" "$(delay_of 1) $(delay_of 2)"
require "第 3 次会话连上" wait_for 30 session_up 3
sleep 306; require "第 3 次会话稳定了 300 秒以上" phase_is up
drop 3
check_eq "稳定 300 秒后再断：退避从头开始" 2 "$(delay_of 3)"
finish
