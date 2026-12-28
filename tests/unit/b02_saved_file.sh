#!/bin/bash
# B2：存档写不完整就不能留下；存档不完整时绝不能把 resolv.conf 清空
. /tests/unit/_lib.sh
. /tests/unit/_hostnet.sh
save_to() { lib "HOSTNET_SAVED=$1/host-net.saved; hostnet_save"; }
echo "$ROUTE0" > /tmp/route
ORIG=$'nameserver 192.0.2.53\nsearch a.test'; printf '%s\n' "$ORIG" > /etc/resolv.conf

lib hostnet_save
check_eq "正常存档：路由" "ROUTE=$ROUTE0" "$(grep '^ROUTE=' "$SAVED")"
check_eq "正常存档：resolv.conf 原文" "$ORIG" "$(sed '1,/^--- resolv.conf$/d' "$SAVED")"
check_eq "正常存档：权限 600" 600 "$(stat -c %a "$SAVED")"
rm -f "$SAVED"

# 写到 resolv.conf 一半时磁盘满
{ echo "nameserver 192.0.2.53"; head -c 6000 /dev/zero | tr '\0' '#'; echo; } > /etc/resolv.conf
require "/small 装不下这份存档" [ "$(df --output=size -B1 /small | tail -n1)" -lt 6000 ]
: > "$LOGD/events.log"; save_to /small
check_eq "写到一半磁盘满：不留下存档，也不留临时文件" "" "$(ls -A /small)"
check_has "写到一半磁盘满：记事件" "NET save-failed" "$(cat "$LOGD/events.log")"

# 磁盘一开始就是满的：连第一行都写不进去
printf '%s\n' "$ORIG" > /etc/resolv.conf
head -c 4096 /dev/zero > /small/fill; : > "$LOGD/events.log"; save_to /small
check_eq "磁盘已满：不留下存档，也不留临时文件" "fill" "$(ls -A /small)"
check_has "磁盘已满：记事件" "NET save-failed" "$(cat "$LOGD/events.log")"
rm -f /small/fill

# 不完整的存档
B="BOOT=$(cat /proc/sys/kernel/random/boot_id)"
broken_net; printf '%s\nROUTE=%s\n' "$B" "$ROUTE0" > "$SAVED"; W=$(dns_now)
bash "$OCM" _recover_net
check_eq "存档缺分隔行：不碰 resolv.conf" "$W" "$(dns_now)"
check_eq "存档缺分隔行：路由照样恢复" "$ROUTE0" "$(route_now)"
broken_net; printf '%s\nROUTE=%s\n--- resolv.conf\n' "$B" "$ROUTE0" > "$SAVED"
bash "$OCM" _recover_net
check_eq "分隔行之后没有内容：不碰 resolv.conf" "$W" "$(dns_now)"
check_eq "分隔行之后没有内容：路由照样恢复" "$ROUTE0" "$(route_now)"
finish
