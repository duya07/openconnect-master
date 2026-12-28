#!/bin/bash
# 对照：纯函数的现有行为（时长、脱敏、设置读写与校验、账户与代理解析）。当前代码就应通过
. /tests/unit/_lib.sh
check_eq "_dur_to_s 1h50m" 6600 "$(lib '_dur_to_s 1h50m')"
check_eq "_dur_to_s 110（分钟）" 6600 "$(lib '_dur_to_s 110')"
check_eq "_dur_to_s off" 0 "$(lib '_dur_to_s off')"
check_eq "_dur_to_s 拒绝 1x" 1 "$(lib '_dur_to_s 1x; echo $?')"
check_eq "fmt_dur 3723" 1h02m03s "$(lib 'fmt_dur 3723')"
check_eq "redact 去掉口令" 'password: <redacted> ok' "$(lib 'echo "password: hunter2 ok" | redact')"
check_eq "_pct_enc" 'p%40s%3As%23%25' "$(lib "_pct_enc 'p@s:s#%'")"

settings 'SOCKS_PORT=8585' 'BACKOFF=2\ 4' 'UNKNOWN=1'
check_eq "旧设置文件缺项时用默认值" "8585|2 4|90" "$(lib 'settings_load; echo "${CFG[SOCKS_PORT]}|${CFG[BACKOFF]}|${CFG[DEGRADED_WAIT]}"')"
lib "settings_load; CFG[OC_EXTRA]='--a=\"b c\" \\x'; settings_save"
check_eq "设置里的引号反斜杠存取不变" '--a="b c" \x' "$(saved OC_EXTRA)"
check_eq "设置文件权限 600" 600 "$(stat -c %a "$SET")"
check_eq "端口 70000 被拒" 1 "$(lib 'settings_validate SOCKS_PORT 70000 2>/dev/null; echo $?')"

accounts '# 注释' 'A|u1|p1|a.example.com|' '' 'B|u2|p\2|https://b.example.com:8443/x|g|nc'
check_eq "账户计数跳过注释和空行" 2 "$(lib accounts_count)"
check_eq "按名称找账户" 2 "$(lib 'account_resolve B')"
check_eq "网关主机名" b.example.com "$(lib 'gw_host_of 2')"
check_eq "已存账户里的反斜杠读取不变" 'p\2|nc' "$(lib 'account_load 2; echo "$VPN_PASS|$VPN_ACC_PROTO"')"
check_lacks "账户列表不显示密码" 'p\2' "$(lib accounts_list)"

check_eq "代理：竖线写法自动编码" 'socks5://user:p%40ss%3Aw@203.0.113.20:1080' "$(lib "proxy_parse 'x|s5|203.0.113.20|1080|user|p@ss:w'; echo \"\$P_URL\"")"
check_eq "代理：不支持的类型被拒" 1 "$(lib "proxy_parse 'x|vmess|h|1'; echo \$?")"
bash "$OCM" nosuch >/dev/null 2>&1; check_eq "未知命令退出码 2" 2 $?
settings 'ACCOUNT=1'; S0=$(lib 'settings_load; show_summary' | wc -l)
settings 'ACCOUNT=1' 'OC_EXTRA=--os=win\ --cookie=LEAK'; OUT=$(lib 'settings_load; show_summary')
check_eq "启动摘要：填了附加参数才多一行" $((S0+1)) "$(wc -l <<<"$OUT")"
check_has "启动摘要：显示附加参数" "--os=win" "$OUT"
check_lacks "启动摘要：附加参数里的凭据打码" LEAK "$OUT"
finish
