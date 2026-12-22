# syntax=docker/dockerfile:1.7

FROM cloudflare/cloudflared:latest AS cloudflared
FROM wewelove/cornerstone:v72 AS cornerstone

FROM ubuntu:22.04

ENV DEBIAN_FRONTEND=noninteractive \
    TZ=Asia/Shanghai \
    LANG=zh_CN.UTF-8 \
    LANGUAGE=zh_CN:zh \
    LC_ALL=zh_CN.UTF-8

RUN apt-get update \
    && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        locales \
        mariadb-client \
        mariadb-server \
        net-tools \
        nginx-light \
        procps \
        tzdata \
    && locale-gen zh_CN.UTF-8 \
    && rm -rf /var/lib/apt/lists/*

COPY --from=cornerstone /cshome /cshome
COPY --from=cloudflared /usr/local/bin/cloudflared /usr/local/bin/cloudflared
COPY rootfs/ /

RUN chmod 0755 /usr/local/bin/entrypoint.sh \
        /cshome/jazmin_server_jdk10/cornerstone \
        /cshome/jazmin_server_jdk10/restartall.sh \
        /cshome/jazmin_server_jdk10/writecof.sh \
        /cshome/jazmin_server_jdk10/jazmin \
    && mkdir -p /data/cornerstone/run \
    && chmod 0777 /data/cornerstone/run

EXPOSE 8080

HEALTHCHECK --interval=30s --timeout=5s --start-period=180s --retries=3 \
    CMD curl -fsS -o /dev/null http://127.0.0.1:8080/ || exit 1

ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
