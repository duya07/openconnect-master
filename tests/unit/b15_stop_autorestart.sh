#!/bin/bash
# supervisor 异常退出后，systemd 等 10 秒再拉起；这段时间（activating）或收尾时（deactivating）执行 ocm stop，也必须真的停掉服务
. /tests/unit/_lib.sh
PH=/run/oc-master/phase; rm -f /run/oc_manager.pid /run/oc_manager.state
# 照真 systemd 252 的表现：这两种状态下 is-active 打印状态名、返回 3
S='systemctl() { echo "$*" >> /tmp/calls; case " $* " in
    *" is-active "*) [[ " $* " == *" --quiet "* ]] || cat /tmp/st; [ "$(cat /tmp/st)" = active ]; return $(( $? * 3 )) ;;
    *" stop ocm.service "*) [ -e /tmp/stuck ] || echo inactive > /tmp/st ;; esac; return 0; }; cmd_stop'
run() { echo "$1" > /tmp/st; echo "up 1" > $PH; : > /tmp/calls; lib "$S" >/dev/null 2>&1; }
stops() { grep -c '^stop ocm.service' /tmp/calls; }
for st in active activating deactivating; do
  run $st; check_eq "服务是 $st：真的执行停止" 1 "$(stops)"; check_eq "服务是 $st：阶段写成 stopped" stopped "$(cut -d' ' -f1 $PH)"
done
run inactive; check_eq "服务本来就没运行：不多此一举" 0 "$(stops)"
touch /tmp/stuck; run activating; check_eq "没停掉、还会被拉起：不写 stopped" "up 1" "$(cat $PH)"
finish
