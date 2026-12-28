#!/bin/bash
# B1：软重连节奏与出口检查方式（用假时钟走完整个故障过程，每 30 秒一次采样）
. /tests/unit/_lib.sh
O=/var/lib/oc-master/watch/outage
# sim <场景代码>：场景里用 bad N / ok N 表示连续 N 次异常/正常采样；每次软重连打印「K相对时刻」
sim() { lib "settings_defaults; NOW=\${T0:-1000000}; echo 'up 1' > /run/oc-master/phase
  tick() { NOW=\$((NOW+30)); }
  bad() { local i; for ((i=0;i<\$1;i++)); do if outage_step \$NOW DEGRADED DEGRADED \$NOW 'no-egress(public:000)'; then outage_kicked \$NOW; printf 'K%s ' \$((NOW-1000000)); fi; tick; done; }
  ok() { local i; for ((i=0;i<\$1;i++)); do outage_step \$NOW UP UP 0 ''; tick; done; }
  outage_load; $1"; }
rm -f "$O"
check_eq "一次故障：90 秒、再 5、15、30、60、60 分钟" "K90 K390 K1290 K3090 K6690 K10290 " "$(sim 'bad 350')"
check_eq "状态文件权限 600" 600 "$(stat -c %a "$O")"
rm -f "$O"; check_eq "观察服务重启后接着算" "K90 K390 | K1290 " "$(sim 'bad 20')| $(T0=1000600 sim 'bad 30')"
rm -f "$O"; check_eq "只正常 1 次不算恢复，继续原来的级别" "K90 K390 K1290 " "$(sim 'bad 15; ok 1; bad 30')"
rm -f "$O"; check_eq "恢复后 10 分钟内又坏：从原来的级别接着走" "K90 K390 K1290 " "$(sim 'bad 15; ok 5; bad 30')"
rm -f "$O"; check_eq "恢复超过 10 分钟再坏：从头开始" "K90 K390 K1410 K1710 " "$(sim 'bad 14; ok 30; bad 15')"
rm -f "$O"; check_eq "DEGRADED_WAIT 可调" "K30 K330 " "$(sim 'CFG[DEGRADED_WAIT]=30; bad 13')"
echo 'garbage $(touch /tmp/pwned) x' > "$O"; check_eq "状态文件损坏：当成新故障" "K90 " "$(sim 'bad 5')"
check "损坏内容不会被执行" [ ! -e /tmp/pwned ]
sim 'echo stopped 1 > /run/oc-master/phase; outage_step $NOW STOPPED STOPPED 0 ""'; check "停止后清掉状态" [ ! -e "$O" ]

kind() { lib "settings_defaults; CFG[EGRESS_CHECK]=$1; CFG[EXTRA_PROBE_URL]='$2'; egress_kind $3 $4"; }
U=http://lib.example.com/
check_eq "auto + 接管全部流量" public "$(kind auto '' netns 1)"
check_eq "auto + 接管全部流量 + 填了附加地址：仍看公网" public "$(kind auto $U netns 1)"
check_eq "auto + 部分网段" none "$(kind auto '' netns 0)"
check_eq "auto + 部分网段 + 填了附加地址" extra "$(kind auto $U netns 0)"
check_eq "auto + ocproxy" public "$(kind auto '' ocproxy 0)"
check_eq "extra + 填了" extra "$(kind extra $U netns 1)"
check_eq "extra + 没填 = 不检查" none "$(kind extra '' netns 1)"
check_eq "off" none "$(kind off $U netns 1)"
is_zh && check_has "extra 没填时设置里有提示" "等于不检查" "$(lib 'settings_defaults; CFG[EGRESS_CHECK]=extra; cfg_label EGRESS_CHECK')"

settings 'ACCOUNT=1' 'DEGRADED_WAIT=90'; touch /run/oc_manager.state
line() { echo "$1" > "$O"; echo 'up 1' > /run/oc-master/phase; lib 'settings_load; systemctl() { return 0; }; now_s() { echo 1000300; }; egress_line; echo "rc=$?"'; }
if is_zh; then
  check_eq "状态文案" "已登录，但出不了公网（已持续 5m00s，第 1 次重连，下次约 1m30s 后）
rc=0" "$(line '1000000 1 1000090 0 0 no-egress(public:000)')"
  check_eq "状态文案：附加探测地址" "已登录，但附加探测地址访问不了（已持续 5m00s，第 1 次重连，下次约 1m30s 后）
rc=0" "$(line '1000000 1 1000090 0 0 no-egress(extra:503)')"
fi
check_eq "其它原因的 DEGRADED 不用这句话" "rc=1" "$(line '1000000 1 1000090 0 0 tun-missing')"

# 经隧道的路由判据：网卡自己的直连网段不算
routes() { # 路由表内容
  printf '%s\n' "$1" > /tmp/routes; lib '_tun_any; echo $?'; }
printf '#!/bin/bash\ncase "$*" in *"addr show"*) echo "2: tun0    inet 10.77.0.60/32 scope global tun0" ;; *"route show"*) cat /tmp/routes ;; esac\n' > /usr/local/bin/ip; chmod +x /usr/local/bin/ip; hash -r
check_eq "下发了网段" 0 "$(routes $'default via 192.168.200.1 dev veth_ocm_ns\n10.77.0.0/24 dev tun0 scope link\n10.88.0.0/16 dev tun0 scope link')"
check_eq "只有直连网段不算" 1 "$(routes $'default via 192.168.200.1 dev veth_ocm_ns\n10.77.0.0/24 dev tun0 scope link')"
check_eq "下发的大网段包含自身地址也算" 0 "$(routes $'10.77.0.0/24 dev tun0 scope link\n10.0.0.0/8 dev tun0 scope link')"
check_eq "默认路由经隧道" 0 "$(routes 'default dev tun0 scope link')"
check_eq "没有经隧道的路由" 1 "$(routes 'default via 192.168.200.1 dev veth_ocm_ns')"
finish
