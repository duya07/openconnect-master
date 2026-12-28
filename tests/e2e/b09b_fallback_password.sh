#!/bin/bash
# B9：断线期间走备用代理时，带特殊字符的 SOCKS 密码同样按原样生效；上游代理的密码也原样生效，且不进任何 gost 的参数
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up
UPW="LEAKUP%4#:@'\\x"   # 上游（带认证的真 gost）的密码
docker exec -i "$GW" bash -c 'cat > /tmp/up.yaml' <<X
services:
- name: up
  addr: ":1080"
  handler:
    type: socks5
    auth:
      username: alice
      password: '${UPW//\'/\'\'}'
  listener:
    type: tcp
X
gw "gost -C /tmp/up.yaml >/dev/null 2>&1 & sleep 1; kill -0 \$!" || error "网关上的备用代理起不来"
cl 'r=$(command -v gost); mv $r /opt/gost.real; printf "#!/bin/bash\necho \"gost \$*\" >> /tmp/args.log\nexec -a gost /opt/gost.real \"\$@\"\n" > $r; chmod +x $r'
cl_conf KILL_SWITCH=proxy SOCKS_USER=bob 'SOCKS_PASS=a#b%zz' BACKOFF=60
printf 'bak|socks5|%s|1080|alice|%s\n' "$INET_IP" "$UPW" | docker exec -i "$CL" bash -c 'cat > /etc/oc-master/proxies.conf; chmod 600 /etc/oc-master/proxies.conf'
raw() { cl "python3 /tests/e2e/socks_raw.py 8585 bob '$1' www.example.com 2>&1"; }
sup_start; check "能连上" wait_for 30 phase_is up
gw 'pkill -STOP -x ocserv; pkill -STOP ocserv; true'; kill_oc KILL
fb_on() { [ "$(n_events ' SUP fallback on ')" -ge 1 ]; }
check "掉线后接通备用代理" wait_for 30 fb_on
OUT=$(raw 'a#b%zz')
check "原样密码能通过认证并经备用代理出去（来访地址 $OUT）" [ "${OUT#"$SUBNET3".}" != "$OUT" ]
check_has "错误密码仍被拒" "认证被拒" "$(raw 'x')"
A=$(cl 'cat /tmp/args.log; ps -eo args')
require "记录到了生成备用代理配置的 gost 参数" grep -q '^gost .*-F' <<<"$A"
check_lacks "密码不在进程参数里" 'a#b%zz' "$A"
check_lacks "上游代理的密码不在任何进程参数里" LEAKUP "$A"
check_eq "运行目录里没有留下含上游密码的配置" "" "$(cl 'grep -rl LEAKUP /run/oc-master 2>/dev/null')"
finish
