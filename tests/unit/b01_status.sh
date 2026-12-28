#!/bin/bash
# B1：状态页（ocm status 与主菜单状态区）只在 VPN 在线、观察服务在运行时才说「已登录，但出不了公网」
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
scene reconnecting on "DOWN $T x"
check_lacks "软重连中（openconnect 已退出）：ocm status 不说已登录" "$SAY" "$ST"
check_lacks "软重连中：主菜单不说已登录" "$SAY" "$MENU"
check "软重连中：ocm status 改为显示诊断判定" grep -q "$D1.*DOWN" <<<"$ST"
check "软重连中：主菜单改为显示诊断" grep -q "$D2.*DOWN" <<<"$MENU"
scene up off "DEGRADED $T x"
check_lacks "观察服务已停、留有旧故障记录：ocm status 不说" "$SAY" "$ST"
check_lacks "观察服务已停：主菜单不说" "$SAY" "$MENU"
check "观察服务已停：ocm status 改为显示诊断判定" grep -q "$D1.*DEGRADED" <<<"$ST"
finish
