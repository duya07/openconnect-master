#!/bin/bash
# B6：网关只下发部分网段（没有默认路由）时也要能连上，内网经代理可达
. "$(dirname "$0")/_lib.sh"
gw_up 10.88.0.0/16; cl_up; sup_start
tun_routes() { cl 'ip -n ocm_vpn_space route show | grep "dev tun"'; }
got_route() { [[ "$(tun_routes)" == *10.88.0.0/16* ]]; }
require "openconnect 已连上并写入下发的网段" wait_for 30 got_route
require "确实没有经隧道的默认路由" [ -z "$(cl 'ip -n ocm_vpn_space route show default | grep "dev tun"')" ]
check "判定为已连上" wait_for 80 phase_is up
check "经代理能访问下发的网段" proxy_via_vpn 10.88.0.1
check_eq "没有反复重连" 0 "$(n_events ' SUP exit ')"
finish
