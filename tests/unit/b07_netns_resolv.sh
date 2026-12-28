#!/bin/bash
# B7：写给 netns 的 resolv.conf 不能含回环地址；没有可用的就取 systemd-resolved 的上游，再没有才用 8.8.8.8
. /tests/unit/_lib.sh
UP=/run/systemd/resolve/resolv.conf; mkdir -p "$(dirname "$UP")"
gen() { rm -f /tmp/r; lib 'netns_write_resolv /tmp/r'; cat /tmp/r 2>/dev/null; }
printf '# 注释 nameserver 9.9.9.9\nnameserver 127.0.0.53\nnameserver [::1]\nnameserver  192.0.2.53\nnameserver 2001:db8::53\noptions edns0 trust-ad\nsearch a.test b.test\n' > /etc/resolv.conf
check_eq "混有回环：只去掉回环，保留 search 和 options" "nameserver 192.0.2.53
nameserver 2001:db8::53
options edns0 trust-ad
search a.test b.test" "$(gen)"
printf 'nameserver 127.0.0.53\noptions edns0\nsearch lan\n' > /etc/resolv.conf; printf 'nameserver 192.0.2.1\nsearch lan\n' > "$UP"
check_eq "只有回环：改用 systemd-resolved 的上游" "nameserver 192.0.2.1
search lan" "$(gen)"
printf 'nameserver ::1\n' > "$UP"
check_eq "上游也只有回环：用 8.8.8.8" "nameserver 8.8.8.8" "$(gen)"
check_has "并记到事件日志" "8.8.8.8" "$(cat "$LOGD/events.log" 2>/dev/null)"
rm "$UP"; check_eq "没有上游文件：用 8.8.8.8" "nameserver 8.8.8.8" "$(gen)"
finish
