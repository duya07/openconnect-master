#!/bin/bash
# B7：本机 DNS 是回环地址（Ubuntu 默认 127.0.0.53）且断线保护关：netns 要用真实上游
. "$(dirname "$0")/_lib.sh"
gw_up; cl_up; cl_conf KILL_SWITCH=off
# 本机 127.0.0.53 转发到测试 DNS，真实上游写在 systemd-resolved 的文件里——与 Ubuntu 默认布局一致
cl "dnsmasq --conf-file=/dev/null --user=root --no-hosts --no-resolv --bind-interfaces --listen-address=127.0.0.53 --server=$INET_IP
    mkdir -p /run/systemd/resolve; printf 'nameserver $INET_IP\nsearch lan.test\n' > /run/systemd/resolve/resolv.conf
    printf 'nameserver 127.0.0.53\noptions edns0 trust-ad\nsearch lan.test\n' > /etc/resolv.conf"
require "本机经 127.0.0.53 能解析" clq 'getent ahostsv4 gw.test'
sup_start
check "能连上" wait_for 30 phase_is up
if phase_is up; then
  kill_oc KILL
  check "openconnect 被强杀后（重写 DNS）还能连上" wait_for 40 session_up 2
fi
finish
