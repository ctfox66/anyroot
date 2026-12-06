#!/bin/bash
# ---------------------------------------------------------------------------
# supervise.sh —— 守护 guest sshd / cloudflared / /data/services 里的常驻服务
#
# 常驻服务：$VOLUME_DIR/services/*.sh（默认 /data/services）
#   · 目录被持续监视（默认每 5 秒），增删改**不需要重启容器**
#   · 新增 .sh     → 立刻拉起
#   · 修改 .sh     → 自动重启该服务
#   · 删除/改名 _* → 立刻停止
#   · 按文件名排序启动；`_` 或 `.` 开头的忽略
#   · 必须是前台程序；崩溃自动退避重启（1s→2s…→60s）
#
# 端口：
#   · $SSH_PORT   guest sshd
#   · $HTTP_PORT  宿主层 nginx（默认 ${PORT:-80}，设 off 关闭）—— 平台端口探测要它
# ---------------------------------------------------------------------------
set -u
: "${GUEST_DIR:=/data/rootfs}"
: "${VOLUME_DIR:=/data}"
: "${SSH_PORT:=22}"
: "${CF_TUNNEL_TOKEN:=}"
: "${SERVICES_DIR:=$VOLUME_DIR/services}"
: "${SERVICES_POLL:=5}"
: "${SERVICES_SETTLE:=2}"   # 防抖：文件 mtime 距今需超过这么多秒才动作
# 平台端口探测：默认继承 $PORT（Render 注入 10000），否则退到 80；设 off 关闭
: "${HTTP_PORT:=${PORT:-80}}"
case "${HTTP_PORT}" in off|OFF|none|0) HTTP_PORT="" ;; esac

log() { echo "[supervise] $*"; }

