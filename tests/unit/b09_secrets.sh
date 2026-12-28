#!/bin/bash
# B9（不含网关的部分）：现场快照与配置变更事件里不能出现凭据
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; settings 'ACCOUNT=1'
gost -L 'socks5://u:LEAKGOST@127.0.0.1:9105' >/dev/null 2>&1 &
# 只要进程名和参数像 openconnect，不真的连接
mkdir -p /opt/fake; printf '#!/bin/bash\nsleep 300\n' > /opt/fake/openconnect; chmod +x /opt/fake/openconnect
/opt/fake/openconnect --token-secret=LEAKTOKEN --cookie=LEAKCOOKIE vpn.example.com &
/opt/fake/openconnect --token-secret LEAKTOKSP --cookie LEAKCOOKSP vpn.example.com &
sleep 1
P=$(ps -eo args)
for w in LEAKGOST LEAKTOKEN LEAKTOKSP; do require "$w 确实在进程参数里" grep -q "$w" <<<"$P"; done
f=$(lib 'settings_load; read_state; snapshot t' 2>/dev/null)
require "生成了快照" [ -s "$f" ]
S=$(cat "$f")
require "快照的进程列表收录了 gost 和 openconnect" grep -q '127.0.0.1:9105' <<<"$S"
require "快照的进程列表收录了 openconnect 参数" grep -q 'token-secret' <<<"$S"
check_lacks "快照不含代理 URL 里的密码" LEAKGOST "$S"
check_lacks "快照不含 --token-secret=值" LEAKTOKEN "$S"
check_lacks "快照不含 --cookie=值" LEAKCOOKIE "$S"
check_lacks "快照不含 --token-secret 值（空格写法）" LEAKTOKSP "$S"
check_lacks "快照不含 --cookie 值（空格写法）" LEAKCOOKSP "$S"

bash "$OCM" config set OC_EXTRA '--token-secret=LEAKEVENT' >/dev/null 2>&1
bash "$OCM" config set SOCKS_USER LEAKUSER >/dev/null 2>&1
bash "$OCM" config set EXTRA_PROBE_URL 'http://x.example.com/?k=LEAKURL' >/dev/null 2>&1
bash "$OCM" config set MTU 1300 >/dev/null 2>&1
bash "$OCM" config set SOCKS_PASS LEAKPASS >/dev/null 2>&1
require "设置已保存" [ "$(saved OC_EXTRA)" = '--token-secret=LEAKEVENT' ]
E=$(cat "$LOGD/events.log")
check_has "事件仍记下改了哪一项" "CONFIG OC_EXTRA" "$E"
check_lacks "事件不含 OC_EXTRA 的值" LEAKEVENT "$E"
check_lacks "事件不含 EXTRA_PROBE_URL 的值" LEAKURL "$E"
check_has "普通设置照旧记旧值和新值" "CONFIG MTU: auto -> 1300" "$E"
check_lacks "事件不含 SOCKS_USER 的值" LEAKUSER "$E"
check_lacks "事件不含 SOCKS_PASS 的值" LEAKPASS "$E"
# 菜单里改同样的项
no() { lib "i=0; for k in \"\${SET_KEYS[@]}\"; do i=\$((i+1)); [ \"\$k\" = $1 ] && echo \$i; done"; }
: > "$LOGD/events.log"
ui "settings_load; settings_menu" "$(no OC_EXTRA)\n--cookie=LEAKMENU\nx$(no SOCKS_AUTH)\ny\nLEAKUSR2\nLEAKPAS2\nx0\n"
require "菜单里改的设置已保存" [ "$(saved OC_EXTRA)|$(saved SOCKS_USER)|$(saved SOCKS_PASS)" = "--cookie=LEAKMENU|LEAKUSR2|LEAKPAS2" ]
E=$(cat "$LOGD/events.log")
check_lacks "菜单修改：事件不含 OC_EXTRA 的值" LEAKMENU "$E"
check_lacks "菜单修改：事件不含 SOCKS 用户名" LEAKUSR2 "$E"
check_lacks "菜单修改：事件不含 SOCKS 密码" LEAKPAS2 "$E"

# gost v2 不认 v3 的配置文件，仍走命令行：用户名密码要按 URL 编码，并提示会出现在进程参数里
pkill -x gost
printf '#!/bin/bash\n[ "$1" = -V ] && { echo "gost 2.11.5 (go1.18.3 linux/amd64)"; exit; }\necho "$@" > /tmp/gost2.args; exec sleep 60\n' > /opt/fake/gost
printf '#!/bin/bash\n[ "$1 $2" = "netns exec" ] && { shift 3; exec "$@"; }\nexit 0\n' > /opt/fake/ip; chmod +x /opt/fake/gost /opt/fake/ip
OUT=$(PATH=/opt/fake:$PATH lib "settings_defaults; CFG[SOCKS_USER]=bob; CFG[SOCKS_PASS]='p%23w#x'; CFG[SOCKS_PORT]=8585; sup_start_proxy" 2>&1)
check_eq "gost v2：密码按 URL 编码" "-L=socks5://bob:p%2523w%23x@192.168.200.2:8585" "$(cat /tmp/gost2.args 2>/dev/null)"
is_zh && check_has "gost v2：提示建议升级" "gost 版本较旧，SOCKS 密码会出现在进程参数里，建议升级到 v3。" "$OUT"
finish
