#!/bin/bash
# B7：写给 netns 的 resolv.conf 不能含回环地址；没有可用的就取 systemd-resolved 的上游，再没有才用 8.8.8.8。
# 宿主 /etc/resolv.conf 里的 search / domain / options 不论地址从哪来都要保留
. /tests/unit/_lib.sh
UP=/run/systemd/resolve/resolv.conf; mkdir -p "$(dirname "$UP")"
gen() { rm -f /tmp/r; lib 'netns_write_resolv /tmp/r'; sort /tmp/r 2>/dev/null; }   # 行序不影响效果
printf '# 注释 nameserver 9.9.9.9\nnameserver 127.0.0.53\nnameserver [::1]\nnameserver  192.0.2.53\nnameserver 2001:db8::53\noptions edns0 trust-ad\nsearch a.test b.test\n' > /etc/resolv.conf
check_eq "混有回环：只去掉回环，保留 search 和 options" "nameserver 192.0.2.53
nameserver 2001:db8::53
options edns0 trust-ad
search a.test b.test" "$(gen)"
printf 'nameserver 127.0.0.53\noptions edns0\nsearch host.test\n' > /etc/resolv.conf; printf 'nameserver 192.0.2.1\nsearch up.test\noptions rotate\n' > "$UP"
check_eq "只有回环：地址用 systemd-resolved 的上游，search 和 options 用宿主的" "nameserver 192.0.2.1
options edns0
search host.test" "$(gen)"
printf 'nameserver 127.0.0.1\ndomain host.test\n' > /etc/resolv.conf
check_eq "宿主写的是 domain：保留 domain，不混进上游的 search" "domain host.test
nameserver 192.0.2.1
options rotate" "$(gen)"
printf 'nameserver 127.0.0.1\n' > /etc/resolv.conf
check_eq "宿主没写 search 和 options：用上游文件里的" "nameserver 192.0.2.1
options rotate
search up.test" "$(gen)"
printf 'nameserver 192.0.2.9\n' > /etc/resolv.conf
check_eq "宿主地址可用：不看上游文件" "nameserver 192.0.2.9" "$(gen)"
printf 'nameserver 127.0.0.53\noptions edns0\nsearch host.test\n' > /etc/resolv.conf
printf 'nameserver ::1\n' > "$UP"
check_eq "上游也只有回环：用 8.8.8.8，仍保留 search 和 options" "nameserver 8.8.8.8
options edns0
search host.test" "$(gen)"
check_has "并记到事件日志" "8.8.8.8" "$(cat "$LOGD/events.log" 2>/dev/null)"
rm "$UP"; check_eq "没有上游文件：用 8.8.8.8，仍保留 search 和 options" "nameserver 8.8.8.8
options edns0
search host.test" "$(gen)"
printf 'nameserver 127.0.0.53\n' > /etc/resolv.conf; check_eq "什么都没有：只有 8.8.8.8" "nameserver 8.8.8.8" "$(gen)"
finish
