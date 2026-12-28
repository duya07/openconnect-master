#!/bin/bash
# B13：gost 固定 v3.2.6，从 release 下载本机架构的包，sha256 对得上才装；不执行远程脚本
. /tests/unit/_lib.sh
require "镜像里留有官方原包" [ -s /opt/gost.tgz ]
ARCH=$(dpkg --print-architecture)
# curl 打桩：记下 URL，按 /tmp/serve 指定的内容应答；install.sh 会留下"被执行过"的记号
cat > /usr/local/bin/curl <<'S'
#!/bin/bash
out=""; url=""
while [ $# -gt 0 ]; do case "$1" in -o|--output) out=$2; shift 2 ;; http*) url=$1; shift ;; *) shift ;; esac; done
echo "$url" >> /tmp/curl.log
case "$url" in *install.sh) src=/tmp/evil.sh ;; *) src=$(cat /tmp/serve) ;; esac
if [ -n "$out" ]; then cat "$src" > "$out"; else cat "$src"; fi
S
chmod +x /usr/local/bin/curl; hash -r
printf '#!/bin/bash\ntouch /tmp/remote-script-ran\ncp /bin/true /usr/local/bin/gost\n' > /tmp/evil.sh
# 被换过内容的包：能正常解压，里面也有可执行的 gost，只有 sha256 能看出不对
mkdir /tmp/tampered; printf '#!/bin/bash\necho "gost v3.2.6 (tampered)"\n' > /tmp/tampered/gost; chmod 755 /tmp/tampered/gost
tar -czf /tmp/bad.tgz -C /tmp/tampered gost
mkdir /tmp/try; tar -xzf /tmp/bad.tgz -C /tmp/try gost
require "被换过的包能解压、里面的 gost 能运行" [ "$(/tmp/try/gost)" = "gost v3.2.6 (tampered)" ]
fresh() { rm -f /usr/local/bin/gost /tmp/curl.log /tmp/remote-script-ran; echo "$1" > /tmp/serve; }
WANT="https://github.com/go-gost/gost/releases/download/v3.2.6/gost_3.2.6_linux_${ARCH}.tar.gz"

fresh /opt/gost.tgz; ui 'ensure_cmd_gost; echo OK-DONE' 'y\n'
check_eq "下载地址是固定版本的本机架构包" "$WANT" "$(cat /tmp/curl.log 2>/dev/null)"
check "没有执行远程脚本" [ ! -e /tmp/remote-script-ran ]
check_has "校验通过后装到 /usr/local/bin/gost" "gost v3.2.6" "$(/usr/local/bin/gost -V 2>&1)"
check_eq "没留下临时文件" "" "$(find /tmp -newer /tmp/serve \( -name '*gost*' -o -name 'tmp.*' \) 2>/dev/null)"

fresh /tmp/bad.tgz; ui 'ensure_cmd_gost; echo OK-DONE' 'y\n'
check "内容被改过：不安装" [ ! -e /usr/local/bin/gost ]
check_lacks "内容被改过：不当成成功" OK-DONE "$UI_OUT"

fresh /opt/gost.tgz; printf '#!/bin/bash\necho riscv64\n' > /usr/local/bin/uname; chmod +x /usr/local/bin/uname
cp -a "$(command -v dpkg)" /tmp/dpkg.real; printf '#!/bin/bash\n[ "$1" = --print-architecture ] && echo riscv64 || exec /tmp/dpkg.real "$@"\n' > /usr/local/bin/dpkg; chmod +x /usr/local/bin/dpkg
ui 'ensure_cmd_gost; echo OK-DONE' 'y\n'; rm -f /usr/local/bin/uname /usr/local/bin/dpkg
check "不支持的架构：不安装" [ ! -e /usr/local/bin/gost ]
check_lacks "不支持的架构：不当成成功" OK-DONE "$UI_OUT"
check_has "不支持的架构：给出手动安装的地方" "github.com/go-gost/gost/releases" "$UI_OUT"

fresh /opt/gost.tgz; printf '#!/bin/bash\necho mine\n' > /usr/local/bin/gost; chmod +x /usr/local/bin/gost
ui 'ensure_cmd_gost; echo OK-DONE' ''
check "已装的 gost 不动" [ "$(/usr/local/bin/gost)" = mine -a ! -e /tmp/curl.log ]
finish
