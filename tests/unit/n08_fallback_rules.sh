#!/bin/bash
# B：什么时候算「看公网」；状态文件的格式；设置一改观察服务下一次采样就用新的。接通、保持、切回用真 VPN 测（e2e n08、n09）
. /tests/unit/_lib.sh
pub() { lib "settings_defaults; LIVE[EGRESS_CHECK]=$1; FB_DEF=$2; CFG[EXTRA_PROBE_URL]='${3:-}'; _fb_public && echo 看 || echo 不看"; }
check_eq "自动 + 默认路由经隧道" 看 "$(pub auto 1)"; check_eq "自动 + 只接管部分网段：登录即切回" 不看 "$(pub auto 0)"; check_eq "自动 + 部分网段 + 填了附加地址" 不看 "$(pub auto 0 http://x.test/)"
check_eq "只看附加地址" 不看 "$(pub extra 1 http://x.test/)"; check_eq "不检查" 不看 "$(pub off 1)"
F=$(lib 'echo "$FB_STATE_FILE"'); W() { lib "FB_SINCE=100; FB_ADDR=192.0.2.9:1080; FB_NAME='备用 一'; FB_WHY=$1; FB_OK=$2; fb_state_write"; cat "$F"; }
check_eq "状态文件：第一行格式不变，第二行是原因" $'100 192.0.2.9:1080 备用 一\ndown' "$(W down 0)"; check_eq "状态文件：确认期多一行" $'100 192.0.2.9:1080 备用 一\negress\nconfirm' "$(W egress 1)"; check_eq "状态文件权限 600" 600 "$(stat -c %a "$F")"

# 设置保存后，观察服务下一次采样就用新的出口检查方式
settings ACCOUNT=1 EGRESS_CHECK=auto; echo "up 1" > /run/oc-master/phase; : > /tmp/seen
lib 'settings_load; now_s() { echo 1000000; }; sleep() { :; }; svc_active() { return 1; }; snapshot() { :; }; disk_guard() { :; }
  sample() { TICK=$((TICK+1)); echo "${CFG[EGRESS_CHECK]}" >> /tmp/seen; [ $TICK != 2 ] || ( CFG[EGRESS_CHECK]=off; settings_save ); [ $TICK -lt 4 ] || { builtin kill -TERM $$; exit; }
    S_E=1000000; CAND=UP; REASON=""; ST_MODE=netns; S_OCPID=-; S_OCAGE=-; S_SESS=-; ST_HAVE=1; LINE=x; S_EG=-; S_GWTCP=5ms; S_GWIP=1.2.3.4; S_TUNIP=-; S_NAT=1; S_FWD=1; S_VETH=1; S_SOCKS=204; S_SOCKSMS=1; S_TPING=-; S_RX=-; S_TX=-; S_TUN=tun0; S_TUNST=UP; S_GWPING=-; }
  src=$(declare -f _watch_loop | sed "s/left=.*end - .*/left=0;/"); eval "$src"; _watch_loop' >/dev/null 2>&1
check_eq "改了出口检查，下一次采样就生效" "auto auto off off" "$(tr '\n' ' ' < /tmp/seen | sed 's/ $//')"
finish
