#!/bin/bash
# B1：状态页（ocm status 与主菜单状态区）只在 VPN 在线、观察服务在运行时才说「已登录，但出不了公网」；
# 只接管部分网段的 VPN 说明没有检查公网出口
. /tests/unit/_lib.sh
W=/var/lib/oc-master/watch
accounts 'A|u|p|a.example.com|'; fake_session 1 8585
# 各服务是否在运行由 /tmp/on/<服务名> 决定
printf '#!/bin/bash\nq=0; for a in "$@"; do case "$a" in --quiet) q=1 ;; is-active) act=1 ;; *.service) u=$a ;; esac; done\n[ "${act:-0}" = 1 ] || exit 0\nif [ -e "/tmp/on/$u" ]; then r=active; else r=inactive; fi\n[ $q = 1 ] || echo $r\n[ $r = active ]\n' > /usr/local/bin/systemctl
mkdir -p /tmp/on; touch /tmp/on/ocm.service
scene() { # 阶段 观察服务on|off 观察服务的判定行
  echo "$1 1" > /run/oc-master/phase; rm -f /tmp/on/ocm-watch.service; [ "$2" = off ] || touch /tmp/on/ocm-watch.service
  echo "$3" > "$W/current"; ui 'settings_load; cmd_status' ''; ST=$UI_OUT; ui 'settings_load; show_status' ''; MENU=$UI_OUT; }
if is_zh; then SAY="已登录，但出不了公网"; D1="诊断判定  : "; D2="诊断: "; else SAY="Logged in, but the internet cannot be reached"; D1="Diag verdict"; D2="Diagnosis"; fi

settings 'ACCOUNT=1'; T=$(($(date +%s)-300)); echo "$T 1 $((T+90)) 0 0 no-egress(public:000)" > "$W/outage"
scene up on "DEGRADED $T x"
check_has "在线、出口不通：ocm status 说明" "$SAY" "$ST"
check_has "在线、出口不通：主菜单说明" "$SAY" "$MENU"
if is_zh; then P1="查原因：ocm doctor"; P2="查原因：菜单 12"; else P1="find out why: ocm doctor"; P2="find out why: menu 12"; fi
check_has "在线、出口不通：ocm status 指向体检" "$P1" "$ST"; check_has "在线、出口不通：主菜单指向体检" "$P2" "$MENU"
scene reconnecting on "DOWN $T x"
check_lacks "软重连中（openconnect 已退出）：ocm status 不说已登录" "$SAY" "$ST"
check_lacks "软重连中：主菜单不说已登录" "$SAY" "$MENU"
check "软重连中：ocm status 改为显示诊断判定" grep -q "$D1.*DOWN" <<<"$ST"
check "软重连中：主菜单改为显示诊断" grep -q "$D2.*DOWN" <<<"$MENU"
scene up off "DEGRADED $T x"
check_lacks "观察服务已停、留有旧故障记录：ocm status 不说" "$SAY" "$ST"
check_lacks "观察服务已停：主菜单不说" "$SAY" "$MENU"
check "观察服务已停：ocm status 改为显示诊断判定" grep -q "$D1.*DEGRADED" <<<"$ST"

# 只接管部分网段、又没有附加地址可看：两个状态页都说明没检查公网出口
if is_zh; then K1="此 VPN 只接管部分网段"; K2="不检查公网出口。"; else K1="This VPN only takes some networks;"; K2="the internet egress is not checked."; fi
note_n() { grep -cE "$K1|$K2" <<<"$1"; }
width() { python3 -c 'import sys,unicodedata as u; print(max([sum(2 if u.east_asian_width(c) in "WF" else 1 for c in l.rstrip("\n")) for l in sys.stdin] or [0]))'; }
rm -f "$W/outage"; settings 'ACCOUNT=1'
scene up on "UP $T ts=x chk=none mem=1MB"
require "对照：ocm status 有这句" [ "$(note_n "$ST")" -ge 1 ]
check_has "部分网段：主菜单也说明" "$K1" "$MENU"
check_has "部分网段：主菜单说明完整" "$K2" "$MENU"
M=$(grep -E "$K1|$K2" <<<"$MENU" | width)
check "部分网段：44 列放得下（最宽 $M 列）" [ "$M" -gt 0 -a "$M" -le 44 ]
scene up on "UP $T ts=x chk=public mem=1MB"; check_eq "检查公网时：主菜单不显示" 0 "$(note_n "$MENU")"
scene up on "DEGRADED $T ts=x chk=none mem=1MB"; check_eq "状态不是 UP：主菜单不显示" 0 "$(note_n "$MENU")"
settings 'ACCOUNT=1' 'EGRESS_CHECK=off'
scene up on "UP $T ts=x chk=none mem=1MB"; check_eq "自己设成不检查：主菜单不显示" 0 "$(note_n "$MENU")"
finish
