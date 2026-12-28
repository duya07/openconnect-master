# shellcheck shell=bash
# B2 用例共用：假的 ip（默认路由存在 /tmp/route 里）、"VPN 断了没还原"的现场、整机模式的存档
# shellcheck disable=SC2034  # 由各用例使用
SAVED=/var/lib/oc-master/host-net.saved
export ROUTE0="default via 192.0.2.1 dev eth0"
cat > /usr/local/bin/ip <<'S'
#!/bin/bash
case "$*" in
  *"route show default"*) cat /tmp/route 2>/dev/null ;;
  "route add "*) shift 2; echo "$*" >> /tmp/route ;;
esac
exit 0
S
chmod +x /usr/local/bin/ip; hash -r
vpn_dns() { printf '#@VPNC_GENERATED@\nnameserver 10.77.0.1\n' > /etc/resolv.conf; }
route_now() { cat /tmp/route 2>/dev/null; }
dns_now() { cat /etc/resolv.conf; }
broken_net() { : > /tmp/route; vpn_dns; : > "$LOGD/events.log"; } # 默认路由没了、DNS 还是 VPN 的
