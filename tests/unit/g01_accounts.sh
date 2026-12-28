#!/bin/bash
# G：菜单里修改账户、设为默认。只改目标行，密码原样写回，也不出现在屏幕、进程参数和事件日志里
. /tests/unit/_lib.sh
stub_systemctl
row() { sed -n "${1}p" "$ACC" | tr -d '\r'; }
# 修改第 N 个账户：$1=序号 其余依次是 显示名 用户名 密码 主机 认证组 协议（空＝直接回车）
edit() { local n=$1; shift; local in="2\n$n\n"; for a in "$@"; do in+="$a\n"; done; ui manage_accounts "${in}x0\n"; }
default_no() { saved ACCOUNT; }
if is_zh; then T_MOD="已修改："; T_NONE="没有改动。"; T_CLR="这一项不能清空。"; T_DEF="默认账户："; T_RST="重启后生效（ocm restart）。"; T_HEAD="直接回车＝不变；认证组、协议输入 - ＝清空。"; T_STAR="★ 是默认账户"; T_PW="密码（不变）: "; T_U="用户名 [u1]: "
else T_MOD="Changed: "; T_NONE="Nothing changed."; T_CLR="This field cannot be cleared."; T_DEF="Default account: "; T_RST="Takes effect after a restart (ocm restart)."; T_HEAD="Enter = keep; - clears group or protocol."; T_STAR="★ = default account"; T_PW="Password (unchanged): "; T_U="Username [u1]: "; fi
one() { accounts 'A|u1|p1|a.example.com|g1|nc'; settings 'ACCOUNT=1'; }

# 每一项单独改，其它项回车不变
one; edit 1 N2 "" "" "" "" ""; check_eq "只改显示名" 'N2|u1|p1|a.example.com|g1|nc' "$(row 1)"; check_has "结果写明" "${T_MOD}N2" "$UI_OUT"
check_has "开头有说明" "$T_HEAD" "$UI_OUT"
one; edit 1 "" u2 "" "" "" ""; check_eq "只改用户名" 'A|u2|p1|a.example.com|g1|nc' "$(row 1)"
one; edit 1 "" "" p2 "" "" ""; check_eq "只改密码" 'A|u1|p2|a.example.com|g1|nc' "$(row 1)"
one; edit 1 "" "" "" b.example.com "" ""; check_eq "只改主机" 'A|u1|p1|b.example.com|g1|nc' "$(row 1)"
one; edit 1 "" "" "" "" g2 ""; check_eq "只改认证组" 'A|u1|p1|a.example.com|g2|nc' "$(row 1)"
one; edit 1 "" "" "" "" "" pulse; check_eq "只改协议" 'A|u1|p1|a.example.com|g1|pulse' "$(row 1)"
one; S=$(sha256sum "$ACC"); edit 1 "" "" "" "" "" ""; check_eq "全部回车：文件不变" "$S" "$(sha256sum "$ACC")"; check_has "全部回车：说没有改动" "$T_NONE" "$UI_OUT"
one; edit 1 "" "" "" "" - ""; check_eq "认证组输入 - 清空" 'A|u1|p1|a.example.com||nc' "$(row 1)"
one; edit 1 "" "" "" "" "" -; check_eq "协议输入 - 清空" 'A|u1|p1|a.example.com|g1' "$(row 1)"

# 必填项输入 -：拒绝并重新问，再回车就是不变
one; S=$(sha256sum "$ACC"); edit 1 - "" - "" - "" - "" "" ""
check_eq "必填项不能清空" "$S" "$(sha256sum "$ACC")"; check_eq "四项都提示不能清空" 4 "$(grep -cF "$T_CLR" <<<"$UI_OUT")"
one; edit 1 "" "" "" "" "" bad; check_eq "协议不认识：不改" 'A|u1|p1|a.example.com|g1|nc' "$(row 1)"
one; edit 1 "" "" 'x|y' "" "" ""; check_eq "密码含 |：不改" 'A|u1|p1|a.example.com|g1|nc' "$(row 1)"
one; ui manage_accounts '2\n1\nN2\nu2\n'; check_eq "中途输入结束：不改" 'A|u1|p1|a.example.com|g1|nc' "$(row 1)"
one; ui manage_accounts '2\n9\nx0\n'; check_eq "序号不存在：不改" 'A|u1|p1|a.example.com|g1|nc' "$(row 1)"

