#!/bin/bash
# B：回落代理接通、VPN 出不了公网时，观察服务、启动自测、体检都不说能上网；VPN 恢复后都说通。密码、地址、网址不进进程参数
. "$(dirname "$0")/_lib.sh"
gw_up; gw 'ip addr add 1.1.1.1/32 dev lo'; fb_proxy 1080; cl_up; cl_lib; cl 'mkdir -p /run/systemd/system'
cl 'for c in curl ip; do r=$(command -v $c); mv $r /opt/$c.real; printf "#!/bin/bash\nprintf \"%%s\\\\n\" \"%s \$*\" >> /tmp/args.log\nexec /opt/%s.real \"\$@\"\n" $c $c > $r; chmod +x $r; done'
cl_conf KILL_SWITCH=proxy SOCKS_USER=bob 'SOCKS_PASS=LEAKPW%#z'; proxies "bak|socks5|$GW_IP2|1080"
sup_start; require "能连上" wait_for 30 phase_is up; sleep 2
f() { cl "bash /tests/e2e/fb_ctl.sh $1" 2>/dev/null | tail -n1; }
require "对照：没有回落时能上网" [ "$(f probe)" = "0 204" ]
no_public; f on >/dev/null; require "对照：经对外端口测到的是回落代理，是通的" [ "$(f host)" = "0 204" ]
check_eq "从 netns 测：不通" "1 000" "$(f probe)"; check_eq "观察服务：不通" "0 no-egress(public:000)" "$(f sample)"; check_eq "启动自测：不通" 1 "$(f start)"
check_has "体检：说清 VPN 出不了公网" "❌ VPN 能解析域名，但连不上公网：" "$(cl 'ocm doctor 2>&1')"
gw 'iptables -F INPUT'
check_eq "VPN 恢复、回落还接着：从 netns 测是通的" "0 204" "$(f probe)"; check_eq "观察服务：正常" "1 " "$(f sample)"; check_eq "启动自测：通" 0 "$(f start)"
A=$(cl 'cat /tmp/args.log'); require "记到了 netns 里的 curl" grep -q 'netns exec .*curl -K -' <<<"$A"
A=$(grep curl <<<"$A"); for k in LEAKPW 192.168.200.2 generate_204; do check_lacks "进程参数里没有 $k" "$k" "$A"; done
check "断线保护没有拦探测" clq 'n=$(ip netns exec ocm_vpn_space iptables -L OUTPUT -vxn | awk "/REJECT/{print \$1}"); bash /tests/e2e/fb_ctl.sh probe; [ "$n" = "$(ip netns exec ocm_vpn_space iptables -L OUTPUT -vxn | awk "/REJECT/{print \$1}")" ]'
finish
