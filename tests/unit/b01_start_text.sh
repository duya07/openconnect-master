#!/bin/bash
# B1：能登录但出不了公网时，ocm start 说不说「后台会继续重试」要和设置一致（重连靠观察服务，且要开着自动重连）
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; stub_systemctl
start() { # 设置行...
  settings 'ACCOUNT=1' "$@"; rm -f /tmp/svc-active /run/oc_manager.*
  ui 'start_preflight() { :; }; install_units() { :; }; start_follow() { :; }; start_probe() { EG_KIND=public; EG_CODE=000; return 1; }; cmd_start 0' ''; }
if is_zh; then KEEP="后台会继续重试，间隔逐步拉长到 1 小时。"; NO="当前设置不会自动重连。"; HEAD="已登录 VPN，但访问不了公网。"
else KEEP="Retries continue in the background, with intervals growing to 1 hour."; NO="Auto-reconnect is off in the current settings."; HEAD="Logged in to the VPN, but the internet cannot be reached."; fi

start; require "走到了「登录了但出口不通」这一步" [ "$UI_RC" = 4 ]
check_has "默认设置：说会继续重试" "$KEEP" "$UI_OUT"
check_lacks "默认设置：不说不会重连" "$NO" "$UI_OUT"
for s in WATCH=off AUTO_RECONNECT=off; do
  start "$s"
  check_has "$s：说当前设置不会自动重连" "$NO" "$UI_OUT"
  check_lacks "$s：不承诺继续重试" "$KEEP" "$UI_OUT"
  check_eq "$s：退出码仍是 4" 4 "$UI_RC"
  check_has "$s：其余行不变" "$HEAD" "$UI_OUT"
  check_has "$s：其余行不变（下一步）" "ocm doctor" "$UI_OUT"
done
finish
