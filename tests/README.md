# 测试

```bash
tests/run.sh unit          # 纯函数、菜单、中英逐行对应（约 1 分钟）
tests/run.sh e2e           # Docker 里真 ocserv + openconnect + gost（约 10 分钟）
tests/run.sh all
tests/run.sh e2e b03 c01   # 只跑名字以这些开头的用例
OCMTEST_BASE=ubuntu:24.04 tests/run.sh all
```

需要 Docker；e2e 另需 `/dev/net/tun`。缺依赖时退出码 2 并列出缺什么，不会跳过。
首次运行要联网构建镜像（`ocmtest-env`，留作缓存）；测试本身在断网的容器里进行。
脚本绝不在宿主机上执行。只创建、只清理名字以 `ocmtest-` 开头的容器和网络。

## 结果怎么读

- `PASS`：行为符合预期。
- `FAIL`（退出码 1）：前置条件都满足，产品行为不对。
- `ERROR`（退出码 2）：前置条件没满足或测试自身出错，不能说明产品好坏。

用例名以 `b` 加两位数开头的对应同号的 bug（B1–B14），`c` 开头的是对照：正常场景必须一直通过。

## 局限

- 容器里没有 systemd，`tests/lib/systemctl` 是替身，只会启动、停止、查询；自动重启、开机启动、
  `RestartPreventExitStatus` 等 systemd 自己的行为没有覆盖。
- 网关是 ocserv（anyconnect 协议），没有覆盖 nc / pulse / gp 等协议的真实网关。