# 特殊密码：新密码原样写入；没改密码、只改别的项时原密码也原样保留
P=' a\\b\\\\n#c%%d$e"f'\''g*&~ '; W=' a\b\\n#c%d$e"f'\''g*&~ '
one; edit 1 "" "" "$P" "" "" ""; check_eq "特殊密码原样写入" "A|u1|$W|a.example.com|g1|nc" "$(row 1)"
edit 1 "" "" "" c.example.com "" ""; check_eq "之后只改主机：密码原样保留" "A|u1|$W|c.example.com|g1|nc" "$(row 1)"
check_eq "交给 openconnect 的密码也一样" "$W" "$(lib 'account_load 1; printf "%s" "$VPN_PASS"')"

# 注释、空行、CRLF、非 UTF-8 字节、没有结尾换行：其它行逐字节不变
printf '# note \\t %%s\r\n\n  \t\nA|u|p|a.example.com|\r\n  # x\nB|u|p\\2 |b.example.com|g|nc\r\n\xff\xfe|u|p|c.example.com\nD|u|p|d.example.com|' > "$ACC"; chmod 644 "$ACC"
cp "$ACC" /tmp/before; settings 'ACCOUNT=1'
edit 2 "" u9 "" "" "" ""
sed 's/^B|u|/B|u9|/' /tmp/before > /tmp/want; check "只有目标行变了，行尾回车保留" cmp /tmp/want "$ACC"
check_eq "权限 600" 600 "$(stat -c %a "$ACC")"
cp "$ACC" /tmp/before; edit 4 "" u8 "" "" "" ""; sed 's/^D|u|/D|u8|/' /tmp/before > /tmp/want; check "没有结尾换行的最后一行也能改，不多出换行" cmp /tmp/want "$ACC"
ui manage_accounts '4\n3\nx0\n'; check "删除也只动目标行" cmp <(LC_ALL=C sed '/^\xff/d' /tmp/want) "$ACC"
check_eq "没有留下临时文件" "" "$(ls /root/.vpn_accounts.env.* 2>/dev/null)"

# 写不进去：原文件不动
one; S=$(sha256sum "$ACC"); cp "$ACC" /small/acc; head -c 3500 /dev/zero | tr '\0' x > /small/fill
printf '#%s\n' "$(head -c 300 /dev/zero | tr '\0' y)" >> /small/acc; head -c 100000 /dev/zero >> /small/fill 2>/dev/null
S=$(sha256sum < /small/acc); lib 'ACCOUNTS_FILE=/small/acc; _account_rewrite 1 "Z|u|p|h|"; echo "rc=$?"' > /tmp/o 2>&1
check_has "磁盘写满：返回失败" "rc=1" "$(cat /tmp/o)"; check_eq "磁盘写满：原文件不动" "$S" "$(sha256sum < /small/acc)"
check_eq "磁盘写满：不留临时文件" "acc fill" "$(ls /small | tr '\n' ' ' | sed 's/ $//')"

# 添加：文件末尾没有换行时先补一个，原有内容逐字节不变
add_b() { ui manage_accounts '1\nB\nu2\np2\nb.example.com\n\n\nx0\n'; }
i=0; for k in '' '\r\n# 结尾是注释' '\nC|u3|p3|c.example.com|\r'; do
  printf "# note\\r\\nA|u1|p1|a.example.com|$k" > "$ACC"; cp "$ACC" /tmp/before; add_b; i=$((i+1))
  check "添加，末尾没有换行（第 $i 种）：只补一个换行再追加" cmp <(cat /tmp/before; printf '\nB|u2|p2|b.example.com|\n') "$ACC"
done
printf 'A|u1|p1|a.example.com|' > "$ACC"; add_b
check_eq "添加，末尾没有换行：两个账户都读得出" "a.example.com u1 p1/b.example.com u2 p2/" "$(for i in 1 2; do lib "account_load $i"'; printf "%s %s %s/" "$VPN_HOST" "$VPN_USER" "$VPN_PASS"'; done)"
printf 'A|u1|p1|a.example.com|\n' > "$ACC"; add_b; check "添加，末尾有换行：不多出空行" cmp <(printf 'A|u1|p1|a.example.com|\nB|u2|p2|b.example.com|\n') "$ACC"
: > "$ACC"; add_b; check "添加，空文件：第一行不是空行" cmp <(printf 'B|u2|p2|b.example.com|\n') "$ACC"

