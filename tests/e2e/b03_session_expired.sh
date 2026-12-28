#!/bin/bash
# B3：网关重启使会话凭证失效（openconnect 退出码 2），密码一直正确，不能当成密码错而停止
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_conf 'BACKOFF=1 1 1'; sup_start
gone() { [ "$(n_events " SUP exit session=$1 ")" -ge 1 ]; }
for i in 1 2 3; do
  require "第 $i 次会话连上（密码是对的）" wait_for 40 session_up $i
  sleep 2; gw_restart
  require "网关重启后第 $i 次会话结束" wait_for 60 gone $i
  require "凭证被拒：退出码 2" clq "grep -q 'SUP exit session=$i rc=2 ' $EV"
done
check "3 次之后仍能重新连上" wait_for 40 session_up 4
check "没有停在 failed:auth" [ "$(phase)" != failed:auth ]
check_eq "3 次都记为 session-expired" 3 "$(n_events ' SUP exit .* kind=session-expired ')"
finish
