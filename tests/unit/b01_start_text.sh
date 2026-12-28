#!/bin/bash
# B1：能登录但出不了公网时，ocm start 说不说「后台会继续重试」要和实际一致（两个设置都开着，并且观察服务确实在运行）；
# 启动超时那句不说按什么策略重试
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'
# 只有观察服务的状态可变，由 /tmp/watch-on 决定；ocm.service 一律没在运行
printf '#!/bin/bash\n[[ " $* " == *" is-active "* ]] || exit 0\n[[ "$*" == *ocm-watch.service* && -e /tmp/watch-on ]]\n' > /usr/local/bin/systemctl; chmod +x /usr/local/bin/systemctl
FOLLOW=:; touch /tmp/watch-on
start() { # 设置行...
  settings 'ACCOUNT=1' "$@"; rm -f /run/oc_manager.*
  ui "start_follow() { $FOLLOW; };"' start_preflight() { :; }; install_units() { :; }; start_probe() { EG_KIND=public; EG_CODE=000; return 1; }; cmd_start 0' ''; }
if is_zh; then KEEP="后台会继续重试，间隔逐步拉长到 1 小时。"; NO="当前设置不会自动重连。"; DEAD="观察服务没有运行，不会自动重连。"; SLOW="90 秒内还没连上，后台还在尝试。查看："; POL="退避"; HEAD="已登录 VPN，但访问不了公网。"
else KEEP="Retries continue in the background, with intervals growing to 1 hour."; NO="Auto-reconnect is off in the current settings."; DEAD="The watch service is not running, so it will not reconnect automatically."; SLOW="Not connected within 90 seconds; still trying in the background. Check:"; POL="backoff"; HEAD="Logged in to the VPN, but the internet cannot be reached."; fi

start; require "走到了「登录了但出口不通」这一步" [ "$UI_RC" = 4 ]
check_has "默认设置：说会继续重试" "$KEEP" "$UI_OUT"
check_lacks "默认设置：不说不会重连" "$NO" "$UI_OUT"
check_lacks "默认设置：不说观察服务没运行" "$DEAD" "$UI_OUT"
for s in WATCH=off AUTO_RECONNECT=off; do
  start "$s"
  check_has "$s：说当前设置不会自动重连" "$NO" "$UI_OUT"
  check_lacks "$s：不承诺继续重试" "$KEEP" "$UI_OUT"
  check_eq "$s：退出码仍是 4" 4 "$UI_RC"
  check_has "$s：其余行不变" "$HEAD" "$UI_OUT"
  check_has "$s：其余行不变（下一步）" "ocm doctor" "$UI_OUT"
done
rm -f /tmp/watch-on; start
check_has "设置开着但观察服务没在运行：如实说明" "$DEAD" "$UI_OUT"
check_lacks "设置开着但观察服务没在运行：不承诺继续重试" "$KEEP" "$UI_OUT"
check_eq "设置开着但观察服务没在运行：退出码仍是 4" 4 "$UI_RC"
start WATCH=off
check_has "设置关着、服务也没在运行：说的是设置" "$NO" "$UI_OUT"
check_lacks "设置关着、服务也没在运行：不说观察服务" "$DEAD" "$UI_OUT"

FOLLOW='return 2'; start
check_eq "启动超时：退出码 1" 1 "$UI_RC"
check_has "启动超时：说后台还在尝试" "$SLOW" "$UI_OUT"
check_lacks "启动超时：不说按什么策略重试" "$POL" "$UI_OUT"
finish
