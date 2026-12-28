#!/bin/bash
# B9：备用代理的密码不进任何进程的参数，特殊字符照样原样生效。上游是带认证的真 gost
. /tests/unit/_lib.sh
PF=/etc/oc-master/proxies.conf
PW="LEAKUP%4#:@'\\\"x|&\$ z"; ENC='LEAKUP%254%23%3A%40%27%5C%22x%7C%26%24%20z'; YQ="'LEAKUP%4#:@''\\\"x|&\$ z'"
require "对照：编码后的写法和原密码一致" [ "$(lib "_pct_enc \"\$(cat <<'X'
$PW
X
)\"")" = "$ENC" ]

# 上游：socks5 / http / http+tls / ss，都要认证；后面是返回固定地址的 HTTP 服务
python3 -c '
import http.server
class H(http.server.BaseHTTPRequestHandler):
    def do_GET(s): s.send_response(200); s.end_headers(); s.wfile.write(b"192.0.2.77")
    def log_message(s,*a): pass
http.server.HTTPServer(("127.0.0.1",8099),H).serve_forever()' &
up() { printf -- '- name: s%s\n  addr: "127.0.0.1:%s"\n  handler:\n    type: %s\n    auth:\n      username: %s\n      password: %s\n  listener:\n    type: %s\n' "$1" "$1" "$2" "$3" "$YQ" "$4"; }
{ echo "services:"; up 9101 socks5 bob tcp; up 9102 http bob tcp; up 9103 http bob tls; up 9104 ss aes-256-gcm tcp; } > /tmp/up.yaml
gost -C /tmp/up.yaml >/tmp/up.log 2>&1 & sleep 2
require "带认证的上游都在监听" [ "$(ss -Hlnt | grep -cE ':(8099|910[1-4]) ')" = 5 ]

# 记录壳：所有可能碰到密码的命令都先记下参数再执行真身
for c in gost curl awk sed grep timeout mktemp sha256sum tr od cat; do
  r=$(command -v $c); [ "$r" = /usr/local/bin/$c ] && { mv "$r" /opt/$c.real; r=/opt/$c.real; }
  printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> /tmp/args.log\n%sexec -a %s %s "$@"\n' $c \
    "$([ $c = curl ] && echo 'a=("$@"); for i in "${!a[@]}"; do [ "${a[i]}" != https://api.ipify.org ] || a[i]=http://127.0.0.1:8099/; done; set -- "${a[@]}"; ')" $c "$r" > /usr/local/bin/$c
  chmod +x /usr/local/bin/$c
done; hash -r
put() { printf '%s\n' "$1" > $PF; chmod 600 $PF; : > /tmp/args.log; }
ptest() { bash "$OCM" proxy test 2>&1; }

put 'x|socks5|127.0.0.1|9101|bob|wrong'; check_lacks "对照：上游确实在验密码" 192.0.2.77 "$(ptest)"
for l in "socks5|127.0.0.1|9101|bob|$PW" "http|127.0.0.1|9102|bob|$PW" "https|127.0.0.1|9103|bob|$PW" "ss|127.0.0.1|9104|aes-256-gcm|$PW" \
         "socks5://bob:$ENC@127.0.0.1:9101" "http://bob:$ENC@127.0.0.1:9102" "ss://aes-256-gcm:$ENC@127.0.0.1:9104"; do
  n=${l%%LEAKUP*}; put "x|$l"; o=$(ptest)
  check_has "ocm proxy test 能通：$n" 192.0.2.77 "$o"
  require "记录到了 gost 的参数：$n" grep -q '^gost .*-F' /tmp/args.log
  check_lacks "密码不在任何参数里：$n" LEAKUP "$(cat /tmp/args.log)"
done

# 每种类型的生成结果：密码原样、占位符不残留、文件权限 600
gen() { put "x|$1"; rm -f /tmp/out.yaml*; lib 'proxy_parse "$(proxy_line 1)" && _proxy_gen_yaml "$P_URL" "$P_HOST" 192.0.2.8 "$P_PORT" 127.0.0.1:1 0 /tmp/out.yaml'; }
for t in socks5 socks4 socks4a http https ss socks5+tls socks5+ws socks5+wss; do
  gen "$t|p.example.com|1080|bob|$PW"; Y=$(cat /tmp/out.yaml 2>/dev/null)
  check_has "$t：密码原样写进配置" "password: $YQ" "$Y"
  check_lacks "$t：没有残留占位符" OCMPH "$Y"
  check_eq "$t：权限 600，没有临时文件" "600 /tmp/out.yaml" "$(stat -c '%a %n' /tmp/out.yaml*)"
  check_lacks "$t：密码不在任何参数里" LEAKUP "$(cat /tmp/args.log)"
done
gen 'socks5|p.example.com|1080'; check "没有认证的代理照常生成" grep -q 'addr: 192.0.2.8:1080' /tmp/out.yaml
gen 'socks5+ws://p.example.com:80?path=/a:b@c'; check "参数里的 : 和 @ 不会被当成密码" grep -q '/a:b@c' /tmp/out.yaml
gen 'socks5://bob:a%zz@p.example.com:1080'; check_eq "密码编码写坏：按失败处理" "1|" "$?|$(ls /tmp/out.yaml* 2>/dev/null)"
# gost 若改了占位符的写法（例如加引号），不能把占位符当密码用
printf '#!/bin/bash\n/opt/gost.real "$@" | sed -E "s/(password: )(OCMPH.*)/\\1\\"\\2\\"/"\n' > /usr/local/bin/gost
gen "socks5|p.example.com|1080|bob|$PW"; check_eq "占位符没换干净：按失败处理，不留文件" "1|" "$?|$(ls /tmp/out.yaml* 2>/dev/null)"
finish
