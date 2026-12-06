#!/bin/bash
# ---------------------------------------------------------------------------
# supervise.sh —— 守护 guest sshd / cloudflared / 你的常驻服务
#
# 常驻服务来源（两个都支持，可同时用）：
#   1) 目录扫描：$VOLUME_DIR/services/*.sh（默认 /data/services）
#      —— 丢一个 .sh 进去就自动跑，按文件名排序，加了就生效（下次启动/重部署）
#      —— 文件名以 _ 开头的会被忽略（用来放示例/临时禁用）
#   2) 环境变量：GUEST_SERVICES="名字=命令;名字2=命令2"
#
# 所有服务都在 guest（proot）里跑，日志带 [svc:名字] 前缀，崩溃自动退避重启。
# ---------------------------------------------------------------------------
set -u
: "${GUEST_DIR:=/data/rootfs}"
: "${VOLUME_DIR:=/data}"
: "${SSH_PORT:=22}"
: "${CF_TUNNEL_TOKEN:=}"
: "${SERVICES_DIR:=$VOLUME_DIR/services}"
: "${GUEST_SERVICES:=}"

log() { echo "[supervise] $*"; }

# 把宿主路径映射成 guest 内路径（guest 里卷固定挂在 /data）
guest_path() {
  case "$1" in
    "$VOLUME_DIR"/*) printf '/data/%s' "${1#"$VOLUME_DIR"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# ---------------------------------------------------------------------------
# 单个服务的守护循环
# ---------------------------------------------------------------------------
svc_loop() {
  local name="$1" cmd="$2" backoff=1 rc
  while :; do
    log "svc:$name 启动（backoff=${backoff}s）"
    /usr/local/bin/guest-run /bin/sh -c "$cmd" 2>&1 | sed -u "s/^/[svc:$name] /"
    rc=${PIPESTATUS[0]}
    log "svc:$name 退出 rc=$rc，${backoff}s 后重启"
    sleep "$backoff"
    backoff=$((backoff * 2))
    [ "$backoff" -gt 60 ] && backoff=60
  done
}

# ---------------------------------------------------------------------------
# 发现服务：目录里的 *.sh + 环境变量里的条目
# ---------------------------------------------------------------------------
start_services() {
  local count=0 f base gpath

  if [ -d "$SERVICES_DIR" ]; then
    while IFS= read -r f; do
      [ -z "$f" ] && continue
      base=$(basename "$f")
      case "$base" in _*|.*) continue ;; esac
      gpath=$(guest_path "$f")
      log "发现服务文件: $gpath"
      svc_loop "${base%.sh}" "/bin/sh $gpath" &
      count=$((count + 1))
    done < <(find "$SERVICES_DIR" -maxdepth 1 -type f -name '*.sh' 2>/dev/null | sort)
  else
    mkdir -p "$SERVICES_DIR" 2>/dev/null || true
  fi

  if [ -n "$GUEST_SERVICES" ]; then
    local item name cmd
    IFS=';' read -ra items <<< "$GUEST_SERVICES"
    for item in "${items[@]}"; do
      [ -z "$item" ] && continue
      name="${item%%=*}"
      cmd="${item#*=}"
      [ "$name" = "$item" ] && { log "GUEST_SERVICES 条目缺少 '='，跳过: $item"; continue; }
      log "环境变量服务: $name"
      svc_loop "$name" "$cmd" &
      count=$((count + 1))
    done
  fi

  log "常驻服务共 $count 个（目录: $SERVICES_DIR）"
}

# ---------------------------------------------------------------------------
# cloudflared
# ---------------------------------------------------------------------------
tunnel_loop() {
  local backoff=3 rc
  while :; do
    log "启动 cloudflared（backoff=${backoff}s）"
    cloudflared --no-autoupdate tunnel --loglevel info run --token "$CF_TUNNEL_TOKEN" 2>&1
    rc=$?
    log "cloudflared 退出 rc=$rc，${backoff}s 后重试"
    sleep "$backoff"
    backoff=$((backoff * 2))
    [ "$backoff" -gt 60 ] && backoff=60
  done
}

# ---------------------------------------------------------------------------
# guest sshd（主进程）
# ---------------------------------------------------------------------------
sshd_loop() {
  local fails=0 rc
  while :; do
    log "启动 guest sshd on :$SSH_PORT"
    /usr/local/bin/guest-run /usr/sbin/sshd -D -e -p "$SSH_PORT" 2>&1
    rc=$?
    fails=$((fails + 1))
    log "guest sshd 退出 rc=$rc（连续失败 $fails 次）"
    sleep 2
    if [ "$fails" -ge 5 ]; then
      log "sshd 连续失败 5 次，退出容器让平台重启"
      exit 1
    fi
  done
}

start_services

if [ -n "$CF_TUNNEL_TOKEN" ]; then
  tunnel_loop &
else
  log "未提供 CF_TUNNEL_TOKEN，tunnel 不启动（SSH 需走平台端口/exec）"
fi

# sshd 是主进程：它退出（连续失败 5 次）→ 容器退出，交给平台重启
sshd_loop
exit 1
