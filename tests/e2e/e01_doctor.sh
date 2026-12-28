#!/bin/bash
# E：真 VPN 下的 ocm doctor。出不了公网时说清卡在哪；只读；网络卡住时也在 30 秒内跑完；输出不含密码
. "$(dirname "$0")/_lib.sh"
doc() { OUT=$(cl 'ocm doctor 2>&1'); RC=$?; J=$(sed ':a;N;$!ba;s/\n   *//g' <<<"$OUT"); ALL+="$OUT"$'\n'; }
ALL=""; OK0="0 没有发现问题。"; last() { echo "$RC $(tail -n1 <<<"$OUT")"; }
prep() { cl 'mkdir -p /run/systemd/system'; }
rules() { gw "iptables -F INPUT; $1"; }
PUB="iptables -A INPUT -i vpns+ -d $INET_IP -p tcp --dport 80 -j DROP"; DIR='iptables -A INPUT -i vpns+ -d 1.1.1.1 -j DROP'; DNS='iptables -A INPUT -i vpns+ -p udp --dport 53 -j DROP; iptables -A INPUT -i vpns+ -p tcp --dport 53 -j DROP'
# 前后各拍一次再比：文件（含权限、修改时间、内容）、iptables、策略路由、进程；进程不含本脚本自己的子进程和常驻脚本里的 sleep
RO='snap() { find /etc /var/lib/oc-master /var/log/oc-master /run /usr/local/bin /root -xdev \( -type f -o -type d -o -type l \) -printf "%p %y %m %s %T@ %l\n" 2>/dev/null | sort > /tmp/$1.files
  find /etc /var/lib/oc-master /var/log/oc-master /run -xdev -type f -exec sha256sum {} + 2>/dev/null | sort -k2 > /tmp/$1.sum
  { iptables-save | grep -v "^#" | sed "s/\[[0-9:]*\]//"; ip rule; ip -6 rule; ip route show table all; ip addr | grep -v valid_lft; ip netns; } > /tmp/$1.net 2>&1
  ps -eo pid=,ppid=,args= > /tmp/$1.ps0; awk -v me=$$ "\$1!=me && \$2!=me && \$3!=\"sleep\"" /tmp/$1.ps0 > /tmp/$1.ps; rm /tmp/$1.ps0; }
snap a; ocm doctor > /tmp/doc.out 2>&1; sleep 0.5; snap b; for k in files sum net ps; do diff /tmp/a.$k /tmp/b.$k; done; [ -s /tmp/a.files ] && [ -s /tmp/a.ps ] && [ -s /tmp/a.net ] && echo 比完'

gw_up; gw 'ip addr add 1.1.1.1/32 dev lo'; cl_up; prep
# 还没启动过：什么都不留下，坏的 PID 文件也不动
cl 'rm -rf /run/oc-master /var/log/oc-master /var/lib/oc-master; echo 999999 > /run/oc_manager.pid; systemctl is-active x >/dev/null'   # 先让 systemctl 替身建好它自己的目录
check_eq "没启动过时：只读" "比完" "$(cl "$RO")"
check "没启动过时：不建目录" clq '! [ -e /run/oc-master ] && ! [ -e /var/log/oc-master ] && ! [ -e /var/lib/oc-master ]'
cl 'rm /run/oc_manager.pid'; doc; check_has "没启动过时：VPN 没有运行" "➖ VPN：没有运行" "$OUT"

cl_conf SOCKS_USER=bob SOCKS_PASS=pw-SOCKS KILL_SWITCH=proxy
printf 'bak|socks5|%s|80|bob|pw-FB\n' "$INET_IP" | docker exec -i "$CL" bash -c 'cat > /etc/oc-master/proxies.conf; chmod 600 /etc/oc-master/proxies.conf'
cl 'ocm start' >/dev/null 2>&1; require "能连上" phase_is up; require "对照：经 VPN 能上网" clq 'curl -s --max-time 8 -x socks5h://bob:pw-SOCKS@127.0.0.1:8585 http://www.example.com/ | grep -q ^10.77.0.'
doc; check_eq "运行中、全部正常" "$OK0" "$(last)"; check_has "能上公网" "✅ VPN：已连接，能访问公网" "$OUT"
check_has "回落代理：测到能连上" "✅ 回落代理：1 个里有 1 个能连上" "$OUT"
check_eq "运行中：只读" "比完" "$(cl "$RO")"

