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
# 同一段时间里改账户和设置：服务马上会带着旧序号、旧设置起来，所以照"正在运行"处理
printf '#!/bin/bash\n[ "$1" = is-active ] || exit 0\n[[ " $* " == *" --quiet "* ]] || echo activating\nexit 3\n' > /usr/local/bin/systemctl; chmod +x /usr/local/bin/systemctl
if is_zh; then R="重启后生效"; else R="after a restart"; fi
accounts 'A|u1|p1|a.example.com|' 'B|u2|p2|b.example.com|'; settings ACCOUNT=2
S=$(sha256sum "$ACC"); ui manage_accounts '4\n1\nx0\n'; check_eq "等着被拉起：删除账户被拒" "$S" "$(sha256sum "$ACC")"
ui 'account_set_default 1' ''; check_has "等着被拉起：改默认账户提示重启" "$R" "$UI_OUT"
ui 'account_edit 1' 'N\n\n\n\n\n\n'; check_has "等着被拉起：修改账户提示重启" "$R" "$UI_OUT"
check_has "等着被拉起：改设置提示重启" "$R" "$(bash "$OCM" config set MTU 1300 2>&1)"
finish
