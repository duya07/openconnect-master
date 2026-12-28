#!/bin/bash
# 代理支持哪些协议，说法和实际一致：gost v3 写 SOCKS5 / HTTP；v2、ocproxy、旧状态文件只写 SOCKS5。真 v3 与打桩的 v2 都走 sup_start_proxy
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; settings 'ACCOUNT=1' 'SOCKS_PORT=8585'; stub_systemctl
mkdir -p /opt/fake2 /opt/fake3
printf '#!/bin/bash\n[ "$1 $2" = "netns exec" ] && { shift 3; exec "$@"; }\n[ "$1" = -4 ] && echo "local $4"\nexit 0\n' > /opt/fake3/ip; chmod +x /opt/fake3/ip; cp /opt/fake3/ip /opt/fake2/ip
printf '#!/bin/bash\n[ "$1" = -V ] && { echo "gost 2.11.5 (go1.18.3 linux/amd64)"; exit; }\necho "$@" > /tmp/gost2.args; exec sleep 60\n' > /opt/fake2/gost; chmod +x /opt/fake2/gost
printf '#!/bin/bash\n[ "$1" = -V ] && { echo "gost v3.2.6 (go1.25.4 linux/amd64)"; exit; }\ncp "$2" /tmp/main.yaml; exec sleep 60\n' > /opt/fake3/gost; chmod +x /opt/fake3/gost
# shellcheck disable=SC2034  # ST、MENU、RES 经 ${!w} 使用
run() { # 目录 模式
  rm -f /run/oc_manager.state; pkill -x socat; sleep 0.3
  PATH=$1:$PATH lib "settings_defaults; CFG[MODE]=$2; CFG[SOCKS_PORT]=8585; if [ $2 = netns ]; then sup_start_proxy; else sup_write_state; fi" >/dev/null 2>&1
  touch /tmp/svc-active; echo "up 1" > /run/oc-master/phase
  ui 'settings_load; cmd_status' ''; ST=$UI_OUT; ui 'settings_load; show_status' ''; MENU=$UI_OUT; ui "settings_load; CFG[MODE]=$2; EG_KIND=none; start_result" ''; RES=$UI_OUT; }
run /opt/fake3 netns; require "v3：走到了写配置这一步" [ -s /tmp/main.yaml ]
check_has "v3：监听类型是 auto" "type: auto" "$(cat /tmp/main.yaml)"
for w in ST MENU RES; do check "v3 $w：写 SOCKS5 / HTTP" grep -qE 'SOCKS5 / HTTP:? 127\.0\.0\.1:8585' <<<"${!w}"; done
run /opt/fake2 netns; check_eq "v2：仍只开 SOCKS5" "-L=socks5://192.168.200.2:8585" "$(cat /tmp/gost2.args 2>/dev/null)"
for w in ST MENU RES; do check "v2 $w：只写 SOCKS5" grep -qE 'SOCKS5:? 127\.0\.0\.1:8585' <<<"${!w}"; check_lacks "v2 $w：不提 HTTP" "/ HTTP" "${!w}"; done
run /opt/fake3 ocproxy
for w in ST MENU RES; do check "ocproxy $w：只写 SOCKS5" grep -qE 'SOCKS5:? 127\.0\.0\.1:8585' <<<"${!w}"; check_lacks "ocproxy $w：不提 HTTP" "/ HTTP" "${!w}"; done
if is_zh; then T1=代理端口; T2=代理认证; else T1="Proxy port"; T2="Proxy authentication"; fi
L=$(lib 'settings_load; printf "%s\n" "${SET_TITLE[SOCKS_PORT]}" "${SET_TITLE[SOCKS_AUTH]}"'); check_eq "设置标题" "$T1
$T2" "$L"
finish
