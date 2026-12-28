#!/bin/bash
# B9：断线期间走备用代理时，带特殊字符的 SOCKS 密码同样按原样生效
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up
gw "gost -L socks5://:1080 >/dev/null 2>&1 & sleep 1; kill -0 \$!" || error "网关上的备用代理起不来"
cl_conf KILL_SWITCH=proxy SOCKS_USER=bob 'SOCKS_PASS=a#b%zz' BACKOFF=60
cl "printf 'bak|socks5|$INET_IP|1080\n' > /etc/oc-master/proxies.conf; chmod 600 /etc/oc-master/proxies.conf"
raw() { cl "python3 /tests/e2e/socks_raw.py 8585 bob '$1' www.example.com 2>&1"; }
sup_start; check "能连上" wait_for 30 phase_is up
gw 'pkill -STOP -x ocserv; pkill -STOP ocserv; true'; kill_oc KILL
fb_on() { [ "$(n_events ' SUP fallback on ')" -ge 1 ]; }
check "掉线后接通备用代理" wait_for 30 fb_on
OUT=$(raw 'a#b%zz')
check "原样密码能通过认证并经备用代理出去（来访地址 $OUT）" [ "${OUT#"$SUBNET3".}" != "$OUT" ]
check_has "错误密码仍被拒" "认证被拒" "$(raw 'x')"
check_lacks "密码不在进程参数里" 'a#b%zz' "$(cl 'ps -eo args')"
finish
