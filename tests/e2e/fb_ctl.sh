#!/bin/bash
# shellcheck disable=SC2034  # 变量由产品代码里的 fb_engage 使用
# 在客户端容器里运行，用产品代码里的函数造场景、取结果。$1=动作
. /opt/ocm/lib.sh; set +e; settings_load; read_state
case "$1" in
  on)     FB_MODE=1; EVER_UP=1; fb_engage ;;
  probe)  vpn_probe public "127.0.0.1:$ST_PORT" "$ST_USER" "$ST_PASS" 5; echo "$? $EG_CODE" ;;
  host)   egress_probe public "127.0.0.1:$ST_PORT" "$ST_USER" "$ST_PASS" 5; echo "$? $EG_CODE" ;;
  start)  start_probe; echo $? ;;
  sample) sample >/dev/null 2>&1; echo "$S_EGOK $REASON" ;;
esac
