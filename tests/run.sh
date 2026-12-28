#!/bin/bash
# 用法：tests/run.sh [unit|e2e|all] [用例名前缀...]
#   unit  纯函数与菜单（断网的一次性容器）+ 中英逐行对应检查
#   e2e   Docker 里真 ocserv 网关 + openconnect + gost（断网的内部网络）
#   例：tests/run.sh e2e c01 p03
# 环境变量：
#   OCM_ZH / OCM_EN      被测脚本（默认仓库里的两份）。验证"修复后会通过"时可指向打过补丁的副本
#   OCMTEST_BASE         镜像基底（默认 debian:12-slim；也可 debian:13-slim ubuntu:22.04 ubuntu:24.04）
#   OCMTEST_JOBS         e2e 并行数（默认 4）
#   OCMTEST_VERBOSE=1    通过的用例也打印完整输出
# 退出码：0 全部通过；1 有用例失败（产品行为不符）；2 缺依赖 / 用法错误 / 测试自身出错
# 绝不在宿主机上执行 oc_master.sh；只创建并清理名字以 ocmtest- 开头的容器和网络（镜像 ocmtest-env 保留作缓存）。
set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; ROOT="$(dirname "$HERE")"
export OCM_ZH="${OCM_ZH:-$ROOT/oc_master.sh}" OCM_EN="${OCM_EN:-$ROOT/oc_master_en.sh}"
BASE="${OCMTEST_BASE:-debian:12-slim}"; JOBS="${OCMTEST_JOBS:-4}"
export RUN="ocmtest-$$-$RANDOM" TESTS="$HERE"
OUT=""; NET=""

die() { echo "错误：$*" >&2; exit 2; }
usage() { sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

cleanup() {
  local ids
  # 只认本次运行的前缀（ocmtest-<pid>-<随机数>-）
  ids=$(docker ps -aq --filter "name=^/${RUN}-" 2>/dev/null)
  # shellcheck disable=SC2086
  [ -z "$ids" ] || docker rm -f $ids >/dev/null 2>&1
  [ -z "$NET" ] || docker network rm "$NET" >/dev/null 2>&1
  [ -z "$OUT" ] || rm -rf "$OUT"
}

SUITE="${1:-all}"; [ $# -gt 0 ] && shift
case "$SUITE" in unit|e2e|all) ;; -h|--help) usage; exit 0 ;; *) usage >&2; exit 2 ;; esac
FILTER=("$@")

