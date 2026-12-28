# shellcheck shell=bash
# 断言库（unit 在容器里用，e2e 在宿主上用）。三种结果分开，避免把"测试写错"当成"复现了 bug"：
#   PASS   行为符合预期
#   FAIL   前置条件都满足，但产品行为不符合预期（退出码 1）
#   ERROR  前置条件不满足 / 测试自己出错，不能说明产品有没有问题（退出码 2）
T_NAME="${T_NAME:-$(basename "$0" .sh)}"
T_FAIL=0; T_DONE=0

_t_line() { printf '%-5s %s | %s\n' "$1" "$T_NAME" "$2"; }
note()  { printf '      %s\n' "$*"; }
pass()  { _t_line PASS "$1"; }
fail()  { _t_line FAIL "$1"; shift; local l; for l in "$@"; do note "$l"; done; T_FAIL=1; return 0; }
error() { _t_line ERROR "$1"; shift; local l; for l in "$@"; do note "$l"; done; T_DONE=1; exit 2; }

# check <说明> <命令...>：命令成功 = PASS，否则 FAIL
check() { local d="$1"; shift; if "$@"; then pass "$d"; else fail "$d"; fi; }
# require <说明> <命令...>：前置条件，不成立就 ERROR 并结束本用例
require() { local d="$1"; shift; "$@" || error "前置条件不成立：$d"; }
check_eq() { # 说明 期望 实际
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1" "期望：$2" "实际：$3"; fi; }
check_has() { # 说明 子串 文本
  case "$3" in *"$2"*) pass "$1" ;; *) fail "$1" "应包含：$2" "末尾输出：$(printf '%s' "$3" | tail -n 3 | tr '\n' '~' | cut -c1-300)" ;; esac; }
check_lacks() { # 说明 子串 文本
  case "$3" in *"$2"*) fail "$1" "不应包含：$2" "命中行：$(printf '%s\n' "$3" | grep -F -m1 -- "$2" | cut -c1-240)" ;; *) pass "$1" ;; esac; }
finish() { T_DONE=1; exit "$T_FAIL"; }
_t_on_exit() { local rc=$?; [ "$T_DONE" = 1 ] || { _t_line ERROR "测试脚本没有跑到结尾（rc=$rc）"; exit 2; }; }
trap _t_on_exit EXIT
