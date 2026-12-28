#!/bin/bash
# E：ocm doctor。先造一个全部正常的环境，每个场景只弄坏一处，断言只多出对应的那一条；隧道内的判断用真 VPN 测（e2e e01_doctor）
. /tests/unit/_lib.sh
B=/opt/stub; F=/tmp/f; PX=/etc/oc-master/proxies.conf; mkdir -p $B
cat > $B/ip <<'S'
#!/bin/bash
case "$*" in
  "-4 route show default") cat /tmp/f/route ;;
  "-n "*" -4 route show default") echo "default dev tun0" ;;
  "-4 route get "*) grep -qx "$4" /tmp/f/addrs && echo "local $4 dev lo"; exit 0 ;;
esac
S
cat > $B/systemctl <<'S'
#!/bin/bash
q=0; for a in "$@"; do case "$a" in --quiet) q=1 ;; is-active) act=1 ;; *.service) u=$a ;; esac; done
[ "${act:-0}" = 1 ] || { echo "$*" >> /tmp/systemctl.log; exit 0; }
[ -e "/tmp/f/on/$u" ]
S
printf '#!/bin/bash\n[ ! -e /tmp/f/df ] || { echo H; echo "x 1 1 $(cat /tmp/f/df) 1 /"; exit; }\nexec /usr/bin/df "$@"\n' > $B/df
printf '#!/bin/bash\ncat /tmp/f/gost\n' > $B/gost
printf '#!/bin/bash\ncat /tmp/f/fwd\n' > $B/iptables
chmod +x $B/*; hash -r; export PATH=$B:$PATH
V=$(lib 'echo "$VERSION"'); VERF=$(lib 'echo "$WATCH_VER_FILE"')
socat TCP4-LISTEN:9443,bind=127.0.0.1,fork,reuseaddr EXEC:true >/dev/null 2>&1 &
cp /etc/hosts /tmp/hosts; { cat /tmp/hosts; echo "127.0.0.1 gw.local"; } > /etc/hosts
base() { # 全部正常、VPN 没在运行
  rm -rf $F; mkdir -p $F/on /run/systemd/system /etc/systemd/system "$(dirname "$VERF")"; touch $F/on/ocm-watch.service
  echo "default via 192.0.2.1 dev eth0" > $F/route; printf '127.0.0.1\n10.9.9.9\n8.8.8.8\n' > $F/addrs; echo "gost v3.2.6 (go1.25.4 linux/amd64)" > $F/gost; echo "-P FORWARD ACCEPT" > $F/fwd
  : > /etc/systemd/system/ocm.service; : > /etc/systemd/system/ocm-watch.service; echo "$V" > "$VERF"; ln -sfn $OCM /usr/local/bin/ocm
  echo "nameserver 192.0.2.53" > /etc/resolv.conf; rm -f $PX /run/oc-master/phase /run/oc-master/run.conf /run/oc_manager.*
  accounts 'A|u|pw-ACC|gw.local:9443|'; settings ACCOUNT=1 SOCKS_PORT=8585; }
doc() { OUT=$($OCM doctor 2>&1); RC=$?; if is_zh; then J=$(sed ':a;N;$!ba;s/\n   *//g' <<<"$OUT"); else J=$(sed ':a;N;$!ba;s/\n   */ /g' <<<"$OUT"); fi; echo "$OUT" >> /tmp/all; }
# 超过 44 列的行。要整行复制的命令和路径、原有设置校验的说明不算
wide() { grep -vE '^ +(→ )?(ln -sfn|chmod|/)|Password must not contain|MTU' /tmp/all | python3 -c 'import sys,unicodedata as u
print("\n".join(sorted({l for l in sys.stdin.read().split("\n") if sum(0 if c=="\ufe0f" else 2 if u.east_asian_width(c) in "WF" else 1 for c in l)>44})))'; }
one() { # 说明 E|W 中文 英文 [中文怎么办 英文怎么办]：只有这一条，内容和退出码都对
  local t=$3 h=${5:-} rc=0 ic="⚠️  "; is_zh || { t=$4; h=${6:-}; }; [ "$2" = W ] || { rc=1; ic="❌ "; }
  doc; check_has "$1" "$ic$t" "$J"; [ -z "$h" ] || check_has "$1：怎么办" "→ $h" "$J"
  check_eq "$1：只有这一条，退出码 $rc" "1 $rc" "$(grep -cE '^(❌|⚠️)' <<<"$OUT") $RC"; }
total() { if is_zh; then echo "$1 个问题，$2 个提醒。"; else echo "Problems: $1, warnings: $2."; fi; }

base; doc
if is_zh; then OKL="没有发现问题。"; else OKL="No problems found."; fi
grep -E '❌|⚠️' <<<"$OUT" | while IFS= read -r l; do note "$l"; done
require "对照：全部正常时没有问题" [ "$RC $(tail -n1 <<<"$OUT")" = "0 $OKL" ]
check_eq "全部正常：没有 ❌ ⚠️" 0 "$(grep -cE '❌|⚠️' <<<"$OUT")"
if is_zh; then check_eq "顺序：先 VPN，再按表" "VPN systemd 依赖 账户 设置 默认路由 网关 DNS 端口 监听地址 ocm 观察服务 磁盘 " "$(sed -n 's/^\(✅\|➖\) \([^： ]*\).*/\2/p' <<<"$OUT" | tr '\n' ' ')"; fi

base; rm -rf /run/systemd/system; one "不是 systemd 系统" E "systemd：这台机器没在用，VPN 启动不了" "systemd: not in use here, the VPN cannot start"
base; rm /etc/systemd/system/*.service; one "单元还没装" W "systemd：服务单元还没装" "systemd: the units are not installed yet" "第一次启动时会自动装" "installed automatically on first start"
base; settings ACCOUNT=1 MODE=ocproxy; mkdir -p /tmp/away; P=$(command -v ocproxy || true); [ -z "$P" ] || mv "$P" /tmp/away/; one "缺依赖" W "依赖：缺少 ocproxy" "Dependencies: missing ocproxy" "启动时会自动安装" "installed automatically on start"; [ -z "$P" ] || mv /tmp/away/ocproxy "$P"
base; P=$(command -v curl); mv "$P" /tmp/away/; one "缺 curl" W "依赖：缺少 curl，检查不了出口" "Dependencies: curl is missing, the internet check cannot run"; mv /tmp/away/curl "$P"
base; echo "gost 2.11.5 (go1.18.3 linux/amd64)" > $F/gost; one "gost 是 v2" W "依赖：gost 是 v2，不支持 HTTP 代理，" "Dependencies: gost is v2: no HTTP proxy," "删掉旧的 gost，下次启动会装 v3：$B/gost" "remove the old gost, the next start installs v3: $B/gost"
settings ACCOUNT=1 KILL_SWITCH=proxy; echo "bak|socks5|127.0.0.1|9443" > $PX; chmod 600 $PX; one "gost 是 v2 且要用回落代理" W "回落代理需要 gost v3，当前是 v2；掉线期间代理会直接失败。" "Fallback proxies need gost v3, but v2 is installed; the proxy will simply fail while the VPN is down."
base; accounts '# 注释'; one "没有账户" E "账户：还没有账户" "Accounts: none yet" "在主菜单 6「管理 VPN 账户」里添加" "add one in main menu 6"
base; accounts 'A|u|pw-ACC|gw.local:9443|' '# x' '' 'B|u|pw-B' 'C|u|pw-C|h||zz'; one "账户行格式不对：只报行号" E "账户：第 4, 5 行格式不对" "Accounts: bad format in line 4, 5"
base; chmod 644 $ACC; one "账户文件权限" W "账户：文件权限是 644，应该是 600" "Accounts: file mode 644, should be 600" "chmod 600 $ACC" "chmod 600 $ACC"
base; settings ACCOUNT=1 MTU=abc; one "设置值不合法" E "设置：" "Settings: bad value for" "MTU 应为 auto 或 576-9000"
base; settings ACCOUNT=1 SOCKS_PORT=99999; one "端口值不合法：不再说可用" E "设置：" "Settings: bad value for" "端口应为 1-65535"; check_lacks "端口值不合法：没有端口那一项" "99999" "$OUT"
base; chmod 640 $SET; one "设置文件权限" W "设置：文件权限是 640，应该是 600" "Settings: file mode 640, should be 600"
base; : > $F/route; one "没有默认路由" E "默认路由：没有，这台机器上不了网" "Default route: none, this machine has no network"
base; accounts 'A|u|pw-ACC|nope.invalid|'; one "网关解析不到" E "网关：解析不到 nope.invalid" "Gateway: cannot resolve nope.invalid"
base; accounts 'A|u|pw-ACC|gw.local:9444|'; one "网关连不上" E "网关：gw.local 连不上" "Gateway: cannot connect to gw.local"
base; printf 'nameserver 127.0.0.53\nnameserver ::1\n' > /etc/resolv.conf; one "只有回环 DNS" W "DNS：本机只有回环地址，没有可用的上游，Netns 里会用 8.8.8.8" "DNS: only loopback servers and no usable upstream; the netns will use 8.8.8.8"
mkdir -p /run/systemd/resolve; echo "nameserver 192.0.2.53" > /run/systemd/resolve/resolv.conf; doc; check_eq "回环 DNS 但有上游：不提醒" "0 $OKL" "$RC $(tail -n1 <<<"$OUT")" ; rm -rf /run/systemd/resolve
base; socat TCP4-LISTEN:8585,bind=127.0.0.1,fork,reuseaddr EXEC:true >/dev/null 2>&1 & O=$!; sleep 0.5; one "端口被占用" E "端口：8585 被别的程序占用（socat）" "Port: 8585 is taken by another program (socat)" "关掉它，或在设置里换「代理端口」" "stop it, or change [Proxy port] in Settings"; pkill -P $O; kill $O; sleep 0.3
base; settings ACCOUNT=1 SOCKS_PORT=8585 LISTEN=127.0.0.1,10.1.2.3; one "监听地址不在本机" W "监听地址：10.1.2.3还没出现在本机，出现后自动补上。" "Listen address: 10.1.2.3 is not on this host yet; it is added once it appears."
base; settings ACCOUNT=1 SOCKS_PORT=8585 LISTEN=8.8.8.8; one "公网地址没密码" W "监听地址：8.8.8.8 是公网地址且没有设置密码，任何人都能使用这个代理。" "Listen address: 8.8.8.8 is public and has no password, anyone can use it."
settings ACCOUNT=1 SOCKS_PORT=8585 LISTEN=8.8.8.8 SOCKS_USER=bob SOCKS_PASS=pw-SOCKS; doc; check_eq "公网地址有密码：不提醒" "0 $OKL" "$RC $(tail -n1 <<<"$OUT")"
base; settings ACCOUNT=1 SOCKS_PORT=8585 LISTEN=0.0.0.0; one "全部网卡没密码" W "监听地址：对全部网卡开放且没有密码，任何人都能使用这个代理。" "Listen address: open on all interfaces without a password, anyone can use it."
base; settings ACCOUNT=1 KILL_SWITCH=proxy; one "回落代理列表为空" E "回落代理：列表是空的" "Fallback proxy: the list is empty" "添加：ocm proxy add" "add one: ocm proxy add"
printf 'bad\nbak|socks5|127.0.0.1|9443|bob|pw-FB\n' > $PX; chmod 600 $PX; one "回落代理有错行" W "回落代理：第 1 行格式不对，会被跳过" "Fallback proxy: bad format in line 1, skipped"
if is_zh; then check_has "回落代理：连得上的个数" "✅ 回落代理：1 个里有 1 个能连上" "$OUT"; fi
echo 'bak|socks5|bob:pw-FB@127.0.0.1|9444|bob|pw-FB' > $PX; echo 'bak|socks5://bob:pw-FB@127.0.0.1:9444' > $PX; one "回落代理都连不上" W "回落代理：一个都连不上" "Fallback proxy: none is reachable"
base; rm /usr/local/bin/ocm; one "ocm 命令不存在" W "ocm 命令：不存在" "ocm command: missing" "打开一次菜单就会创建：$OCM" "open the menu once to create it: $OCM"
base; ln -sfn /nope /usr/local/bin/ocm; one "ocm 命令失效" W "ocm 命令：链接失效，原来的文件不在了" "ocm command: broken link, target is gone"
base; echo x > /opt/other; ln -sfn /opt/other /usr/local/bin/ocm; one "ocm 命令指向别的文件" W "ocm 命令：指向别的文件 /opt/other" "ocm command: points to another file /opt/other"
base; rm $F/on/ocm-watch.service; one "观察服务没在运行" W "观察服务：设为开，但没在运行" "Watcher: enabled, but not running" "启动它：ocm install-service" "start it: ocm install-service"
base; echo 8.1.0 > "$VERF"; one "观察服务是旧版本" W "观察服务：还是旧版本（8.1.0）" "Watcher: still an old version (8.1.0)"
base; echo 19 > $F/df; one "磁盘只剩 19 MB" E "磁盘：日志所在分区只剩 19 MB" "Disk: only 19 MB left for the logs"
echo 20 > $F/df; one "磁盘只剩 20 MB" W "磁盘：日志所在分区只剩 20 MB" "Disk: only 20 MB left for the logs"; echo 200 > $F/df; doc; check_eq "磁盘 200 MB：不提醒" 0 "$(grep -cE '❌|⚠️' <<<"$OUT")"
base; echo "failed:auth 1" > /run/oc-master/phase; touch /run/oc-master/run.conf; one "上次因认证失败停止" W "上次停止：账号或密码被拒" "Last stop: username or password rejected"
echo "failed:proxy 1" > /run/oc-master/phase; one "上次人工启动失败" W "上次停止：启动失败（代理启动失败）" "Last stop: start failed (the proxy did not start)"
rm /run/oc-master/run.conf; one "上次开机自动连接失败" W "上次停止：开机自动连接失败（代理启动失败）" "Last stop: auto-connect at boot failed (the proxy did not start)"

# 正在运行。经代理的检查关掉，只看其它项
up() { base; settings ACCOUNT=1 SOCKS_PORT=8585 EGRESS_CHECK=off; touch $F/on/ocm.service; echo "up 1" > /run/oc-master/phase; st 127.0.0.1 127.0.0.1; }
st() { printf 'MODE=netns\nACCOUNT_INDEX=0\nVPN_PROTOCOL=anyconnect\nSOCKS_PORT=8585\nFORWARDER=socat\nLISTEN_ADDR=%s\nLISTEN_UP=%s\n' "$1" "$2" > /run/oc_manager.state; }
up; doc; check_eq "对照：运行中、没有问题" "0 $OKL" "$RC $(tail -n1 <<<"$OUT")"
if is_zh; then T1="VPN：已连接（按设置不检查公网）"; else T1="VPN: connected (internet check is off)"; fi; check_has "不检查出口时" "✅ $T1" "$OUT"
up; echo "reconnecting 1" > /run/oc-master/phase; one "正在重连" W "VPN：正在重连" "VPN: reconnecting" "看进展：ocm log tail" "watch it: ocm log tail"
up; VH=$(lib 'echo "$VETH_HOST"')
R1="-A FORWARD -i $VH -m comment --comment ocm-netns -j ACCEPT"; R2="-A FORWARD -o $VH -m comment --comment ocm-netns -j ACCEPT"
printf '%s\n' "-P FORWARD DROP" "$R1" > $F/fwd; one "防火墙拦转发、放行规则缺一条" E "转发放行：防火墙默认拦截转发，ocm 的放行规则不见了" "Forwarding: the firewall drops forwarded traffic and the ocm rules are gone" "重新加上：ocm restart" "add them again: ocm restart"
printf '%s\n' "-P FORWARD DROP" "$R1" "$R2" > $F/fwd; doc; check_eq "防火墙拦转发、规则都在：正常" "0 $OKL" "$RC $(tail -n1 <<<"$OUT")"
up; st 127.0.0.1,10.9.9.9 127.0.0.1; one "地址在本机但没监听上" W "监听地址：10.9.9.9 还没监听上" "Listen address: 10.9.9.9 is not listening yet"
socat TCP4-LISTEN:8585,fork,reuseaddr EXEC:true >/dev/null 2>&1 & O=$!; sleep 0.5; one "地址在本机但端口被占" E "监听地址：10.9.9.9 的端口 8585被别的程序占用（socat）。" "Listen address: port 8585 on 10.9.9.9 is taken by another program (socat)."; kill $O; sleep 0.3

# 运行中的「端口」项：一个地址都没监听上时不说正由 ocm 使用，照常检查有没有被占
if is_zh; then P_USE="✅ 端口：8585 正由 ocm 使用"; P_FREE="✅ 端口：8585 可用"; P_BUSY="❌ 端口：8585 被别的程序占用（socat）"; else P_USE="✅ Port: 8585 is in use by ocm"; P_FREE="✅ Port: 8585 is free"; P_BUSY="❌ Port: 8585 is taken by another program (socat)"; fi
up; doc; check_has "端口对照：正常监听" "$P_USE" "$J"
sed -i '/^LISTEN_UP=/d' /run/oc_manager.state; doc; check_has "端口对照：旧状态文件没有 LISTEN_UP" "$P_USE" "$J"
sed -i 's/^MODE=.*/MODE=ocproxy/; /^FORWARDER=/d' /run/oc_manager.state; doc; check_has "端口对照：ocproxy 模式" "$P_USE" "$J"
up; st 10.1.2.3,10.1.2.4 ""; doc; check_has "地址全部暂缺、端口空闲：说可用" "$P_FREE" "$J"; check_lacks "地址全部暂缺、端口空闲：不说正由 ocm 使用" "$P_USE" "$J"
check_eq "地址全部暂缺、端口空闲：只有两个地址的提醒" "0 $(total 0 2)" "$RC $(tail -n1 <<<"$OUT")"
socat TCP4-LISTEN:8585,fork,reuseaddr EXEC:true >/dev/null 2>&1 & O=$!; sleep 0.5; doc; check_has "地址全部暂缺、端口被占：说被谁占了" "$P_BUSY" "$J"; check_lacks "地址全部暂缺、端口被占：不说正由 ocm 使用" "$P_USE" "$J"
check_eq "地址全部暂缺、端口被占：1 个问题" "1 $(total 1 2)" "$RC $(tail -n1 <<<"$OUT")"; kill $O; sleep 0.3

# 敏感内容、参数、root、菜单
base; accounts 'A|u|pw-ACC|usr:pw-HOST@gw.local:9443|' 'B|u|pw-B'; settings ACCOUNT=1 SOCKS_PORT=8585 KILL_SWITCH=proxy SOCKS_USER=bob 'SOCKS_PASS=pw-/SOCKS' 'EXTRA_PROBE_URL=http://x.test/a?token=pw-URL' 'OC_EXTRA=--token-secret=pw-OC'; printf 'pw-LINE\nbak|socks5|127.0.0.1|9444|bob|pw-FB\n' > $PX
doc; check "对照：这份输出里有问题也有提醒" grep -qxF "$(total 2 2)" <<<"$OUT"; check_lacks "输出不含任何密码或口令" "pw-" "$OUT"; check_lacks "不显示探测地址 ? 之后的内容" "token" "$OUT"
base; O=$(setpriv --reuid 65534 --clear-groups $OCM doctor 2>&1); RC=$?
if is_zh; then T1="体检需要 root：sudo ocm doctor"; T2="用法：ocm doctor"; else T1="The checkup needs root: sudo ocm doctor"; T2="Usage: ocm doctor"; fi
check_eq "没用 root：一行说明，返回 1" "1 $T1" "$RC $O"; O=$($OCM doctor x 2>&1); check_eq "多余的参数返回 2" 2 $?; check_has "多余的参数：说明用法" "$T2" "$O"
check "ocm -h 里有 doctor" grep -q '^  doctor ' <<<"$($OCM -h)"
base; : > $F/route; ui 'main_menu' '12\n\n'; check_has "主菜单 12 是体检" "$(total 1 0)" "$UI_OUT"; check_eq "有问题时菜单不退出" 0 "$UI_RC"
check_eq "没有启停任何服务" "" "$(cat /tmp/systemctl.log 2>/dev/null)"
require "对照：各场景的输出都收集到了" [ "$(wc -l < /tmp/all)" -gt 400 ]; check_eq "所有场景 44 列放得下" "" "$(wide)"
finish
