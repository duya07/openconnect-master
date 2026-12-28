#!/bin/bash
# B1：整机模式的保底任务（at，3 分钟后执行 ocm stop）不能留到下一次会话；真的触发时要能停掉 VPN 并恢复网络
. "$(dirname "$0")/_lib.sh"
REC=/run/oc-master/failsafe.job
start() { OUT=$(cl "ocm ${1:-start} 2>&1"); RC=$?; }
block() { gw "iptables -I INPUT -d $INET_IP -p tcp --dport 80 -j DROP"; }
unblock() { gw "iptables -D INPUT -d $INET_IP -p tcp --dport 80 -j DROP"; }
job() { cl "atq | awk '{print \$1}' | sort -n | tail -n1"; }   # 最新的一个
held() { # 起一个登录了但出不了公网的整机会话，保底任务留着
  start; require "$1：退出码 4" [ "$RC" = 4 ]; J=$(job); require "$1：有保底任务" [ -n "$J" ]; }
gone() { check_eq "$1：at 队列为空" "" "$(cl atq)"; }
# 让 systemctl 的某个动作失效；real_sctl 恢复
fake_sctl() { cl "printf '#!/bin/bash\n[[ \"\$*\" != \"$1 ocm.service\" ]] || exit $2\nexec bash /tests/lib/systemctl \"\$@\"\n' > /usr/local/bin/systemctl"; }
real_sctl() { cl 'install -m 755 /tests/lib/systemctl /usr/local/bin/systemctl'; }

gw_up; cl_up; cl_conf MODE=default; block
R0=$(cl 'ip -4 route show default'); D0=$(cl 'cat /etc/resolv.conf')
held "exit 4"
check_eq "任务号记在运行目录" "$J" "$(cl "cat $REC")"
check_eq "记录权限 600" 600 "$(cl "stat -c %a $REC")"
clq 'ocm stop'; gone "exit 4 → ocm stop"
check "exit 4 → ocm stop：记录已删" clq "[ ! -e $REC ]"

held "再次 exit 4"; unblock; start restart
check_eq "exit 4 → 出口恢复后 ocm restart：退出码 0" 0 "$RC"
gone "exit 4 → 出口恢复后 ocm restart"
clq 'ocm stop'

# 会话不是用 ocm stop 停的：旧任务由下一次启动撤掉
block; held "第三次 exit 4"; cl 'systemctl stop ocm.service'; unblock
require "旧任务还在" [ "$(job)" = "$J" ]
start; check_eq "会话自己结束后重新启动：退出码 0" 0 "$RC"
gone "会话自己结束后重新启动"
clq 'ocm stop'

fake_sctl start 1; start; real_sctl
check_eq "systemctl start 失败：退出码 1" 1 "$RC"
check_has "systemctl start 失败：走到了这一步" "systemctl start 失败" "$OUT"
gone "systemctl start 失败"

# 没停掉就不撤
block; held "第四次 exit 4"; fake_sctl stop 0; clq 'ocm stop'; real_sctl
require "服务确实还在运行" sup_alive
check_eq "ocm stop 没停掉：保底任务留着" "$J" "$(job)"
clq 'ocm stop'; gone "再停一次"

# 真的触发。不等 3 分钟：把任务文件名里的执行时间改到过去（内容不动），由 atd 执行
held "第五次 exit 4"
check_has "任务内容就是 ocm stop" "/opt/ocm/oc_master.sh stop" "$(cl "at -c $J")"
N0=$(n_events 'MARK ocm stop')
S=$(cl "cd /var/spool/cron/atjobs; f=\$(ls \$(printf 'a%05x' $J)*); sum=\$(sha256sum < \$f); n=\$(printf '%s%08x' \"\${f:0:6}\" \$((\$(date +%s)/60-1))); mv \$f \$n; [ \"\$sum\" = \"\$(sha256sum < \$n)\" ] && echo same")
check_eq "只改了执行时间，内容没变" same "$S"
check_eq "任务号没变" "$J" "$(job)"
cl atd
stopped() { ! sup_alive && [ -z "$(cl atq)" ]; }
check "保底任务触发后 VPN 停了" wait_for 60 stopped
job_done() { ! clq 'pgrep -f "[o]c_master.sh stop"'; }
check "保底任务跑完了" wait_for 30 job_done
check_eq "停止只来自这一次任务" $((N0+1)) "$(n_events 'MARK ocm stop')"
check_eq "触发后：没有 openconnect 残留" 0 "$(cl 'pgrep -cx openconnect')"
check_eq "触发后：默认路由恢复" "$R0" "$(cl 'ip -4 route show default')"
check_eq "触发后：DNS 恢复" "$D0" "$(cl 'cat /etc/resolv.conf')"
check_eq "触发后：SSH 保护规则清掉" 0 "$(cl 'ip rule | grep -c vps_return4')"
check "触发后：记录已删" clq "[ ! -e $REC ]"
finish
