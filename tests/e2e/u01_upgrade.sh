#!/bin/bash
# 升级配套：换上新脚本后 ocm install-service / start 会重启旧版观察服务，但不动 VPN 连接；旧设置保留
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up
VER=$(cl "sed -n 's/^VERSION=\"\(.*\)\"/\1/p' /src/oc_master.sh")
require "读得到版本号" [ -n "$VER" ]
# 先跑一个"旧版"：版本号不同，设置文件里没有新增的项
cl "sed -i 's/^VERSION=.*/VERSION=\"8.0.0\"/' /opt/ocm/oc_master.sh"
cl_conf WATCH=on 'BACKOFF=7 8 9' SESSION_RESTART=110m
cl 'ocm start' >/dev/null 2>&1; require "旧版已连上" phase_is up
pid() { cl "cat /run/ocmtest-svc/$1.pid"; }
W0=$(pid ocm-watch.service); M0=$(pid ocm.service); O0=$(cl 'cat /run/oc_manager.pid')
require "观察服务在运行" [ -n "$W0" ]; sleep 2
cl 'install -m 755 /src/oc_master.sh /opt/ocm/new && mv /opt/ocm/new /opt/ocm/oc_master.sh && ocm install-service' >/dev/null
W1=$(pid ocm-watch.service); check "版本不同：观察服务已重启" [ "$W0" != "$W1" ]
check_eq "版本不同：VPN 服务没动" "$M0" "$(pid ocm.service)"
check_eq "版本不同：VPN 连接没断" "$O0" "$(cl 'cat /run/oc_manager.pid')"
ver_is() { [ "$(cl 'cat /run/oc-master/watch.version 2>/dev/null')" = "$VER" ]; }
check "记下新版本号" wait_for 10 ver_is
clq 'ocm install-service'; check_eq "版本相同：不重启" "$W1" "$(pid ocm-watch.service)"
cl 'rm /run/oc-master/watch.version; ocm install-service' >/dev/null
check "没有版本文件视为旧版：重启" [ "$W1" != "$(pid ocm-watch.service)" ]
clq 'ocm config set MTU 1300'
check_eq "旧设置逐项保留" "7 8 9|110m|on|1300" "$(cl 'for k in BACKOFF SESSION_RESTART KILL_SWITCH MTU; do ocm config get $k; done | paste -sd"|"')"
check_eq "新设置项用默认值" auto "$(cl 'ocm config get EGRESS_CHECK')"
finish
