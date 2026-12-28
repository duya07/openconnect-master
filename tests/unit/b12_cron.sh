#!/bin/bash
# B12：crontab 拒绝表达式时，菜单不退出、说明原因、不谎报「已添加」
. /tests/unit/_lib.sh
BAD='99 99 * * *'
printf '%s true\n' "$BAD" | crontab - 2>/dev/null; require "crontab 确实拒绝 $BAD" [ $? -ne 0 ]
MENU='manage_cron; echo MENU-RETURNED'

ui "$MENU" '1\n0 8 * * 1-5\nx4\n'
require "合法表达式能加上并回到菜单" grep -q '^0 8 \* \* 1-5 .*start' <(crontab -l 2>/dev/null)
require "合法表达式后菜单正常返回" grep -q MENU-RETURNED <<<"$UI_OUT"
crontab -r

ui "$MENU" "1\n$BAD\nx4\n"
check_has "非法表达式后仍留在菜单，选 4 正常返回" MENU-RETURNED "$UI_OUT"
if is_zh; then
  check_lacks "不打印「已添加」" "已添加" "$UI_OUT"
  check_has "说明没有添加" "没有添加：crontab 不接受这个表达式" "$UI_OUT"
fi
check_eq "crontab 里没有多出任务" "" "$(crontab -l 2>/dev/null)"
check_has "显示 crontab 给的原因" "bad minute" "$UI_OUT"
finish
