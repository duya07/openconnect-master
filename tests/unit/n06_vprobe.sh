#!/bin/bash
# B：回落代理接通时，观察服务、启动自测、体检都从 netns 里测 VPN 本身，不经对外端口；没有回落时照旧。真 VPN 的部分在 e2e n06_vprobe
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; settings ACCOUNT=1 SOCKS_PORT=8585; fake_session 1 8585; NSIP=$(lib 'echo "$VETH_NS_IP"'); FB=$(lib 'echo "$FB_STATE_FILE"')
mkdir -p /opt/fk /run/netns; touch /run/netns/ocm_vpn_space
# curl 打桩：记下从哪发出、连哪个代理。宿主端口总是通（回落代理），netns 里通不通看 /tmp/vpn-ok
cat > /opt/fk/curl <<'S'
#!/bin/bash
c=$(cat); at=$(sed -n 's/^proxy = "socks5h:\/\/\(.*@\)\{0,1\}\([^"]*\)"$/\2/p' <<<"$c"); u=$(sed -n 's/^url = "\(.*\)"$/\1/p' <<<"$c")
echo "${IN_NS:-host} $at $u" >> /tmp/req; [ ! -x /tmp/hook ] || /tmp/hook
case "$u" in
  *generate_204) if [ -n "${IN_NS:-}" ] && [ ! -e /tmp/vpn-ok ]; then printf '000 1'; else printf '204 0.01'; fi ;;
  *extra*) printf 200 ;;
  *) if [ -n "${IN_NS:-}" ]; then echo 203.0.113.9; else echo 192.0.2.1; fi ;;
esac
S
printf '#!/bin/bash\n[ "$1 $2" = "netns exec" ] && { shift 3; IN_NS=ns exec "$@"; }\ncase "$*" in *"link show"*) echo "2: tun0: <POINTOPOINT,UP,LOWER_UP> mtu 1400" ;; *"route show default"*) echo "default dev tun0" ;; esac\nexit 0\n' > /opt/fk/ip
chmod +x /opt/fk/*
run() { : > /tmp/req; PATH=/opt/fk:$PATH lib "settings_load; $1"; }
S() { run 'gw_host() { :; }; FORCE_EGRESS=1; FALLBACK=1; HOST_EG=192.0.2.1; HOST_EG_AT=$(now_s); EXTRA_PROBE_URL=http://extra.example.com/; sample >/dev/null 2>&1; echo "$S_EGOK $EG_CODE $S_EG $S_XPROBE $FALLBACK"'; }
P() { run 'start_probe; echo $?'; }
D() { run 'read_state; DOC_RUN=1; DOC_INTRA=x; _doc_vpn' | head -n1; }
R() { run 'EG_KIND=public; EG_CODE=204; start_result' 2>&1; }
hosted() { grep -c '^host ' /tmp/req; }

rm -f "$FB"; require "对照：没有回落时启动自测成功" [ "$(P)" = 0 ]; check_eq "没有回落：启动自测经对外端口" "host 127.0.0.1:8585" "$(cut -d' ' -f1,2 /tmp/req)"
check_eq "没有回落：观察服务照旧测出口、额外地址，照旧判断" "1 204 192.0.2.1 200 1" "$(S)"; check_eq "没有回落：观察服务不从 netns 测" 0 "$(grep -c '^ns ' /tmp/req)"
if is_zh; then OK="VPN：已连接，能访问公网"; EGT="VPN 出口 203.0.113.9"; else OK="VPN: connected, internet works"; EGT="203.0.113.9"; fi
check_has "没有回落：体检照旧" "$OK" "$(D)"; check_eq "没有回落：体检经对外端口" "host 127.0.0.1:8585" "$(cut -d' ' -f1,2 /tmp/req)"

echo "1 192.0.2.9:1080 bak" > "$FB"; rm -f /tmp/vpn-ok
check_eq "回落中、VPN 不通：启动自测失败" 1 "$(P)"; check_eq "回落中：启动自测不经对外端口" 0 "$(hosted)"; check_eq "回落中：启动自测连 netns 里的主代理" "ns $NSIP:8585" "$(cut -d' ' -f1,2 /tmp/req | sort -u)"
check_eq "回落中、VPN 不通：观察服务记不通，不测出口和额外地址，不判代理没走 VPN" "0 000 - - 0" "$(S)"; check_eq "回落中：观察服务不经对外端口" 0 "$(hosted)"
D=$(D); check_lacks "回落中、VPN 不通：体检不说能访问公网" "$OK" "$D"; check "回落中、VPN 不通：体检报问题" grep -q '^E' <<<"$D"; check_eq "回落中：体检不经对外端口" 0 "$(hosted)"
touch /tmp/vpn-ok
check_eq "回落中、VPN 通：启动自测成功" 0 "$(P)"; check_eq "回落中、VPN 通：观察服务记通" "1 204 - - 0" "$(S)"
check_has "回落中：启动结果里的出口是 VPN 的，不是回落代理的" "$EGT" "$(R)"; check_eq "回落中：查出口也不经对外端口" 0 "$(hosted)"
# 出口检查改成不看公网：回落还没停的这一刻，观察服务不测 VPN、不报出口故障
rm -f /tmp/vpn-ok; settings ACCOUNT=1 SOCKS_PORT=8585 EGRESS_CHECK=off
check_eq "回落中、不检查出口：观察服务不判出口" "- 0" "$(run 'gw_host() { :; }; FORCE_EGRESS=1; sample >/dev/null 2>&1; echo "$S_EGOK $(grep -c no-egress <<<"$REASON")"')"; check_eq "回落中、不检查出口：一个请求都不发" "" "$(cat /tmp/req)"
settings ACCOUNT=1 SOCKS_PORT=8585
# 测的途中才接通回落：刚才那次成功不算数
rm -f /tmp/vpn-ok "$FB"; printf '#!/bin/bash\necho "1 192.0.2.9:1080 bak" > %s\n' "$FB" > /tmp/hook; chmod +x /tmp/hook
check_eq "测的途中接通了回落：重测，不当作 VPN 通" 1 "$(P)"
finish
