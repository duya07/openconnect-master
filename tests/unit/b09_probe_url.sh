#!/bin/bash
# B9：「额外探测 URL」里的令牌不进 curl 的参数；显示时遮住 ? 之后；ocm config get 例外，原样输出
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'
U='http://127.0.0.1:8099/lib?k=LEAKURL&q=a"b\c'
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s): open("/tmp/paths","a").write(s.path+"\n"); s.send_response(204); s.end_headers()
    def log_message(s,*a): pass
http.server.HTTPServer(("127.0.0.1",8099),H).serve_forever()' &
printf 'services:\n- name: p\n  addr: "127.0.0.1:9100"\n  handler:\n    type: socks5\n    auth:\n      username: bob\n      password: pw1\n  listener:\n    type: tcp\n' > /tmp/p.yaml
gost -C /tmp/p.yaml >/dev/null 2>&1 & sleep 2
curl -s -o /dev/null "$U"; WANT=$(cat /tmp/paths); require "对照：直接访问能收到完整的查询参数" grep -q 'LEAKURL.*q=' <<<"$WANT"
printf '#!/bin/bash\necho "$*" >> /tmp/args.log\nexec /usr/bin/curl "$@"\n' > /usr/local/bin/curl; chmod +x /usr/local/bin/curl; hash -r

settings 'ACCOUNT=1' "$(printf 'EXTRA_PROBE_URL=%q' "$U")"
require "设置读得出来" [ "$(saved EXTRA_PROBE_URL)" = "$U" ]
probe() { : > /tmp/paths; : > /tmp/args.log; lib "settings_load; egress_probe extra '$1' '$2' '$3' 5; echo \"\$?:\$EG_CODE\""; }
for v in '直连||' '经带认证的代理|127.0.0.1:9100|bob|pw1'; do
  IFS='|' read -r n at su sp <<<"$v"
  check_eq "$n：访问成功" 0:204 "$(probe "$at" "$su" "$sp")"
  check_eq "$n：对方收到的地址和直接访问时一样" "$WANT" "$(cat /tmp/paths)"
  require "$n：记录到了 curl 的参数" [ -s /tmp/args.log ]
  check_lacks "$n：令牌不在 curl 的参数里" LEAKURL "$(cat /tmp/args.log)"
done

shown() { check_lacks "$1：不显示令牌" LEAKURL "$2"; check_has "$1：显示为 ?<redacted>" '/lib?<redacted>' "$2"; }
shown "config list" "$(bash "$OCM" config list 2>&1)"
shown "config set" "$(bash "$OCM" config set EXTRA_PROBE_URL "$U" 2>&1)"
no=$(lib 'i=0; for k in "${SET_KEYS[@]}"; do i=$((i+1)); [ "$k" = EXTRA_PROBE_URL ] && echo $i; done')
ui 'settings_load; settings_menu' "$no\n\n0\n"; shown "设置菜单（当前值）" "$UI_OUT"
ui 'settings_load; settings_menu' "$no\nhttp://h.example.com/lib?k=LEAKURL2\nx0\n"; shown "设置菜单（保存后）" "$UI_OUT"
require "菜单确实存下了新值" [ "$(saved EXTRA_PROBE_URL)" = 'http://h.example.com/lib?k=LEAKURL2' ]
ui 'settings_load; settings_menu ovr' "$no\nhttp://h.example.com/lib?k=LEAKURL3\nx0\n"; shown "只改本次" "$UI_OUT"
check_eq "config get 原样输出" 'http://h.example.com/lib?k=LEAKURL2' "$(bash "$OCM" config get EXTRA_PROBE_URL)"
bash "$OCM" config set EXTRA_PROBE_URL 'h.example.com/lib?k=LEAKURL' >/dev/null 2>&1; shown "没写 http:// 的地址" "$(bash "$OCM" config list 2>&1)"
bash "$OCM" config set EXTRA_PROBE_URL 'http://h.example.com/lib' >/dev/null 2>&1
check_has "没有 ? 的地址原样显示" 'http://h.example.com/lib ' "$(bash "$OCM" config list | grep '^EXTRA_PROBE_URL')"

# 快照里的进程参数：别的程序带着这种地址时也遮住
mkdir -p /opt/fake; printf '#!/bin/bash\nsleep 60\n' > /opt/fake/gost; chmod +x /opt/fake/gost; /opt/fake/gost -F 'socks5://192.0.2.9:1080?auth=LEAKURL' & sleep 0.5
f=$(lib 'settings_load; read_state; snapshot t' 2>/dev/null); require "快照收录了这个进程" grep -q '192.0.2.9:1080' "$f"
check_lacks "快照：? 之后遮住" LEAKURL "$(cat "$f")"
finish
