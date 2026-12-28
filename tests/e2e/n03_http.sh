#!/bin/bash
# 同一个端口同时支持 SOCKS5、HTTP、HTTP CONNECT：无密码能用；有密码时三种都要对的密码；回落代理接通时也一样。密码从标准输入给 curl，不进参数
. "$(dirname "$0")/_lib.sh"
PW='a#b%z:z'
gw_up; cl_up
# 经代理访问。$1=协议 $2=用户 $3=密码（用户为空 = 不带认证）。输出「状态码 来访地址」
px() {
  local p=http; [ "$1" != socks5 ] || p=socks5h
  { printf 'proxy = "%s://127.0.0.1:8585"\nurl = "http://www.example.com/"\nmax-time = 8\nsilent\nwrite-out = " %%{http_code} %%{http_connect}"\n' "$p"
    [ "$1" != connect ] || echo proxytunnel
    [ -z "$2" ] || printf 'proxy-user = "%s:%s"\n' "$2" "$3"; } | docker exec -i "$CL" curl -K - 2>/dev/null; }
three() { # 说明 来访地址前缀 用户 密码
  local k r; for k in socks5 http connect; do r=$(px $k "$3" "$4"); check "$1：$k 能用（$r）" [ "${r#"$2"}" != "$r" ]; done; }
refused() { # 说明 用户 密码
  local k r want; for k in socks5 http connect; do
    r=$(px $k "$2" "$3"); case $k in socks5) want=" 000 000" ;; http) want=" 407 000" ;; connect) want=" 000 407" ;; esac
    check_eq "$1：$k 被拒" "$want" "$r"; done; }

OUT=$(cl 'ocm start 2>&1'); require "没设密码能连上" phase_is up
check_has "启动结果写明两种协议" "VPN 已连接：SOCKS5 / HTTP 127.0.0.1:8585" "$OUT"
check_has "ocm status 写明两种协议" "SOCKS5 / HTTP 127.0.0.1:8585" "$(cl 'ocm status')"
three "没设密码" 10.77.0. "" ""

cl 'ocm stop' >/dev/null; cl_conf SOCKS_USER=bob "SOCKS_PASS=$PW" KILL_SWITCH=proxy BACKOFF=60
printf 'bak|socks5|%s|1080\n' "$INET_IP" | docker exec -i "$CL" bash -c 'cat > /etc/oc-master/proxies.conf; chmod 600 /etc/oc-master/proxies.conf'
gw 'gost -L socks5://:1080 >/dev/null 2>&1 & sleep 1; kill -0 $!' || error "网关上的上游代理起不来"
cl 'ocm start' >/dev/null 2>&1; require "设了密码能连上" phase_is up
three "有密码，密码对" 10.77.0. bob "$PW"
refused "有密码，密码错" bob wrong
refused "有密码，没给" "" ""
check_eq "有密码：SOCKS4 不能绕过" "" "$(cl 'curl -s --max-time 8 -x socks4a://bob@127.0.0.1:8585 http://www.example.com/')"

gw 'pkill -STOP -x ocserv; pkill -STOP ocserv; true'; kill_oc KILL
fb_on() { [ "$(n_events ' SUP fallback on ')" -ge 1 ]; }; require "掉线后接通回落代理" wait_for 30 fb_on
three "走回落代理，密码对" "$SUBNET3." bob "$PW"
refused "走回落代理，密码错" bob wrong
refused "走回落代理，没给密码" "" ""
finish
