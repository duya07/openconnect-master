#!/bin/bash
# B9：SOCKS 密码按用户填的原样生效（含 # % 等），并且不出现在任何进程的参数里
. "$(dirname "$0")/_lib.sh"
gw_up
raw() { cl "python3 /tests/e2e/socks_raw.py 8585 bob '$1' www.example.com 2>&1"; }
settled() { case "$(phase)" in up|failed:*) return 0 ;; *) return 1 ;; esac; }
first=1
for pw in 'plain9' 'p%23w' 'a#b%zz' 'q?r&s=t+@:,'; do
  cl_up
  cl "ocm config set SOCKS_USER bob && ocm config set SOCKS_PASS '$pw'" >/dev/null 2>&1 || error "密码 $pw 没通过设置校验"
  sup_start; wait_for 30 settled
  if [ $first = 1 ]; then require "对照：普通密码能用" wait_for 10 eval '[[ "$(raw plain9)" == 10.77.0.* ]]'; first=0; continue; fi
  check "密码 $pw：代理能启动" phase_is up
  check_has "密码 $pw：原样填写就能通过认证" "10.77.0." "$(raw "$pw")"
  check_has "密码 $pw：错误密码仍被拒" "认证被拒" "$(raw "x$pw")"
done

# 换一个好认的密码，记下整个 ocm start 与采样期间所有 curl / gost 的参数
cl_up; cl_conf WATCH=on SAMPLE_INTERVAL=5 SOCKS_USER=bob SOCKS_PASS=LEAKPW77 'EXTRA_PROBE_URL=http://www.example.com/x?k=LEAKURL9'
cl 'for c in curl gost; do r=$(command -v $c); mv $r /opt/$c.real; printf "#!/bin/bash\necho \"$c \$*\" >> /tmp/args.log\nexec -a $c /opt/$c.real \"\$@\"\n" > $r; chmod +x $r; done'
OUT=$(cl 'ocm start 2>&1')
require "start 成功" phase_is up
sleep 12; F=$(cl 'ocm log snapshot t' | tail -n1)
A=$(cl 'cat /tmp/args.log; ps -eo args')
require "记录到了探测用的 curl 参数" grep -q '^curl .*http_code' <<<"$A"
require "记录到了 gost 的参数" grep -q '^gost ' <<<"$A"
check_lacks "密码不在任何进程参数里" LEAKPW77 "$A"
check_lacks "密码不在快照里" LEAKPW77 "$(cl "cat $F")"
check_lacks "密码不在日志里" LEAKPW77 "$(cl 'cat /var/log/oc-master/*.log /var/log/oc-master/launch/*')"
check_lacks "密码不在终端输出里" LEAKPW77 "$OUT"
check_lacks "探测地址里的令牌不在任何进程参数里" LEAKURL9 "$A"
check_lacks "探测地址里的令牌不在快照、日志、终端输出里" LEAKURL9 "$OUT$(cl "cat $F /var/log/oc-master/*.log /var/log/oc-master/launch/*")"
check_has "附加地址的探针仍然成功" "xprobe=200" "$(cl 'cat /var/log/oc-master/samples.log')"
check_has "观察服务带密码的探针仍然成功" "socks=204" "$(cl 'cat /var/log/oc-master/samples.log')"
check_eq "运行目录里没有留下含密码的 gost 配置" "" "$(cl 'grep -l LEAKPW77 /run/oc-master/*.yaml 2>/dev/null')"
finish
