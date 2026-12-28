#!/bin/bash
# B3：退出原因判定。会话连上过就不算密码错；凭证被拒算 session-expired；真的密码错仍是 auth
. /tests/unit/_lib.sh
k() { # 退出码 本次是否连上过 openconnect 输出
  printf '%s\n' "$3" > /run/oc-master/oc-session.log; lib "sup_classify $1 $2"; }
check_eq "没连上 + Login failed" auth "$(k 1 0 'Login failed.')"
check_eq "没连上 + 反复要求登录（nc）" auth "$(k 1 0 $'frmLogin\nfrmLogin\nfrmLogin\nfrmLogin')"
check_eq "连上过 + 退出码 2 + cookie 被拒" session-expired "$(k 2 1 'Cookie was rejected by server; exiting.')"
check_eq "连上过，日志里有登录类字样也不算密码错" session-expired "$(k 2 1 $'Failed to authenticate\nCookie is no longer valid, ending session')"
check_eq "没连上 + 退出码 2（凭证被拒）" session-expired "$(k 2 0 'Cookie was rejected by server; exiting.')"
check_eq "服务器终止优先" server-terminated "$(k 1 1 'Server terminated connection (session timeout)')"
check_eq "其它" network "$(k 1 1 'Failed to connect to host')"
finish
