# 测试镜像：网关（ocserv）与客户端共用。只在一次性容器里使用，不发布。
ARG BASE=debian:12-slim
FROM ${BASE}
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      openconnect ocserv ocproxy vpnc-scripts gnutls-bin dnsmasq-base \
      iproute2 iptables socat curl ca-certificates procps psmisc iputils-ping \
      cron at less python3 \
 && rm -rf /var/lib/apt/lists/*
# gost 固定版本 + 校验和；原包留在 /opt/gost.tgz 供安装测试离线使用（取自 go-gost/gost v3.2.6 release 的 checksums.txt）
RUN set -eu; v=3.2.6; a="$(dpkg --print-architecture)"; \
    case "$a" in \
      amd64) h=b39037b0380ea001fb3c0c28441c2e10bfc694f90682739a65b53e55dce5238b ;; \
      arm64) h=f674c8f4a033dc1dfd4f0d5e9602fbe5b0d0f81307bf3794f44b5b5d6d622eae ;; \
      *) echo "测试镜像不支持架构 $a" >&2; exit 1 ;; \
    esac; \
    mkdir /tmp/g; curl -fsSL --retry 3 -o /tmp/g/g.tgz "https://github.com/go-gost/gost/releases/download/v${v}/gost_${v}_linux_${a}.tar.gz"; \
    echo "$h  /tmp/g/g.tgz" | sha256sum -c -; \
    tar -xzf /tmp/g/g.tgz -C /tmp/g gost; install -m 755 /tmp/g/gost /usr/local/bin/gost; mv /tmp/g/g.tgz /opt/gost.tgz; rm -rf /tmp/g
CMD ["bash"]
