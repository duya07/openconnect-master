#!/bin/bash
# 多地址监听的说法：启动结果、ocm status、主菜单按 LISTEN_UP 区分已监听和暂缺；自测地址只有一套规则；旧状态文件没有 LISTEN_UP 时照旧
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; settings 'ACCOUNT=1' 'SOCKS_PORT=8585' 'LISTEN=127.0.0.1'; fake_session 1 8585
NSIP=$(lib 'echo "$VETH_NS_IP"')
if is_zh; then MISS="还没监听：10.0.0.6，"; MISS2="出现后自动补上。"; NONE="监听地址都还没出现：10.0.0.5, 10.0.0.6。"; NONE2="代理暂时不能用，地址出现后自动补上。"; OK="VPN 已连接：SOCKS5"; OKN="VPN 已连接，但监听地址都还没出现：10.0.0.5, 10.0.0.6。代理暂时不能用，地址出现后自动补上。"
else MISS="Not listening yet: 10.0.0.6; "; MISS2="added once it appears."; NONE="no listen address exists yet: 10.0.0.5, 10.0.0.6. "; NONE2="Proxy unavailable until one appears."; OK="VPN connected: SOCKS5"; OKN="VPN connected, but no listen address exists yet: 10.0.0.5, 10.0.0.6. Proxy unavailable until one appears."; fi
st() { # LISTEN_ADDR [LISTEN_UP]；不给第二个参数 = 旧状态文件
  { printf 'MODE=netns\nACCOUNT_INDEX=0\nVPN_PROTOCOL=anyconnect\nSOCKS_PORT=8585\nFORWARDER=socat\nKILL_SWITCH=on\nLISTEN_ADDR=%s\n' "$1"; [ $# -lt 2 ] || echo "LISTEN_UP=$2"; } > /run/oc_manager.state
  ui 'settings_load; cmd_status' ''; ST=$UI_OUT; ui 'settings_load; show_status' ''; MENU=$UI_OUT
  ui 'settings_load; EG_KIND=none; EG_CODE=; start_result' ''; RES=$UI_OUT; PROBE=$(lib 'read_state; probe_addr "$L_UP"'); }
ssh_hint() { grep -c 'ssh -N -L' <<<"$RES"; }

st 127.0.0.1
check_has "旧状态文件：ocm status 照旧" "SOCKS5 127.0.0.1:8585" "$ST"; check_has "旧状态文件：主菜单照旧" "127.0.0.1:8585" "$MENU"
check_has "旧状态文件：启动结果照旧" "$OK 127.0.0.1:8585" "$RES"; check_eq "旧状态文件：自测 127.0.0.1" 127.0.0.1 "$PROBE"
check_lacks "旧状态文件：不说有地址没监听" "$MISS2" "$ST$MENU$RES"; check_eq "监听 127.0.0.1：给出 SSH 隧道用法" 1 "$(ssh_hint)"
st 10.0.0.5,10.0.0.6 10.0.0.5
for w in ST MENU RES; do
  check_has "部分暂缺 $w：列出已监听的" "10.0.0.5:8585" "${!w}"; check_lacks "部分暂缺 $w：暂缺的不当作可用" "10.0.0.6:8585" "${!w}"
  check_has "部分暂缺 $w：说明哪个没监听" "$MISS" "${!w}"; check_has "部分暂缺 $w：说明会补上" "$MISS2" "${!w}"
done
check_eq "没监听 127.0.0.1：不给 SSH 隧道用法" 0 "$(ssh_hint)"; check_eq "没有 127.0.0.1 时自测第一个已监听的" 10.0.0.5 "$PROBE"
st 10.0.0.5,10.0.0.6 ''
for w in ST MENU RES; do
  check_lacks "全部暂缺 $w：不列代理地址" ":8585" "${!w}"
  check_has "全部暂缺 $w：说明原因" "$NONE" "${!w}"; check_has "全部暂缺 $w：说明代理不能用" "$NONE2" "${!w}"
done
check_has "全部暂缺：启动结果是一整句" "$OKN" "$RES"; check_eq "全部暂缺：不给 SSH 隧道用法" 0 "$(ssh_hint)"; check_eq "全部暂缺：自测 netns 里的地址" "$NSIP" "$PROBE"
st 10.0.0.5,127.0.0.1 10.0.0.5,127.0.0.1
check_has "多个地址都列出来" "10.0.0.5:8585, 127.0.0.1:8585" "$RES"; check_eq "含 127.0.0.1 时自测它" 127.0.0.1 "$PROBE"; check_eq "含 127.0.0.1：给出 SSH 隧道用法" 1 "$(ssh_hint)"
st 0.0.0.0 0.0.0.0; check_eq "0.0.0.0 时自测 127.0.0.1" 127.0.0.1 "$PROBE"; check_eq "0.0.0.0：给出 SSH 隧道用法" 1 "$(ssh_hint)"
st 10.0.0.5,10.0.0.6 10.0.0.6; check_eq "自测的是已监听的，不是设置里的第一个" 10.0.0.6 "$PROBE"

# 启动检查和采样真的用这套地址；全部暂缺时观察服务不报 socks-not-listening
used() { lib 'settings_load; CFG[MODE]=netns; egress_probe() { echo "$2" >&2; return 0; }; _tun_default() { return 0; }; start_probe' 2>&1; }
S() { lib 'settings_defaults; CFG[EGRESS_CHECK]=auto; EXTRA_PROBE_URL=""; FORCE_EGRESS=0; gw_host() { :; }; _tun_default() { return 0; }; _tun_any() { return 0; }
  egress_probe() { echo "$2" > /tmp/at; EG_CODE=204; EG_MS=1; return 0; }; sample; echo "$REASON"'; }
kill "$FAKE_SOCAT"; mkdir -p /run/netns; touch /run/netns/ocm_vpn_space; sleep 0.5
st 10.0.0.5,10.0.0.6 10.0.0.6; check_eq "启动检查用已监听的地址" 10.0.0.6:8585 "$(used)"
check_has "对照：该监听却没在监听，照旧报" socks-not-listening "$(S)"; check_eq "采样用已监听的地址" 10.0.0.6:8585 "$(cat /tmp/at)"
st 10.0.0.5,10.0.0.6 ''; check_eq "全部暂缺：启动检查用 netns 里的地址" "$NSIP:8585" "$(used)"
check_lacks "全部暂缺：观察服务不报 socks-not-listening" socks-not-listening "$(S)"; check_eq "全部暂缺：采样用 netns 里的地址" "$NSIP:8585" "$(cat /tmp/at)"
finish