# 账户文件是符号链接：改真实文件，链接不变
linked() { rm -rf /tmp/real "$ACC" /tmp/mk; mkdir -p /tmp/real; printf '# x\nA|u1|p1|a.example.com|\nB|u2|p2|b.example.com|\n' > /tmp/real/acc; chmod 644 /tmp/real/acc; ln -s "$1" "$ACC"; settings 'ACCOUNT=1'; }
clean() { check_eq "$1：链接不变" "$2" "$(readlink "$ACC")"; check_eq "$1：没有临时文件" "$3" "$(ls -A /tmp/real; ls -d "$ACC".* 2>/dev/null)"; }
SPY='mktemp() { echo "$*" >> /tmp/mk; command mktemp "$@"; }; manage_accounts'
linked /tmp/real/acc; ui "$SPY" '2\n1\nN\n\n\n\n\n\nx0\n'
check "链接，修改：真实文件改好了" cmp <(printf '# x\nN|u1|p1|a.example.com|\nB|u2|p2|b.example.com|\n') /tmp/real/acc; clean "链接，修改" /tmp/real/acc acc
check_eq "链接，修改：真实文件权限 600" 600 "$(stat -c %a /tmp/real/acc)"; check_eq "链接，修改：临时文件建在真实文件旁边" "/tmp/real/acc.XXXXXX" "$(cat /tmp/mk)"
linked ../tmp/real/acc; ui manage_accounts '4\n1\nx0\n'   # 相对路径的链接
check "链接，删除：真实文件改好了" cmp <(printf '# x\nB|u2|p2|b.example.com|\n') /tmp/real/acc; clean "链接，删除" ../tmp/real/acc acc; check_eq "链接，删除：真实文件权限 600" 600 "$(stat -c %a /tmp/real/acc)"
# 选好账户以后、写入之前链接失效
if is_zh; then T_EF="修改失败"; T_DF="删除失败"; else T_EF="Edit failed"; T_DF="Delete failed"; fi
GONE='eval "_rw$(declare -f _account_rewrite | tail -c +17)"; _account_rewrite() { rm -f /tmp/real/acc; _rw "$@"; }; manage_accounts'
linked /tmp/real/acc; ui "$GONE" '2\n1\nN\n\n\n\n\n\nx0\n'; check_has "链接失效，修改：报失败" "$T_EF" "$UI_OUT"; check_lacks "链接失效，修改：不说已修改" "$T_MOD" "$UI_OUT"; clean "链接失效，修改" /tmp/real/acc ""
linked /tmp/real/acc; ui "$GONE" '4\n1\nx0\n'; check_has "链接失效，删除：报失败" "$T_DF" "$UI_OUT"; clean "链接失效，删除" /tmp/real/acc ""; check_eq "链接失效，删除：默认账户不动" 1 "$(default_no)"
rm -rf /tmp/real "$ACC"

# 默认账户与列表
three() { accounts 'A|u1|p1|a.example.com|' 'B|u2|p2|b.example.com|g2|nc' 'C|u3|p3|c.example.com|'; settings 'ACCOUNT=1' 'SOCKS_PORT=8585'; }
three; ui manage_accounts '3\n2\nx0\n'
check_eq "设为默认：ACCOUNT 指向它" 2 "$(default_no)"; check_has "设为默认：写明名字" "${T_DEF}B" "$UI_OUT"
check_eq "设为默认：其它设置不变" 8585 "$(saved SOCKS_PORT)"
check_lacks "没在运行：不提重启" "$T_RST" "$UI_OUT"
L=$(lib accounts_list)
check_eq "列表：只有默认账户有 ★" "★ 2) B" "$(grep '^★ [0-9]' <<<"$L" | cut -c1-8 | sed 's/ *$//')"
check_eq "列表：其余行首两个空格" 2 "$(grep -c '^  [13]) ' <<<"$L")"
check_has "列表：说明 ★" "$T_STAR" "$L"
accounts 'Campus VPN|user0001|p|vpn-gateway.example.com|staff-group|fortinet' 'B|u|p|b.example.com|'; L2=$(lib accounts_list)
check_eq "列表：主机、认证组、协议都填了，44 列也放得下" "" "$(python3 -c 'import sys,unicodedata as u
print("\n".join(l for l in sys.stdin.read().split("\n") if sum(2 if u.east_asian_width(c) in "WF" else 1 for c in l)>44))' <<<"$L2")"
check "列表：认证组和协议都在" grep -q 'staff-group.*fortinet' <<<"$L2"; check_eq "列表：没填的不多出一行" 6 "$(wc -l <<<"$L2")"; three; ui manage_accounts '3\n2\nx0\n'
check_has "列表：只改本次的值不影响 ★" "★ 2) B" "$(lib 'settings_load; CFG[ACCOUNT]=3; accounts_list; [ "${CFG[ACCOUNT]}" = 3 ] || echo CHANGED')"
three; ui manage_accounts '3\n9\nx0\n'; check_eq "序号不存在：默认不变" 1 "$(default_no)"
three; ui manage_accounts '3\n\n0\n'; check_eq "直接回车：默认不变" 1 "$(default_no)"

