#!/bin/bash
# 多地址监听的设置：菜单、ocm config set、--listen 三个入口用同一个校验，存盘前去空格、去重；启动前对公网地址没设密码给出警告
. /tests/unit/_lib.sh
stub_systemctl; accounts 'A|u|p|a.example.com|'
if is_zh; then BAD="监听地址不对"; ALL="0.0.0.0 已包含全部网卡"; EMPTY="监听地址不能为空"; PUB="是公网地址且没有设置密码"; OPEN="任何人都能用你的代理"
else BAD="Bad listen address"; ALL="0.0.0.0 already covers all interfaces"; EMPTY="must not be empty"; PUB="is a public address and no password is set"; OPEN="anyone can use your proxy"; fi

# 每个入口：输入一个值，得到「存下的值」和输出
set_config() { settings ACCOUNT=1 LISTEN=127.0.0.1; ui "cmd_config set LISTEN '$1'" ''; GOT=$(saved LISTEN); }
set_menu() { settings ACCOUNT=1 LISTEN=127.0.0.1; ui 'settings_load; settings_edit_item LISTEN' "3\n$1\n "; GOT=$(saved LISTEN); }
set_opt() { settings ACCOUNT=1 LISTEN=127.0.0.1; ui "parse_start_opts --listen '$1'; settings_load; apply_overrides; echo \"GOT=\${CFG[LISTEN]}\"" ''; GOT=$(sed -n 's/^GOT=//p' <<<"$UI_OUT"); }
for way in config menu opt; do
  while IFS='|' read -r in want; do "set_$way" "$in"; check_eq "$way：「$in」存成「$want」" "$want" "$GOT"; done <<'T'
127.0.0.1|127.0.0.1
0.0.0.0|0.0.0.0
 10.0.0.5 , 127.0.0.1,10.0.0.5, |10.0.0.5,127.0.0.1
223.255.255.255,1.0.0.0|223.255.255.255,1.0.0.0
T
  for in in 0.0.0.0,127.0.0.1 10.0.0.5,0.0.0.0; do
    "set_$way" "$in"; check_has "$way：「$in」被拒，说明 0.0.0.0 只能单独用" "$ALL" "$UI_OUT"
  done
  for in in 256.1.1.1 1.2.3 1.2.3.4.5 0.1.2.3 224.0.0.1 255.255.255.255 010.0.0.1 localhost ::1 10.0.0.5:80 '10.0.0.5 10.0.0.6' 127.0.0.1,x; do
    "set_$way" "$in"; check_has "$way：「$in」被拒" "$BAD" "$UI_OUT"
    [ $way = opt ] || check_eq "$way：「$in」被拒后设置不变" 127.0.0.1 "$GOT"
  done
done
set_config ' , '; check_has "只有逗号：说不能为空" "$EMPTY" "$UI_OUT"
set_opt 1.2.3; check_eq "--listen 不合法：退出码 2" 2 "$UI_RC"
for p in '1 127.0.0.1' '2 0.0.0.0'; do settings ACCOUNT=1 LISTEN=10.0.0.9; ui 'settings_load; settings_edit_item LISTEN' "${p% *}\n "; check_eq "菜单选 ${p% *}" "${p#* }" "$(saved LISTEN)"; done
settings ACCOUNT=1 LISTEN=10.0.0.9; ui 'settings_load; settings_edit_item LISTEN' '\n '; check_eq "菜单直接回车：不变" 10.0.0.9 "$(saved LISTEN)"

# 启动前检查
pre() { # LISTEN 用户名
  settings ACCOUNT=1 MODE=netns "LISTEN='$1'" SOCKS_PORT=8585 "SOCKS_USER=$2" SOCKS_PASS=x
  ui 'ensure_pkg_openconnect() { :; }; ensure_pkg_iptables() { :; }; ensure_cmd_gost() { :; }; ensure_cmd_socat() { :; }; settings_load; start_preflight; echo "NOW=${CFG[LISTEN]}"' ''; }
pre 127.0.0.1,203.0.113.7 ''; check_has "有公网地址、没密码：警告并说明是哪个" "203.0.113.7 $PUB" "$UI_OUT"
check_lacks "内网地址不警告" "127.0.0.1 $PUB" "$UI_OUT"
pre 127.0.0.1,203.0.113.7 bob; check_lacks "有密码：不警告" "$PUB" "$UI_OUT"
pre 10.1.1.1,172.16.0.1,172.31.9.9,192.168.1.1,100.64.0.1,100.127.9.9,169.254.1.1 ''; check_lacks "内网、组网、链路本地：不警告" "$PUB" "$UI_OUT"
pre 100.128.0.1,172.32.0.1 ''; check_eq "紧挨着这些网段的公网地址：都警告" 2 "$(grep -c "$PUB" <<<"$UI_OUT")"
pre 0.0.0.0 ''; check_has "0.0.0.0 的警告文案不变" "$OPEN" "$UI_OUT"; check_lacks "0.0.0.0 不重复警告" "$PUB" "$UI_OUT"
pre '10.0.0.5, 10.0.0.5' ''; check_has "手工改过的设置文件：启动前也规范化" "NOW=10.0.0.5" "$UI_OUT"
pre '10.0.0.5,0.0.0.0' ''; check "手工写错的设置文件：启动前检查不通过" [ "$UI_RC" -ne 0 ]; check_has "并说明原因" "$ALL" "$UI_OUT"
finish
