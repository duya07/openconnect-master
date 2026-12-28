#!/bin/bash
# B10：菜单加账户时密码原样保存；删除账户后默认账户仍指向原来那个；VPN 运行时不能删账户；CRLF 兼容
. /tests/unit/_lib.sh
last_pass() { tail -n1 "$ACC" | awk -F'|' '{print $3}'; }
names() { lib "cut -d'|' -f1 '$ACC' | tr '\n' ' '"; }
default_name() { lib 'settings_load; account_field "${CFG[ACCOUNT]}" 1'; }
add_with_pass() { : > "$ACC"; ui manage_accounts "1\nn1\nu1\n$1\nh1.example.com\n\n\nx"; }

add_with_pass 'plain1'
require "菜单加账户的输入顺序对得上" [ "$(tail -n1 "$ACC")" = 'n1|u1|plain1|h1.example.com|' ]
add_with_pass 'pa\\ss1'; check_eq "密码里的反斜杠原样保存" 'pa\ss1' "$(last_pass)"
add_with_pass ' sp ace '; check_eq "密码首尾空格原样保存" ' sp ace ' "$(last_pass)"

# 只有密码原样保存；其它几项从别处粘贴时常带首尾空格，要去掉
: > "$ACC"; ui manage_accounts '1\n n1 \n u1 \n p1 \nvpn.example.com \n g1 \n\nx'
check_eq "主机首尾空格去掉" vpn.example.com "$(tail -n1 "$ACC" | cut -d'|' -f4)"
check_eq "显示名、用户、认证组首尾空格去掉，密码的保留" 'n1|u1| p1 |vpn.example.com|g1' "$(tail -n1 "$ACC")"
: > "$ACC"; ui manage_accounts '1\nn1\nu1\np1\nh1.example.com\n\nnc \nx'
check_eq "协议带尾空格：照样接受，存成 nc" 'n1|u1|p1|h1.example.com||nc' "$(tail -n1 "$ACC")"

three() { accounts 'A|u|p|a.example.com|' 'B|u|p|b.example.com|' 'C|u|p|c.example.com|'; }
three; settings 'ACCOUNT=2'
require "删除前默认账户是 B" [ "$(default_name)" = B ]
ui manage_accounts '2\n1\nx'
require "确实只删掉了 A" [ "$(names)" = "B C " ]
check_eq "删掉前面的 A 后，默认仍是 B" B "$(default_name)"

three; settings 'ACCOUNT=2'; ui manage_accounts '2\n3\nx'
require "确实只删掉了 C" [ "$(names)" = "A B " ]
check_eq "删掉后面的 C 后，默认仍是 B" B "$(default_name)"

three; settings 'ACCOUNT=2'; ui manage_accounts '2\n2\nx'
require "确实只删掉了 B" [ "$(names)" = "A C " ]
check_eq "删掉默认账户后，默认改为第 1 个" A "$(default_name)"
is_zh && check_has "并提示默认账户已改" "默认账户已改为：A" "$UI_OUT"

# 崩溃重启会按序号重新载入账户，运行中改动序号会连错账户，所以删哪个都不行
three; settings 'ACCOUNT=1'; fake_session 2 8585
ui manage_accounts '2\n2\nx'; check_eq "VPN 运行时，正在用的账户删不掉" "A B C " "$(names)"
is_zh && check_has "并说明原因" "VPN 正在运行，先停止再删除账户。" "$UI_OUT"
three; ui manage_accounts '2\n3\nx'; check_eq "VPN 运行时，没在用的账户也删不掉" "A B C " "$(names)"

printf 'A|u|p1|a.example.com|\r\nB|u|p2|b.example.com|g|nc\r\nC|u|p3|c.example.com\r\n' > "$ACC"; sum=$(sha256sum "$ACC")
check_eq "CRLF 账户文件：主机名不带回车" c.example.com "$(lib 'account_load 3; printf %s "$VPN_HOST"')"
check_eq "CRLF 账户文件：认证组不带回车" "" "$(lib 'account_load 1; printf %s "$VPN_GROUP"')"
check_eq "CRLF 账户文件：协议列不带回车" nc "$(lib 'account_load 2; printf %s "$VPN_ACC_PROTO"')"
check_eq "CRLF 账户文件：读取不改写原文件" "$sum" "$(sha256sum "$ACC")"
finish
