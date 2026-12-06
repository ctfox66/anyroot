# ---------------------------------------------------------------------------
# anyroot —— 把完整 Linux 用户空间放进持久卷，容器怎么重建都不丢
#   宿主层: alpine + proot + cloudflared（无状态）
#   guest : Alpine rootfs，构建期打好包，首次启动解包到卷
# ---------------------------------------------------------------------------

ARG GUEST_RELEASE=3.21
ARG GUEST_PACKAGES="alpine-base openssh bash curl git ca-certificates tzdata less nano"
ARG CLOUDFLARED_VERSION=2026.12.0

# ---------------------------- stage 1: guest -------------------------------
FROM alpine:${GUEST_RELEASE} AS guest
ARG GUEST_RELEASE
ARG GUEST_PACKAGES

# 注意两个坑：
#  1. apk 的 -p/--root 会读目标 root 的 /etc/apk/repositories，空 root 里没有 → 必须显式 --repository
#  2. --initdb 的空 root 里没有签名公钥 → 必须先把宿主的 /etc/apk/keys 拷进去，否则 UNTRUSTED signature
RUN mkdir -p /guest/etc/apk/keys \
 && cp -a /etc/apk/keys/. /guest/etc/apk/keys/ \
 && apk add --no-cache --initdb -p /guest -U \
      --repositories-file /dev/null \
      --repository "https://dl-cdn.alpinelinux.org/alpine/v${GUEST_RELEASE}/main" \
      --repository "https://dl-cdn.alpinelinux.org/alpine/v${GUEST_RELEASE}/community" \
      ${GUEST_PACKAGES} \
 && printf 'https://dl-cdn.alpinelinux.org/alpine/v%s/main\nhttps://dl-cdn.alpinelinux.org/alpine/v%s/community\n' \
      "${GUEST_RELEASE}" "${GUEST_RELEASE}" > /guest/etc/apk/repositories \
 && mkdir -p /guest/dev /guest/proc /guest/sys /guest/run/sshd /guest/root/.ssh /guest/home \
 && chmod 700 /guest/root/.ssh \
 && rm -rf /guest/var/cache/apk/*

COPY guest/sshd_config /guest/etc/ssh/sshd_config
COPY guest/motd /guest/etc/motd
# 打包时排除 /dev 设备节点：非特权容器（无 CAP_MKNOD）解包时 mknod 会失败中止；
# 运行时 guest-run 已用 `-b /dev` 把宿主 /dev 绑进 guest，rootfs 里的节点本来也用不上
RUN printf 'nameserver 1.1.1.1\nnameserver 8.8.8.8\n' > /guest/etc/resolv.conf \
 && ln -snf /usr/share/zoneinfo/Asia/Shanghai /guest/etc/localtime \
 && echo "Asia/Shanghai" > /guest/etc/timezone \
 && tar czf /guest-rootfs.tar.gz -C /guest --exclude='./dev/*' . \
 && ls -lh /guest-rootfs.tar.gz

# ---------------------------- stage 2: host --------------------------------
# 宿主层用 Debian slim：Alpine 仓库里没有 proot（v3.21 community 已无此包），
# 而 Debian/Ubuntu 的 apt 一直有 proot，amd64/arm64 都能装。
FROM debian:bookworm-slim
ARG CLOUDFLARED_VERSION
ARG TARGETARCH

RUN apt-get update \
 && apt-get install -y --no-install-recommends \
      proot procps ca-certificates curl tini bash tzdata socat \
 && rm -rf /var/lib/apt/lists/* \
 && case "${TARGETARCH:-amd64}" in \
      amd64) CF=cloudflared-linux-amd64 ;; \
      arm64) CF=cloudflared-linux-arm64 ;; \
      *) echo "unsupported arch ${TARGETARCH}" && exit 1 ;; \
    esac \
 && curl -fsSL -o /usr/local/bin/cloudflared \
      "https://github.com/cloudflare/cloudflared/releases/download/${CLOUDFLARED_VERSION}/${CF}" \
 && chmod +x /usr/local/bin/cloudflared \
 && cloudflared --version

COPY --from=guest /guest-rootfs.tar.gz /opt/guest-rootfs.tar.gz
COPY --from=guest /etc/alpine-release /opt/guest-rootfs.version
COPY guest/authorized_keys /opt/authorized_keys.default
COPY guest/motd /opt/motd
COPY guest/ai-readme.md /opt/ai-readme.md
COPY entrypoint.sh supervise.sh guest-run guest-shell healthd health-reply /usr/local/bin/
RUN chmod +x /usr/local/bin/entrypoint.sh /usr/local/bin/supervise.sh \
             /usr/local/bin/guest-run /usr/local/bin/guest-shell \
             /usr/local/bin/healthd /usr/local/bin/health-reply \
 && echo "${CLOUDFLARED_VERSION}" > /opt/CLOUDFLARED_VERSION

ENV VOLUME_DIR=/data \
    GUEST_DIR=/data/rootfs \
    SSH_PORT=22 \
    HTTP_PORT="" \
    RESET_ROOTFS=0

EXPOSE 22
VOLUME ["/data"]

ENTRYPOINT ["/usr/bin/tini","--","/usr/local/bin/entrypoint.sh"]
