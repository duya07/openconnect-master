#!/bin/bash
# B9：打码覆盖 openconnect 带凭据的短选项、--mca-key-password 和认证头；不误伤长得像的普通参数
. /tests/unit/_lib.sh
accounts 'A|u|p|a.example.com|'; settings 'ACCOUNT=1'
label() { lib "settings_defaults; CFG[OC_EXTRA]=$(printf %q "$1"); cfg_label OC_EXTRA"; }
R='<redacted>'
while IFS='~' read -r in want; do check_eq "附加参数：$in" "$want" "$(label "$in")"; done <<X
--mca-key-password=LEAK1~--mca-key-password=$R
--mca-key-password LEAK1~--mca-key-password $R
-p LEAK1~-p $R
-pLEAK1~-p$R
-C LEAK1 -v~-C $R -v
-CLEAK1~-C$R
-F main:password=LEAK1~-F $R
-Fmain:password=LEAK1~-F$R
-vp LEAK1~-vp $R
--os=win -p LEAK1 -C LEAK2 -F a:b=LEAK3~--os=win -p $R -C $R -F $R
--cookie-on-stdin --passwd-on-stdin~--cookie-on-stdin --passwd-on-stdin
-P http://192.0.2.1:3128 -c /x/cert.pem -k /x/key.pem -u bob~-P http://192.0.2.1:3128 -c /x/cert.pem -k /x/key.pem -u bob
--useragent=AnyConnect-pC --config=/etc/oc-master/oc-extra.conf~--useragent=AnyConnect-pC --config=/etc/oc-master/oc-extra.conf
X
bash "$OCM" config set OC_EXTRA '-p LEAK1' >/dev/null 2>&1; require "设置已保存" [ "$(saved OC_EXTRA)" = '-p LEAK1' ]
check_lacks "config list 不显示 -p 的值" LEAK1 "$(bash "$OCM" config list 2>&1)"

# 快照：openconnect 的命令行要遮，同一份快照里别的命令的 -p / -C / -F 不能动
mkdir -p /opt/fake; printf '#!/bin/bash\nsleep 300\n' > /opt/fake/openconnect; cp /opt/fake/openconnect /opt/fake/gost; chmod +x /opt/fake/*
/opt/fake/openconnect vpn.example.com -p LEAKP -CLEAKC -F main:otp=LEAKF --mca-key-password=LEAKM --passwd-on-stdin &
/opt/fake/gost -C /run/oc-master/main.yaml &
printf '#!/bin/bash\necho "-A POSTROUTING -s 192.168.200.0/24 -p tcp -j MASQUERADE"\n' > /usr/local/bin/iptables; chmod +x /usr/local/bin/iptables
sleep 0.5; f=$(lib 'settings_load; read_state; snapshot t' 2>/dev/null); S=$(cat "$f")
require "快照收录了 openconnect 的命令行" grep -q 'vpn.example.com -p ' <<<"$S"
for w in LEAKP LEAKC LEAKF LEAKM; do check_lacks "快照不含 $w" $w "$S"; done
check_has "快照：--passwd-on-stdin 原样" " --passwd-on-stdin" "$S"
check_has "快照：gost -C 的文件名原样" "gost -C /run/oc-master/main.yaml" "$S"
check_has "快照：iptables 的 -p tcp 原样" "-p tcp -j MASQUERADE" "$S"

red() { printf '%s\n' "$1" | lib redact; }
check_eq "Authorization 遮到行尾" "> Authorization: $R" "$(red '> Authorization: Basic LEAKB64== x')"
check_eq "Proxy-Authorization 遮到行尾" "> Proxy-Authorization: $R" "$(red '> Proxy-Authorization: Digest username="bob", response="LEAKRESP"')"
check_eq "大小写不限" "proxy-authorization: $R" "$(red 'proxy-authorization: Bearer LEAKTOK')"
check_eq "只影响这一行" "Authorization: $R
Connected as 10.0.0.2" "$(red 'Authorization: Basic LEAK
Connected as 10.0.0.2')"
finish
