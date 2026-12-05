#!/bin/bash
# ---------------------------------------------------------------------------
# supervise.sh —— 守护 guest sshd 和 cloudflared（tunnel 模式）
#   · sshd 挂了 → 重启；连续失败 5 次 → 容器退出（交给平台重启）
#   · cloudflared 挂了 → 指数退避重启，永不放弃
# ---------------------------------------------------------------------------
set -u
: "${GUEST_DIR:=/data/rootfs}"
: "${VOLUME_DIR:=/data}"
: "${SSH_PORT:=22}"
: "${CF_TUNNEL_TOKEN:=}"

log() { echo "[supervise] $*"; }

sshd_loop() {
  fails=0
  while :; do
    log "starting guest sshd on :$SSH_PORT"
    /usr/local/bin/guest-run /usr/sbin/sshd -D -e -p "$SSH_PORT" 2>&1
    rc=$?
    fails=$((fails + 1))
    log "guest sshd exited rc=$rc (连续失败 $fails 次)"
    sleep 2
    if [ "$fails" -ge 5 ]; then
      log "sshd 连续失败 5 次，退出容器让平台重启"
      exit 1
    fi
  done
}

tunnel_loop() {
  if [ -z "$CF_TUNNEL_TOKEN" ]; then
    log "未提供 CF_TUNNEL_TOKEN，tunnel 不启动（SSH 需走平台端口/exec）"
    return 0
  fi
  backoff=3
  while :; do
    log "starting cloudflared tunnel (backoff=${backoff}s)"
    cloudflared --no-autoupdate tunnel --loglevel info run --token "$CF_TUNNEL_TOKEN" 2>&1
    rc=$?
    log "cloudflared exited rc=$rc，${backoff}s 后重试"
    sleep "$backoff"
    backoff=$((backoff * 2))
    [ "$backoff" -gt 60 ] && backoff=60
  done
}

if [ -n "$CF_TUNNEL_TOKEN" ]; then
  tunnel_loop &
fi

# sshd 是主进程：它退出（连续失败 5 次）→ 容器退出，交给平台重启
sshd_loop
exit 1
