#!/bin/bash
# 回落代理需要 gost v3：装的是 v2 时，ocm proxy test 和启动前检查都要说清楚；v3 时不说。假 v2 的 -V 和 -O 表现同真 v2.12.0
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; PF=/etc/oc-master/proxies.conf
if is_zh; then T="回落代理需要 gost v3，当前是 v2。"; W="回落代理需要 gost v3，当前是 v2；掉线期间代理会直接失败。"; BAD="gost 解析不了这个代理"
else T="Fallback proxies need gost v3; v2 is installed."; W="Fallback proxies need gost v3, but v2 is installed; the proxy will simply fail while the VPN is down."; BAD="gost cannot parse this proxy"; fi
gost -L socks5://127.0.0.1:9101 >/dev/null 2>&1 & sleep 1
echo 'up|socks5|127.0.0.1|9101' > $PF; chmod 600 $PF
require "上游在监听（走得到生成配置这一步）" [ -n "$(ss -Hlnt 'sport = :9101')" ]
OLD=$PATH; mkdir -p /opt/v2
cat > /opt/v2/gost <<'X'
#!/bin/bash
[ "$1" = -V ] && { echo "gost 2.12.0 (go1.22.5 linux/amd64)"; exit; }
for a in "$@"; do [ "$a" != -O ] || { echo "flag provided but not defined: -O" >&2; exit 2; }; done
exec sleep 60
X
chmod +x /opt/v2/gost
use() { if [ "$1" = v2 ]; then PATH=/opt/v2:$OLD; else PATH=$OLD; fi; hash -r; }
pre() { settings ACCOUNT=1 MODE=netns SOCKS_PORT=8585 "KILL_SWITCH=$1"
  ui 'ensure_pkg_openconnect() { :; }; ensure_pkg_iptables() { :; }; ensure_cmd_socat() { :; }; settings_load; start_preflight' ''; }

use v2
for a in '' ' up'; do
  O=$(bash "$OCM" proxy test$a 2>&1); rc=$?
  check_has "v2：proxy test$a 说需要 v3" "$T" "$O"; check_eq "v2：proxy test$a 返回失败" 1 "$rc"
  check_lacks "v2：proxy test$a 不说解析不了" "$BAD" "$O"; check_eq "v2：proxy test$a 只说一遍" 1 "$(grep -cF "$T" <<<"$O")"
done
ui 'settings_load; manage_proxies' '4\n \n0\n'; check_eq "v2：在菜单里测试不会退出菜单" 0 "$UI_RC"; check_has "v2：菜单里也说需要 v3" "$T" "$UI_OUT"
pre proxy; check_has "v2：启动前警告" "$W" "$UI_OUT"; check_eq "v2：不阻止启动" 0 "$UI_RC"
pre on; check_lacks "v2 但没用回落代理：不警告" "$W" "$UI_OUT"

use v3; require "对照：真 gost 是 v3" lib _gost_v3
for a in '' ' up'; do O=$(bash "$OCM" proxy test$a 2>&1); check_lacks "v3：proxy test$a 不说需要 v3" "$T" "$O"; check_lacks "v3：proxy test$a 能生成配置" "$BAD" "$O"; done
pre proxy; check_eq "v3：启动前检查通过" 0 "$UI_RC"; check_lacks "v3：启动前不警告" "$W" "$UI_OUT"
finish