HINT="只用内网的话，把「出口检查」设为「只看附加探测地址」，地址填一个内网网站；或设为「不检查」。"
bad() { check_has "$1" "❌ $2" "$J"; check_eq "$1：退出码 1，只有这一个问题" "1 1 个问题，0 个提醒。" "$(last)"; }
rules "$PUB; $DIR"; doc; bad "能解析、连不上公网" "VPN 能解析域名，但连不上公网：可能只允许访问校内，或账号权限变了。"; check_has "能解析、连不上：怎么办" "→ $HINT" "$J"
rules "$PUB; $DIR; $DNS"; doc; bad "解析和直连都不通" "VPN 没有给公网出口。"; check_has "都不通：怎么办" "→ $HINT" "$J"
rules "$DNS"; doc; bad "能直连、不能解析" "VPN 能上网，但域名解析失败。"
# 刚拦过 DNS：代理里同名的查询可能还卡着，等两个测试地址都恢复再造下一个场景
both() { cl 'for h in www.gstatic.com cp.cloudflare.com; do [ "$(curl -s -o /dev/null -w "%{http_code}" --max-time 8 -x socks5h://bob:pw-SOCKS@127.0.0.1:8585 http://$h/generate_204)" = 204 ] || exit 1; done'; }
rules true; require "DNS 放开后代理恢复" wait_for 40 both
gw 'printf "www.gstatic.com\ncp.cloudflare.com\n" > /run/gw/hijack'; doc; bad "测试网页被换成登录页" "VPN 能连公网，但测试网页返回 200："; gw ': > /run/gw/hijack'
cl 'pkill -STOP -x gost'; doc; bad "VPN 本身通、代理不通" "VPN 本身能上网，但经代理访问失败。"; cl 'pkill -CONT -x gost'

# 出口检查的其它设置（doctor 读的是当前设置，不用重启）
set_() { cl "ocm config set $1 '$2'" >/dev/null 2>&1; }
rules "$PUB; $DIR"; set_ EGRESS_CHECK off; doc; check_has "不检查出口" "✅ VPN：已连接（按设置不检查公网）" "$OUT"; check_eq "不检查出口：没有问题" "$OK0" "$(last)"
set_ EGRESS_CHECK extra; set_ EXTRA_PROBE_URL 'http://10.88.0.1/a?token=pw-URL'; doc; check_has "只看附加地址、能访问" "✅ VPN：已连接，附加探测地址能访问" "$OUT"; check_eq "只看附加地址：没有问题" "$OK0" "$(last)"
set_ EXTRA_PROBE_URL 'http://10.88.0.1/broken'; doc; bad "附加地址访问不了" "VPN：已连接，但附加探测地址访问不了"; set_ EGRESS_CHECK auto; set_ EXTRA_PROBE_URL ''; rules true

# 转发放行：真 iptables
cl 'iptables -P FORWARD DROP'; doc; check_has "默认拦转发、规则都在" "✅ 转发放行：正常" "$OUT"
cl 'iptables -S FORWARD | grep ocm-netns | sed "s/^-A/-D/" | while read -r r; do eval "iptables $r"; done'; doc; check_has "默认拦转发、规则不见了" "❌ 转发放行：防火墙默认拦截转发，ocm 的放行规则不见了" "$J"; check_eq "规则不见了：退出码 1（隧道也会跟着断，不看问题个数）" 1 "$RC"
cl 'iptables -P FORWARD ACCEPT'

# 掉线重连中（顺便看重连时也不误报）
gw 'pkill -STOP -x ocserv; pkill -STOP ocserv; true'; kill_oc KILL; require "进入重连" wait_for 20 phase_is reconnecting
doc; check_has "正在重连" "⚠️  VPN：正在重连" "$OUT"; gw 'pkill -CONT ocserv; true'; require "恢复连接" wait_for 90 phase_is up

# 网络卡住：DNS、网关、公网、回落代理全部不应答
P=""; for i in 1 2 3 4 5 6; do P+="p$i|socks5|$INET_IP|$((2000+i))\n"; done; cl "printf '$P' > /etc/oc-master/proxies.conf"
rules "$PUB; $DIR; $DNS"; gw 'iptables -A INPUT -p udp --dport 53 -j DROP; iptables -A INPUT -p tcp --dport 2001:2006 -j DROP'
T0=$SECONDS; doc; T=$((SECONDS-T0)); check "VPN 在运行、网络卡住：30 秒内跑完（用了 ${T}s）" [ "$T" -le 30 ]
check_has "网络卡住：该报的都报了" "VPN 没有给公网出口。" "$J"; check_has "网络卡住：回落代理" "回落代理：一个都连不上" "$J"; check_has "网络卡住：网关" "❌ 网关：解析不到 gw.test" "$OUT"
rules true; cl 'ocm stop' >/dev/null 2>&1; gw 'iptables -A INPUT -p tcp --dport 443 -j DROP; iptables -A INPUT -p tcp --dport 2001:2006 -j DROP'
T0=$SECONDS; doc; T=$((SECONDS-T0)); check "网关不应答：30 秒内跑完（用了 ${T}s）" [ "$T" -le 30 ]; check_has "网关不应答" "❌ 网关：gw.test 连不上" "$OUT"; rules true
check_lacks "所有输出都不含密码" "pw-" "$ALL"; check_lacks "所有输出都不含 VPN 密码" 'secret' "$ALL"; check_lacks "不显示探测地址 ? 之后的内容" "token" "$ALL"

# 整机模式
cl_up; prep; cl_conf MODE=default; cl 'ocm start' >/dev/null 2>&1; require "整机模式能连上" phase_is up; doc; check_eq "整机模式：没有问题" "$OK0" "$(last)"
rules "$PUB; $DIR; $DNS"; doc; check_has "整机模式：都不通" "❌ VPN 没有给公网出口。" "$OUT"
finish
