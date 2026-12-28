#!/bin/bash
# 测试网关（在网关容器里运行）：ocserv + DNS + 一个冒充"公网"的 HTTP 服务。
#   GW_IP    网关地址（gw.test 解析到这里）    INET_IP  "公网"地址，其余域名都解析到这里
#   ROUTES   只下发这些网段（空 = 全部流量走 VPN）
set -e
mkdir -p /etc/ocserv /run/ocserv /run/gw; cd /etc/ocserv
ip addr add "$INET_IP/32" dev lo; ip addr add 10.88.0.1/32 dev lo
certtool --generate-privkey --outfile k.pem 2>/dev/null
printf 'cn = "gw.test"\ndns_name = "gw.test"\nexpiration_days = 30\nsigning_key\ntls_www_server\n' > t.tmpl
certtool --generate-self-signed --load-privkey k.pem --template t.tmpl --outfile c.pem 2>/dev/null
printf 'secret\\1x\nsecret\\1x\n' | ocpasswd -c /etc/ocserv/pw u1
cat > conf <<'C'
auth = "plain[passwd=/etc/ocserv/pw]"
tcp-port = 443
run-as-user = nobody
run-as-group = daemon
socket-file = /run/ocserv/s
server-cert = /etc/ocserv/c.pem
server-key = /etc/ocserv/k.pem
isolate-workers = false
max-clients = 16
max-same-clients = 0
keepalive = 300
cookie-timeout = 300
device = vpns
ipv4-network = 10.77.0.0/24
dns = 10.77.0.1
tunnel-all-dns = false
cisco-client-compat = true
max-ban-score = 0
C
for r in $ROUTES; do echo "route = $r" >> conf; done
# HTTP：/generate_204 → 204；/broken → 503；其它 → 返回来访者的地址（经 VPN 来的是 10.77.0.x）
cat > /run/gw/http.sh <<'H'
#!/bin/bash
read -r _ path _
h=""; while IFS= read -r l; do l=${l%$'\r'}; [ -n "$l" ] || break; [[ "${l,,}" == host:* ]] && h=${l#*: }; done
echo "$h$path" >> /run/gw/http.log
# /run/gw/hijack 里列出的域名：冒充劫持页面，一律返回 200
if grep -qxF "$h" /run/gw/hijack 2>/dev/null; then printf 'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 5\r\n\r\nlogin'; exit; fi
case "$path" in
  /broken) printf 'HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n' ;;
  */generate_204) printf 'HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n' ;;
  *) printf 'HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: %d\r\n\r\n%s' ${#SOCAT_PEERADDR} "$SOCAT_PEERADDR" ;;
esac
H
chmod +x /run/gw/http.sh
socat TCP4-LISTEN:80,fork,reuseaddr EXEC:/run/gw/http.sh &
echo "nameserver 127.0.0.1" > /etc/resolv.conf   # 网关自己（备用代理用例）也用下面的 DNS
echo "$GW_IP" > /run/gw/dns-ip   # gw.test 的地址，可写多个（空格分隔）
# 两个守护循环：停掉进程就会重新拉起；/run/gw/dns-off 存在时 DNS 不应答
( while :; do
    if [ -e /run/gw/dns-off ]; then sleep 0.5; continue; fi
    a=(); for ip in $(cat /run/gw/dns-ip); do a+=("--address=/gw.test/$ip"); done
    dnsmasq -k --conf-file=/dev/null --user=root --no-hosts --no-resolv --local-ttl=1 \
      "${a[@]}" "--address=/#/$INET_IP" >/dev/null 2>&1 || true
    sleep 0.3
  done ) &
while :; do ocserv -f -c conf >>/run/gw/ocserv.log 2>&1 || true; sleep 1; done
