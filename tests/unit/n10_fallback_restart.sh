#!/bin/bash
# B：回落 gost 死了、重启又失败时，停用回落（状态文件和转发规则都撤掉）并在下一轮再试；之后重启成功就恢复，不再重复重启
. /tests/unit/_lib.sh
FB=$(lib 'echo "$FB_STATE_FILE"')
# 用真的 fb_tick、fb_engage 走几轮（每轮 10 秒，时钟是假的）。/tmp/fail 里写哪一步失败；gost 和 ip 是替身，转发规则在不在看 /tmp/redir
mkdir -p /opt/fk
printf '#!/bin/bash\necho x >> /tmp/starts; [ "$(cat /tmp/fail)" = gost-failed ] && exit 1; exec sleep 300\n' > /opt/fk/gost
cat > /opt/fk/ip <<'S'
#!/bin/bash
[ "$1 $2" = "netns exec" ] || exit 0
shift 3; case "$*" in
  *PREROUTING*) case "$*" in
      *" -C "*) [ "$(cat /tmp/fail)" != redirect-failed ] && [ -e /tmp/redir ] ;;   # 查、加都失败，旧规则还留着
      *" -A "*) [ "$(cat /tmp/fail)" != redirect-failed ] && touch /tmp/redir ;;
      *" -D "*) [ -e /tmp/redir ] && rm /tmp/redir ;; esac ;;
  iptables*) exit 0 ;;
  *) exec "$@" ;; esac
S
chmod +x /opt/fk/*
# rounds <一开始的进程号> <每轮失败在哪一步...>：输出每轮「第几轮 回落中 状态文件 转发规则 gost 真的在运行 启动过几次」
rounds() {
  local pid=$1; shift; printf '%s\n' "$@" > /tmp/plan; : > /tmp/starts; : > /tmp/evs; touch /tmp/redir; rm -f "$FB"
  PATH=/opt/fk:$PATH PID=$pid lib 'settings_defaults; FB_MODE=1; EVER_UP=1; T=1000000; now_s() { echo $T; }; ev() { echo "$*" >> /tmp/evs; }; sup_log() { :; }
    fb_select() { FB_C_NAME=a; FB_C_HOST=192.0.2.9; FB_C_IP=192.0.2.9; FB_C_PORT=1080; FB_C_URL=socks5://192.0.2.9:1080; }
    _tcp_probe() { return 0; }; _proxy_gen_yaml() { echo x >> /tmp/gen; [ "$(cat /tmp/fail)" != config-failed ]; }
    FB_ACTIVE=1; FB_NAME=a; FB_ADDR=192.0.2.9:1080; FB_WHY=down; FB_SINCE=$T; FB_GOST_PID=$PID; fb_state_write; n=0
    [ -n "$PID" ] || FB_KEY=$(printf "%s|%s|%s" socks5://192.0.2.9:1080 192.0.2.9 "$(fb_inner_port)" | sha256sum | cut -c1-16)
    : > /tmp/gen
    while read -r f; do echo "$f" > /tmp/fail; n=$((n+1)); fb_tick
      echo "$n active=$FB_ACTIVE file=$([ -e "$FB_STATE_FILE" ] && echo 1 || echo 0) redir=$([ -e /tmp/redir ] && echo 1 || echo 0) gost=$([ -n "$FB_GOST_PID" ] && kill -0 "$FB_GOST_PID" 2>/dev/null && echo 1 || echo 0) gen=$(wc -l < /tmp/gen)"; T=$((T+10)); done < /tmp/plan
    [ -z "$FB_GOST_PID" ] || kill "$FB_GOST_PID"' 2>&1
}
line() { sed -n "$1p" <<<"$R"; }
for f in config-failed gost-failed redirect-failed; do
  R=$(rounds 999999 $f $f ok ok); A=0; [ $f != redirect-failed ] || A=1   # 只是转发失败时，gost 还好好的
  check_eq "$f：状态文件和转发规则都撤掉" "1 active=0 file=0 redir=0 gost=$A gen=1" "$(line 1)"
  check_has "$f：停用的事件写明原因" "SUP fallback off reason=down cause=$f proxy=a" "$(cat /tmp/evs)"
  G=2; [ $f != redirect-failed ] || G=1   # 转发失败时下一轮只重加规则
  check_eq "$f：下一轮再试" "2 $G" "$(grep -c "SUP fallback $f " /tmp/evs) $(line 2 | grep -o '[0-9]*$')"
  check_eq "$f：之后重启成功，恢复回落" "3 active=1 file=1 redir=1 gost=1" "$(line 3 | sed 's/ gen=.*//')"
  check_eq "$f：恢复后不再重复重启" "$(line 3 | grep -o 'gen=.*')" "$(line 4 | grep -o 'gen=.*')"; check_eq "$f：恢复只记一次接通" 1 "$(grep -c 'SUP fallback on ' /tmp/evs)"
done
# 进程号为空：两处判断都不能当成还在运行
R=$(rounds "" ok ok); check_eq "进程号为空：当成没在运行，重新启动" "1 active=1 file=1 redir=1 gost=1 gen=1" "$(line 1)"; check_eq "启动后不再重复" "2 active=1 file=1 redir=1 gost=1 gen=1" "$(line 2)"
finish
