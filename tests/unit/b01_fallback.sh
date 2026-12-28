#!/bin/bash
# B1：出口变成本机（代理没走 VPN）的判断。默认路由经隧道时，看公网、看附加地址都要判；不检查时不判也不发请求
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; fake_session 1 8585
NAT=$(lib 'echo "$NAT_SUBNET"'); mkdir -p /run/netns
printf '#!/bin/bash\ncase "$*" in *"link show"*) echo "2: tun0: <POINTOPOINT,UP,LOWER_UP> mtu 1400" ;; esac\n' > /usr/local/bin/ip
printf '#!/bin/bash\necho "-A POSTROUTING -s %s -j MASQUERADE"\n' "$NAT" > /usr/local/bin/iptables; chmod +x /usr/local/bin/ip /usr/local/bin/iptables; hash -r
# 采一次样。$1=EGRESS_CHECK $2=模式 $3=默认路由是否经隧道 $4=经代理测得的出口；本机出口固定 192.0.2.1。结果：候选状态
S() {
  : > /tmp/req; if [ "$2" = netns ]; then touch /run/netns/ocm_vpn_space; else rm -f /run/netns/ocm_vpn_space; fi
  lib "settings_defaults; CFG[EGRESS_CHECK]=$1; EXTRA_PROBE_URL=http://lib.example.com/; CFG[EXTRA_PROBE_URL]=\$EXTRA_PROBE_URL; FORCE_EGRESS=1; FALLBACK=1
    read_state() { ST_HAVE=1; ST_MODE=$2; ST_PORT=8585; ST_FWD=socat; ST_USER=''; ST_PASS=''; ST_PROTO=anyconnect; }
    gw_host() { :; }; _tun_default() { return $((1-$3)); }; _tun_any() { return 0; }
    cat() { case \"\$1\" in */ip_forward) echo 1 ;; *) command cat \"\$@\" ;; esac; }
    egress_probe() { EG_CODE=204; EG_MS=1; return 0; }
    curl() { echo \"host \$*\" >> /tmp/req; echo 192.0.2.1; }
    _curl_socks() { echo \"proxy \$*\" >> /tmp/req; echo $4; }
    sample; echo \"\$CAND\${REASON:+ \$REASON}\""; }
ipq() { grep -cE 'api\.ipify\.org|ifconfig\.me' /tmp/req; }
SAME="FALLBACK socks-egress==host-egress(192.0.2.1)"

R=$(S auto netns 1 192.0.2.1); require "对照：看公网 + 出口等于本机，判 FALLBACK（$R）" [ "$R" = "$SAME" ]
R=$(S auto netns 1 198.51.100.7); require "对照：看公网 + 出口不同，判 UP（$R）" [ "$R" = UP ]
require "对照：看公网时确实查询了出口" [ "$(ipq)" -ge 1 ]
check_eq "看附加地址 + 出口等于本机：判 FALLBACK" "$SAME" "$(S extra netns 1 192.0.2.1)"
check_eq "看附加地址 + 出口不同：UP" UP "$(S extra netns 1 198.51.100.7)"
check_eq "不检查 + 出口等于本机：不判" UP "$(S off netns 1 192.0.2.1)"
check_eq "不检查：没有查询出口的请求" 0 "$(ipq)"
check_eq "部分网段 + 看附加地址：不判" UP "$(S extra netns 0 192.0.2.1)"
check_eq "部分网段 + 看附加地址：没有查询出口的请求" 0 "$(ipq)"
check_eq "ocproxy：不判" UP "$(S auto ocproxy 1 192.0.2.1)"
finish
