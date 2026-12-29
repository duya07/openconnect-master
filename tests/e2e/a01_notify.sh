#!/bin/bash
# A：真网关断开 → 收到 outage；恢复 → 收到 recovered；密码被拒 → 收到 auth，再启动不重复；人工停止不发。
# 接收端是客户端容器里的本地 HTTP 服务，命令照 README 的写法。只在容器里的副本上把「最短 3 分钟」改成 1 分钟
. "$(dirname "$0")/_lib.sh"; . "$(dirname "$0")/_fallback.sh"
gw_up; cl_up
cl 'sed -i "s/^NOTIFY_AFTER_MIN=180 /NOTIFY_AFTER_MIN=60 /" /opt/ocm/oc_master.sh && grep -q "^NOTIFY_AFTER_MIN=60 " /opt/ocm/oc_master.sh' || error "没改到最短时长"
docker exec -i "$CL" bash -c 'cat > /tmp/recv.py' <<'P'
import http.server, time, urllib.parse
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        q = urllib.parse.parse_qs(self.rfile.read(int(self.headers["Content-Length"])).decode())
        ok = self.path == "/botTOKEN-FAKE/sendMessage" and q.get("chat_id") == ["1"]
        with open("/tmp/recv.log" if ok else "/tmp/recv.bad", "a") as f: print(int(time.time()), q["text"][0], file=f)
        self.send_response(200 if ok else 401); self.end_headers()
    def log_message(self, *a): pass
http.server.HTTPServer(("127.0.0.1", 9099), H).serve_forever()
P
docker exec -d "$CL" python3 -I /tmp/recv.py
ncf() { cl "install -m 600 /dev/null /root/.ocm-notify.conf; printf 'url = \"http://127.0.0.1:9099/bot$1/sendMessage\"\ndata-urlencode = \"chat_id=1\"\n' > /root/.ocm-notify.conf"; }
# shellcheck disable=SC2016
cl_conf WATCH=on SAMPLE_INTERVAL=5 NOTIFY_AFTER=1m 'NOTIFY_CMD=curl -fsS -K /root/.ocm-notify.conf --data-urlencode "text=$OCM_MESSAGE" # LEAKCMD'
got() { cl 'cat /tmp/recv.log 2>/dev/null' | cut -d' ' -f2-; }
n_got() { [ "$(got | grep -c .)" -ge "$1" ]; }
at() { cl "sed -n ${1}p /tmp/recv.log | cut -d' ' -f1"; }
if [ "${OCM_LANG:-zh}" = zh ]; then T="ocm：这是一条测试通知"; O="ocm：VPN 不通已超过 1m"; W="（连不上 VPN）"; R="ocm：VPN 已恢复，本次故障 "; A="ocm：账号或密码被拒，已停止重连"
else T="ocm: this is a test notification"; O="ocm: VPN has been down for over 1m"; W=" (cannot connect to the VPN)"; R="ocm: VPN is back, this outage lasted "; A="ocm: username or password rejected, reconnecting stopped"; fi

require "接收端起来了" wait_for 10 clq 'bash -c ">/dev/tcp/127.0.0.1/9099"'
ncf TOKEN-FAKE; check "ocm notify test 成功" clq 'ocm notify test'; check_eq "收到测试通知" "$T" "$(got)"
ncf WRONG; check "接口报错（401）：ocm notify test 失败" bash -c '! docker exec "$1" ocm notify test >/dev/null 2>&1' _ "$CL"; ncf TOKEN-FAKE; cl 'rm -f /tmp/recv.log'

sup_start; require "能连上" wait_for 30 phase_is up; require "观察服务看到正常" wait_for 60 clq "grep -q '^UP ' /var/lib/oc-master/watch/current && grep -qx START=0 /var/lib/oc-master/watch/notify-state"
drop_vpn; T0=$(now); require "收到一条通知" wait_for 130 n_got 1
D=$(( $(at 1) - T0 )); check "断开满 1 分钟才发（${D} 秒）" [ $D -ge 58 -a $D -le 110 ]; M=$(got | sed -n 1p); check_has "outage 的内容" "$O" "$M"; check_has "outage 的原因" "$W" "$M"
sleep 15; check_eq "故障持续中不重复发" 1 "$(got | grep -c .)"
vpn_back; require "重新登录" wait_for 120 phase_is up; check "恢复后收到第二条" wait_for 60 n_got 2; check_has "recovered 的内容" "$R" "$(got | sed -n 2p)"
sleep 12; check_eq "一共两条" 2 "$(got | grep -c .)"

cl 'ocm stop' >/dev/null 2>&1; sleep 12; check_eq "人工停止不发" 2 "$(got | grep -c .)"
cl_account wrong; cl 'ocm start' >/dev/null 2>&1; require "密码被拒，已停止" wait_for 60 phase_is failed:auth; check "收到第三条" wait_for 150 n_got 3; check_eq "auth 的内容" "$A" "$(got | sed -n 3p)"
P1=$(cl 'cat /run/oc-master/phase'); cl 'ocm start' >/dev/null 2>&1; require "再启动又被拒" bash -c '[ "$1" != "$2" ]' _ "$P1" "$(cl 'cat /run/oc-master/phase')"
handled() { clq 'grep -qxF "STOP=$(cat /run/oc-master/phase)" /var/lib/oc-master/watch/notify-state'; }; require "观察服务处理过第二次失败" wait_for 150 handled; sleep 7
check_eq "同一种失败不重复发" 3 "$(got | grep -c .)"
check_eq "事件日志只记事件名和退出码" "event=test rc=0;event=test rc=22;event=outage rc=0;event=recovered rc=0;event=auth rc=0;" "$(events | grep -o ' NOTIFY .*' | sed 's/ NOTIFY //' | tr '\n' ';')"
check_eq "日志、快照、状态文件里没有命令内容" "" "$(cl "zgrep -rlE 'LEAKCMD|TOKEN-FAKE' /var/log/oc-master /var/lib/oc-master 2>/dev/null")"
finish