# 运行中：能改能设默认，提示重启；删除仍被拒
three; fake_session 2 8585
edit 2 "" u9 "" "" "" ""; check_eq "运行中能改正在用的账户" 'B|u9|p2|b.example.com|g2|nc' "$(row 2)"; check_has "改的是正在用的：提示重启" "$T_RST" "$UI_OUT"
edit 1 "" u9 "" "" "" ""; check_eq "运行中能改别的账户" 'A|u9|p1|a.example.com|' "$(row 1)"; check_lacks "改的不是正在用的：不提重启" "$T_RST" "$UI_OUT"
ui manage_accounts '3\n3\nx0\n'; check_eq "运行中能设默认" 3 "$(default_no)"; check_has "运行中改了默认：提示重启" "$T_RST" "$UI_OUT"
S=$(sha256sum "$ACC"); ui manage_accounts '4\n1\nx0\n'; check_eq "运行中删除仍被拒" "$S" "$(sha256sum "$ACC")"
rm -f /tmp/svc-active; kill "$FAKE_OC" "$FAKE_SOCAT"

# 密码不外露：给所有外部命令套一层，记下参数
mkdir -p /opt/spy; for c in sed awk grep mktemp chmod mv cat rm stat clear wc tee sort cut head tail systemctl ps; do
  r=$(command -v $c) || continue; printf '#!/bin/bash\nprintf "%%s\\n" "%s $*" >> /tmp/args\nexec %s "$@"\n' "$c" "$r" > /opt/spy/$c; chmod +x /opt/spy/$c; done
accounts 'A|u1|OLDSECRET|a.example.com|'; settings 'ACCOUNT=1'; : > "$LOGD/events.log"
PATH=/opt/spy:$PATH edit 1 "" u2 NEWSECRET "" "" ""
require "记到了命令参数" grep -q '^mktemp ' /tmp/args
check_eq "改好了" 'A|u2|NEWSECRET|a.example.com|' "$(row 1)"
check "进程参数里没有密码" [ -z "$(grep -a SECRET /tmp/args)" ]
check_lacks "屏幕上没有密码" SECRET "$UI_OUT"
PATH=/opt/spy:$PATH ui manage_accounts '3\n1\nx4\n1\nx0\n'
check "事件日志里没有密码" [ -z "$(grep -a SECRET "$LOGD/events.log")" ]
check "删除时进程参数里也没有密码" [ -z "$(grep -a SECRET /tmp/args)" ]
# 提示文字只在终端上显示：用伪终端看一遍，密码同样不回显
one; printf '2\n1\n\n\nTTYSECRET\n\n\n\nx0\n' > /tmp/in
python3 - "$OCM_LANG" <<'P' > /tmp/tty 2>&1
import os,pty,time,select
pid,fd=pty.fork()
if pid==0: os.execvp("bash",["bash","-c",". /opt/ocm/lib.sh; manage_accounts","/opt/ocm/oc_master.sh"])
out=b""
def rd(t):
    global out
    end=time.time()+t
    while time.time()<end:
        if select.select([fd],[],[],0.1)[0]:
            try: out+=os.read(fd,65536)
            except OSError: return
for l in open("/tmp/in","rb").read().split(b"\n")[:-1]:
    if l==b"x0": os.write(fd,b"x"); rd(0.8); l=b"0"
    os.write(fd,l+b"\n"); rd(0.6)
os.sys.stdout.buffer.write(out)
P
T=$(cat /tmp/tty); check_has "终端：提示带原值" "$T_U" "$T"; check_has "终端：密码提示不带原值" "$T_PW" "$T"; check_lacks "终端：密码不回显" TTYSECRET "$T"
check_eq "终端：改好了" 'A|u1|TTYSECRET|a.example.com|g1|nc' "$(row 1)"
finish
