#!/bin/bash
# B：VPN 掉线、回落代理也全断时，请求必须失败，不能走本机出口（靠断线保护的防火墙规则拦住）；代理恢复后又接上
. "$(dirname "$0")/_lib.sh"; . "$(dirname "$0")/_fallback.sh"
gw_up; gw 'ip addr add 1.1.1.1/32 dev lo'; fb_proxy 1080; cl_up; cl_conf KILL_SWITCH=proxy BACKOFF=5; proxies "甲|socks5|$GW_IP2|1080"
sup_start; require "能连上" wait_for 30 phase_is up; ask_start; T0=$(now)
require "对照：正常时走 VPN" proxy_via_vpn; require "对照：不经代理就是本机地址（泄漏能看出来）" [ "$(cl 'curl -s --max-time 5 http://ip.test/')" = "$CL_IP" ]

drop_vpn; require "掉线 → 接通" wait_for 30 fb_why_is down; require "走回落代理" wait_for 5 via_fb
fb_proxy_off 1080; require "代理也断了 → 停用" wait_for 40 fb_none; T1=$(now); sleep 25; T2=$(now)
require "这段时间 VPN 一直没连上" bash -c '[ "$1" != up ]' _ "$(phase)"
leg "VPN 掉线且代理全断" $((T1+4)) "$T2" FAIL

fb_proxy 1080; check "代理恢复 → 又接上" wait_for 40 fb_why_is down; check "又走回落代理" wait_for 8 via_fb
leg "全程（含掉线、停用、又接上的途中）" "$T0" "$(now)" VPN FB FAIL
finish