# 宿主路径 → guest 内路径（卷在 guest 里固定挂到 /data）
guest_path() {
  case "$1" in
    "$VOLUME_DIR"/*) printf '/data/%s' "${1#"$VOLUME_DIR"/}" ;;
    *) printf '%s' "$1" ;;
  esac
}

declare -A SVC_PID=()    # 名字 -> svc_loop 的 PID
declare -A SVC_MTIME=()  # 名字 -> 脚本 mtime
declare -A SVC_STOP=()   # 名字 -> 1 表示正在停止

# ---------------------------------------------------------------------------
# 单个服务的守护循环
# ---------------------------------------------------------------------------
svc_loop() {
  local name="$1" cmd="$2" backoff=1 rc
  while :; do
    [ -n "${SVC_STOP[$name]:-}" ] && { log "svc:$name 已停止"; return 0; }
    log "svc:$name 启动"
    /usr/local/bin/guest-run /bin/sh -c "$cmd" 2>&1 | sed -u "s/^/[svc:$name] /"
    rc=${PIPESTATUS[0]}
    [ -n "${SVC_STOP[$name]:-}" ] && { log "svc:$name 已停止"; return 0; }
    log "svc:$name 退出 rc=$rc，${backoff}s 后重启"
    sleep "$backoff"
    backoff=$((backoff * 2))
    [ "$backoff" -gt 60 ] && backoff=60
  done
}

start_svc() {
  local name="$1" f="$2" gpath mtime
  gpath=$(guest_path "$f")
  mtime=$(stat -c %Y "$f" 2>/dev/null || echo 0)
  unset 'SVC_STOP[$name]' 2>/dev/null || true
  SVC_MTIME[$name]="$mtime"
  svc_loop "$name" "/bin/sh $gpath" &
  SVC_PID[$name]=$!
  log "svc:$name 已在后台拉起（$gpath，PID ${SVC_PID[$name]}）"
}

stop_svc() {
  local name="$1"
  SVC_STOP[$name]=1
  # 1) 先停守护循环，避免边杀边被拉起
  if [ -n "${SVC_PID[$name]:-}" ]; then
    kill "${SVC_PID[$name]}" 2>/dev/null || true
  fi

  # 2) 按命令行清理实例（proot 是 ptrace tracer，必须连同内部 shell 一起杀干净）
  if command -v pkill >/dev/null 2>&1; then
    pkill -f "/data/services/$name.sh" 2>/dev/null || true
    pkill -f "$SERVICES_DIR/$name.sh" 2>/dev/null || true
    local i=0
    while [ $i -lt 3 ]; do
      pgrep -f "/data/services/$name.sh" >/dev/null 2>&1 || break
      pkill -9 -f "/data/services/$name.sh" 2>/dev/null || true
      sleep 1
      i=$((i + 1))
    done
  fi

  unset 'SVC_PID[$name]' 'SVC_MTIME[$name]'
  log "svc:$name 已停止并移除"
}

# ---------------------------------------------------------------------------
# 目录对账：新增→拉起，变更→重启，删除→停止
# ---------------------------------------------------------------------------
reconcile() {
  local f base name mtime
  mkdir -p "$SERVICES_DIR" 2>/dev/null || true

  while IFS= read -r f; do
    [ -z "$f" ] && continue
    base=$(basename "$f")
    case "$base" in _*|.*) continue ;; esac
    name="${base%.sh}"
    mtime=$(stat -c %Y "$f" 2>/dev/null || echo 0)
    # 防抖：文件刚被写入（保存中）就先不动，等下一个周期
    if [ $(( $(date +%s) - mtime )) -lt "$SERVICES_SETTLE" ]; then
      continue
    fi
    if [ -z "${SVC_PID[$name]:-}" ]; then
      start_svc "$name" "$f"
    elif [ "${SVC_MTIME[$name]:-0}" != "$mtime" ]; then
      log "svc:$name 脚本有变更，重启"
      stop_svc "$name"
      start_svc "$name" "$f"
    fi
  done < <(find "$SERVICES_DIR" -maxdepth 1 -type f -name '*.sh' 2>/dev/null | sort)

  for name in "${!SVC_PID[@]}"; do
    [ -f "$SERVICES_DIR/$name.sh" ] || stop_svc "$name"
  done
}

watch_services() {
  reconcile
  while :; do
    sleep "$SERVICES_POLL"
    reconcile
  done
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
# 宿主层 nginx：平台（Render 等）要求 web service 先绑一个 HTTP 端口
#   guest 里跑的应用不受影响；这里只负责探活 + 静态托管 $VOLUME_DIR/www
# ---------------------------------------------------------------------------
nginx_loop() {
  local port="$1" backoff=2 rc conf=/tmp/anyroot-nginx.conf
  mkdir -p "$VOLUME_DIR/www" /tmp/anyroot-nginx
  if [ ! -f "$VOLUME_DIR/www/index.html" ]; then
    printf 'anyroot ok — guest sshd on :%s\n' "$SSH_PORT" > "$VOLUME_DIR/www/index.html"
  fi
  sed -e "s|__PORT__|$port|g" -e "s|__WWW__|$VOLUME_DIR/www|g" /opt/nginx.conf > "$conf"
  while :; do
    log "启动 nginx on 0.0.0.0:$port（root=$VOLUME_DIR/www）"
    nginx -c "$conf" 2>&1
    rc=$?
    log "nginx 退出 rc=$rc，${backoff}s 后重试"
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

watch_services &

if [ -n "$HTTP_PORT" ]; then
  nginx_loop "$HTTP_PORT" &
else
  log "HTTP_PORT=off，不起 nginx"
fi

if [ -n "$CF_TUNNEL_TOKEN" ]; then
  tunnel_loop &
else
  log "未提供 CF_TUNNEL_TOKEN，tunnel 不启动（SSH 需走平台端口/exec）"
fi

log "监视服务目录: $SERVICES_DIR（每 ${SERVICES_POLL}s 检查一次，增删改即时生效）"

# sshd 是主进程：它退出（连续失败 5 次）→ 容器退出，交给平台重启
sshd_loop
exit 1