# --- 依赖：缺什么说什么，不跳过 ---
missing=()
command -v docker >/dev/null 2>&1 || missing+=("docker 命令（两套测试都在容器里跑）")
for f in "$OCM_ZH" "$OCM_EN"; do [ -r "$f" ] || missing+=("被测脚本 $f"); done
[ "$SUITE" = unit ] || [ -c /dev/net/tun ] || missing+=("/dev/net/tun（e2e 要建隧道；可试 modprobe tun）")
if command -v docker >/dev/null 2>&1; then docker info >/dev/null 2>&1 || missing+=("可用的 docker 守护进程（docker info 失败：没启动或没有权限）"); fi
if [ ${#missing[@]} -gt 0 ]; then
  echo "缺少依赖，测试没有运行：" >&2; printf '  - %s\n' "${missing[@]}" >&2; exit 2
fi
[[ "$JOBS" =~ ^[1-9][0-9]*$ ]] || die "OCMTEST_JOBS 应为正整数：$JOBS"

trap cleanup EXIT
trap 'exit 130' INT TERM
OUT=$(mktemp -d "${TMPDIR:-/tmp}/ocmtest.XXXXXX") || die "无法创建临时目录"

# 镜像标签带 Dockerfile 的摘要：Dockerfile 变了自动重建
IMAGE="ocmtest-env:$(printf '%s' "$BASE" | tr -c 'A-Za-z0-9.' - )-$(sha256sum "$HERE/docker/Dockerfile" | cut -c1-12)"; export IMAGE
if ! docker image inspect "$IMAGE" >/dev/null 2>&1; then
  echo "构建测试镜像 $IMAGE（基底 $BASE，首次需要联网）..."
  docker build -q -t "$IMAGE" --build-arg "BASE=$BASE" "$HERE/docker" >"$OUT/build.log" 2>&1 \
    || { tail -n 30 "$OUT/build.log" >&2; die "测试镜像构建失败，测试没有运行"; }
fi

picked() { # 用例名是否被选中
  [ ${#FILTER[@]} -gt 0 ] || return 0
  local f; for f in "${FILTER[@]}"; do [[ "$1" == "$f"* ]] && return 0; done; return 1
}

N_PASS=0; N_FAIL=0; N_ERR=0; SUMMARY=()
record() { # 名称 退出码 输出文件
  local st
  case "$2" in 0) st=PASS; N_PASS=$((N_PASS+1)) ;; 1) st=FAIL; N_FAIL=$((N_FAIL+1)) ;; *) st=ERROR; N_ERR=$((N_ERR+1)) ;; esac
  SUMMARY+=("$(printf '%-5s %s' "$st" "$1")")
  if [ "$st" = PASS ] && [ "${OCMTEST_VERBOSE:-0}" != 1 ]; then echo "PASS  $1"; else echo "=== $st $1"; cat "$3"; fi
}

run_unit() {
  # /small：只有 4 KB 的 tmpfs，用来造"磁盘写满"
  local t n lang src rc
  for t in "$HERE"/unit/[a-z]*.sh; do
    n=$(basename "$t" .sh); picked "$n" || continue
    for lang in zh en; do
      if [ $lang = zh ]; then src=$OCM_ZH; else src=$OCM_EN; fi
      docker run --rm --name "$RUN-unit-$n-$lang" --network none --tmpfs /small:size=4k -e "T_NAME=unit/${n}[$lang]" -e "OCM_LANG=$lang" \
        -v "$HERE":/tests:ro -v "$src":/src/oc_master.sh:ro "$IMAGE" timeout 120 bash "/tests/unit/$n.sh" >"$OUT/u" 2>&1 </dev/null; rc=$?
      record "unit/${n}[$lang]" $rc "$OUT/u"
    done
  done
  if picked parity; then
    docker run --rm --name "$RUN-parity" --network none -v "$HERE":/tests:ro -v "$OCM_ZH":/src/zh.sh:ro -v "$OCM_EN":/src/en.sh:ro \
      "$IMAGE" python3 /tests/parity/parity.py /src/zh.sh /src/en.sh >"$OUT/u" 2>&1; rc=$?
    record unit/parity $rc "$OUT/u"
  fi
}

run_e2e() {
  local t n i=0 sub names=()
  # 内部网络（--internal）：容器出不了外网，结果只取决于测试自己起的网关。地址用文档保留网段
  for sub in 198.51.100 203.0.113 192.0.2; do
    if docker network create --internal --subnet "$sub.0/24" "$RUN-net" >/dev/null 2>"$OUT/net"; then NET="$RUN-net"; export NET SUBNET3="$sub"; break; fi
  done
  [ -n "$NET" ] || die "建不了测试网络：$(cat "$OUT/net")"
  for t in "$HERE"/e2e/[a-z][0-9]*.sh; do
    n=$(basename "$t" .sh); picked "$n" || continue
    names+=("$n"); i=$((i+1))
    while [ "$(jobs -rp | wc -l)" -ge "$JOBS" ]; do wait -n 2>/dev/null; done
    ( SLOT=$i T_NAME="e2e/$n" bash "$t" >"$OUT/$n.out" 2>&1 </dev/null; echo $? >"$OUT/$n.rc" ) &
  done
  wait
  for n in "${names[@]}"; do record "e2e/$n" "$(cat "$OUT/$n.rc" 2>/dev/null || echo 2)" "$OUT/$n.out"; done
}

[ "$SUITE" = e2e ] || run_unit
[ "$SUITE" = unit ] || run_e2e
[ ${#SUMMARY[@]} -gt 0 ] || die "没有匹配的用例：${FILTER[*]}"

echo; echo "---- 汇总（基底 $BASE）----"; printf '%s\n' "${SUMMARY[@]}"
echo "通过 $N_PASS  失败 $N_FAIL  出错 $N_ERR"
[ $N_ERR -eq 0 ] || exit 2
[ $N_FAIL -eq 0 ] || exit 1
