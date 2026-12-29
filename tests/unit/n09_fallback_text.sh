#!/bin/bash
# B：三种状态（出不了公网、普通掉线、确认期）下，ocm status、主菜单、体检各说一句，不同时出现互相矛盾的说法；新文案不超过 44 列
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; settings ACCOUNT=1 SOCKS_PORT=8585 KILL_SWITCH=proxy; fake_session 1 8585
printf 'MODE=netns\nACCOUNT_INDEX=0\nVPN_PROTOCOL=anyconnect\nSOCKS_PORT=8585\nFORWARDER=socat\nKILL_SWITCH=proxy\nLISTEN_ADDR=127.0.0.1\n' > /run/oc_manager.state
FB=$(lib 'echo "$FB_STATE_FILE"'); BAD=$(lib 'echo "$EGRESS_BAD"'); W=/var/lib/oc-master/watch; echo "ts st=UP eg=203.0.113.77 x" > "$(lib 'echo "$SAMPLES"')"; EGIP=203.0.113.77; T=$(($(date +%s)-300))
if is_zh; then
  E1="出不了公网，正在走回落代理："; E2="甲（已持续 5m"; C1="VPN 已恢复，确认稳定后切回；"; C2="现在仍走回落代理：甲"; USING="使用中「甲」"; LOGGED="已登录，但"; NONE="一个都连不上，会继续试"; STANDBY="待命"; WHY1="查原因：ocm doctor"; WHY2="查原因：菜单 12"; DN="现在走回落代理：甲"; DOK="VPN：已恢复，确认稳定后切回"
else
  E1="No internet; on fallback proxy:"; E2="甲 (for 5m"; C1="VPN is back, checking stability;"; C2="still on fallback proxy: 甲"; USING="using [甲]"; LOGGED="Logged in, but"; NONE="none reachable, retrying"; STANDBY="standby"; WHY1="find out why: ocm doctor"; WHY2="find out why: menu 12"; DN="Now on fallback proxy: 甲"; DOK="VPN: recovered, switching back once"
fi
width() { python3 -c 'import sys,unicodedata as u; print(max([sum(2 if u.east_asian_width(c) in "WF" else 1 for c in l.rstrip("\n")) for l in sys.stdin] or [0]))'; }
scene() { # 阶段 原因 [confirm]
  echo "$1 $T" > /run/oc-master/phase; echo "DEGRADED $T x" > "$W/current"; echo "$T 1 $((T+900)) 0 0 no-egress(public:000)" > "$W/outage"
  rm -f "$FB"; [ -z "$2" ] || { printf '%s 192.0.2.9:1080 甲\n%s\n' "$T" "$2"; [ -z "${3:-}" ] || echo "$3"; } > "$FB"
  ui 'settings_load; cmd_status' ''; ST=$UI_OUT; ui 'settings_load; show_status' ''; MENU=$UI_OUT
  DOC=$(lib 'settings_load; read_state; DOC_RUN=1; _doc_fb_note'); }

scene up ""; require "对照：没有回落时照旧说已登录但出不了公网" grep -q "$LOGGED" <<<"$ST"; check_has "没有回落：ocm status 说待命" "$STANDBY" "$ST"; check_eq "没有回落：体检不提回落代理" "" "$DOC"
rm -f "$BAD"; scene reconnecting ""; for w in ST MENU; do check_has "没有回落 $w：照旧显示最近的出口" "$EGIP" "${!w}"; check_lacks "没有回落 $w：不说代理全断" "$NONE" "${!w}"; done
scene up egress
for w in ST MENU; do
  check_lacks "出不了公网 $w：不显示旧的出口" "$EGIP" "${!w}"
  check_has "出不了公网 $w：说明" "$E1" "${!w}"; check_has "出不了公网 $w：代理名和时长" "$E2" "${!w}"
  check_lacks "出不了公网 $w：不再说使用中" "$USING" "${!w}"; check_lacks "出不了公网 $w：不再说已登录但" "$LOGGED" "${!w}"; check_lacks "出不了公网 $w：不说待命" "$STANDBY" "${!w}"; check_lacks "出不了公网 $w：不说已恢复" "$C1" "${!w}"
  check "出不了公网 $w：不超过 44 列" [ "$(grep -F -A1 "$E1" <<<"${!w}" | width)" -le 44 ]
done
check_has "出不了公网：ocm status 指向体检" "$WHY1" "$ST"; check_has "出不了公网：主菜单指向体检" "$WHY2" "$MENU"; check_has "出不了公网：体检加一行" "$DN" "$DOC"
scene reconnecting down
for w in ST MENU; do
  check_lacks "普通掉线 $w：不显示旧的出口" "$EGIP" "${!w}"
  check_has "普通掉线 $w：沿用原来的说法" "$USING" "${!w}"; check_lacks "普通掉线 $w：不说出不了公网" "$E1" "${!w}"; check_lacks "普通掉线 $w：不说已登录但" "$LOGGED" "${!w}"; check_lacks "普通掉线 $w：不说已恢复" "$C1" "${!w}"
done
scene up egress confirm
for w in ST MENU; do
  check_lacks "确认期 $w：不显示旧的出口" "$EGIP" "${!w}"
  check_has "确认期 $w：说明" "$C1" "${!w}"; check_has "确认期 $w：还走哪个代理" "$C2" "${!w}"
  check_lacks "确认期 $w：不说出不了公网" "$E1" "${!w}"; check_lacks "确认期 $w：不说使用中" "$USING" "${!w}"; check_lacks "确认期 $w：不说已登录但" "$LOGGED" "${!w}"; check_lacks "确认期 $w：不叫人查原因" "$WHY1" "${!w}"
  check "确认期 $w：不超过 44 列" [ "$(grep -F -A1 "$C1" <<<"${!w}" | width)" -le 44 ]
done
# 确认期的体检：VPN 本身测得通，说已恢复，不说能上网了事
D=$(lib 'settings_load; read_state; DOC_RUN=1; DOC_INTRA=x; _tun_default() { return 0; }; vpn_probe() { EG_CODE=204; EG_MS=1; return 0; }; _doc_vpn; _doc_fb_note')
check_has "确认期：体检说已恢复" "$DOK" "$D"; check_has "确认期：体检说现在走谁" "$DN" "$D"
# 出不了公网、代理一个都连不上
echo "1 x" > "$BAD"; scene up ""; check_has "代理全断：ocm status 说会继续试" "$NONE" "$ST"; check_has "代理全断：主菜单也说会继续试" "$NONE" "$MENU"; check "代理全断：主菜单这行不超过 44 列" [ "$(grep -F "$NONE" <<<"$MENU" | width)" -le 44 ]; check_lacks "代理全断：不说待命" "$STANDBY" "$ST"; check_has "代理全断：照旧说出不了公网" "$LOGGED" "$ST"
sed -i 's/^KILL_SWITCH=.*/KILL_SWITCH=on/' /run/oc_manager.state; scene up ""; for w in ST MENU; do check_lacks "断线保护是「开」，留有 egress-bad $w：不提回落代理" "$NONE" "${!w}"; done
finish
