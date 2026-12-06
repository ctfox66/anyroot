#!/bin/bash
# ---------------------------------------------------------------------------
# entrypoint.sh —— 引导 guest 到持久卷，然后交给 supervise.sh
#   1. 校验卷可写（不可写/未挂载直接报错，避免把数据写进临时层）
#   2. 首次启动：解包镜像内 /opt/guest-rootfs.tar.gz 到 $GUEST_DIR
#   3. 幂等修好 SSH 材料：host key（持久→指纹稳定）、authorized_keys
#   4. /root → /data/home（卷内），RESET_ROOTFS 也不会丢家目录
# ---------------------------------------------------------------------------
set -euo pipefail

VOLUME_DIR="${VOLUME_DIR:-/data}"
GUEST_DIR="${GUEST_DIR:-$VOLUME_DIR/rootfs}"
GUEST_HOME="$VOLUME_DIR/home"
WORKSPACE="$VOLUME_DIR/workspace"
SSH_PORT="${SSH_PORT:-22}"
HTTP_PORT="${HTTP_PORT:-}"
RESET_ROOTFS="${RESET_ROOTFS:-0}"
GUEST_TARBALL="${GUEST_TARBALL:-/opt/guest-rootfs.tar.gz}"
SSH_AUTHORIZED_KEYS="${SSH_AUTHORIZED_KEYS:-}"
AUTHORIZED_KEYS_FILE="${AUTHORIZED_KEYS_FILE:-}"

log() { echo "[entrypoint] $*"; }
die() { echo "[entrypoint][FATAL] $*" >&2; exit 1; }

# guest-run / supervise.sh 作为独立进程运行，必须导出
export VOLUME_DIR GUEST_DIR SSH_PORT HTTP_PORT

mkdir -p "$VOLUME_DIR" || die "无法创建 $VOLUME_DIR"

# ---- 1. 卷校验 ------------------------------------------------------------
touch "$VOLUME_DIR/.write-test" 2>/dev/null || die "$VOLUME_DIR 不可写（检查卷是否挂载、权限是否正确）"
rm -f "$VOLUME_DIR/.write-test"

if [ "$(stat -c %d "$VOLUME_DIR")" = "$(stat -c %d /)" ]; then
  log "警告: $VOLUME_DIR 与根文件系统同一设备，看起来不是挂载卷 —— 数据会在重建时丢失！"
fi

mkdir -p "$GUEST_HOME" "$WORKSPACE"
chmod 700 "$GUEST_HOME"

# ---- 2. guest rootfs 解包 / 重置 ------------------------------------------
if [ "$RESET_ROOTFS" = "1" ]; then
  log "RESET_ROOTFS=1 → 删除 $GUEST_DIR（$GUEST_HOME 与 $WORKSPACE 不受影响）"
  rm -rf "$GUEST_DIR"
fi

if [ ! -f "$GUEST_DIR/etc/os-release" ]; then
  log "首次启动：解包 rootfs（$GUEST_TARBALL）到 $GUEST_DIR"
  [ -f "$GUEST_TARBALL" ] || die "找不到 guest rootfs 包: $GUEST_TARBALL"
  mkdir -p "$GUEST_DIR"
  # 跳过 /dev 设备节点：非特权容器（无 CAP_MKNOD）里 mknod 会直接中止解包；
  # guest-run 已用 `-b /dev` 把宿主 /dev 绑进 guest，rootfs 里的节点用不上
  tar xzf "$GUEST_TARBALL" -C "$GUEST_DIR" --exclude='./dev/*' --exclude='dev/*'
  cp -f /opt/guest-rootfs.version "$VOLUME_DIR/.guest-version" 2>/dev/null || true
  log "解包完成: $(cat "$GUEST_DIR/etc/alpine-release" 2>/dev/null || echo unknown)"
else
  log "已有 guest: $(cat "$GUEST_DIR/etc/alpine-release" 2>/dev/null || echo unknown)（$GUEST_DIR）"
fi

# ---- 3. /root → /data/home（软链，宿主机视角） ----------------------------
if [ ! -L "$GUEST_DIR/root" ]; then
  cp -a "$GUEST_DIR/root/." "$GUEST_HOME/" 2>/dev/null || true
  rm -rf "$GUEST_DIR/root"
  ln -s /data/home "$GUEST_DIR/root"
  log "/root -> /data/home"
fi
mkdir -p "$GUEST_HOME/.ssh"
chmod 700 "$GUEST_HOME/.ssh"

# ---- 4. SSH 材料（幂等） --------------------------------------------------
mkdir -p "$GUEST_DIR/run/sshd"

# ---- 3.5 常驻服务目录（丢 .sh 进去就会在启动时自动运行） -------------------
mkdir -p "$VOLUME_DIR/services" "$VOLUME_DIR/workspace" "$VOLUME_DIR/tmp"
if [ ! -f "$VOLUME_DIR/services/_example.sh" ]; then
  cat > "$VOLUME_DIR/services/_example.sh" <<'EXAMPLE'
#!/bin/sh
# 把本文件改名成 xxx.sh（去掉下划线），几秒内就会自动运行，无需重启容器。
# 文件名以 _ 开头的会被忽略，可用来放示例或临时禁用。
# 约定：必须是**前台**程序（不要自己 fork 到后台）。
while true; do
  echo "hello from $(date -Iseconds)"
  sleep 60
done
EXAMPLE
  chmod 644 "$VOLUME_DIR/services/_example.sh"
  log "已创建示例 $VOLUME_DIR/services/_example.sh（改名为 xxx.sh 即可启用）"
fi

mkdir -p "$VOLUME_DIR/ssh"
chmod 700 "$VOLUME_DIR/ssh"
if [ ! -f "$VOLUME_DIR/ssh/ssh_host_ed25519_key" ]; then
  log "生成 SSH host key 到 $VOLUME_DIR/ssh（重建/重置后指纹不变）"
  /usr/local/bin/guest-run ssh-keygen -q -t ed25519 -N "" -C "anyroot" -f /data/ssh/ssh_host_ed25519_key
fi
if [ ! -f "$VOLUME_DIR/ssh/ssh_host_rsa_key" ]; then
  /usr/local/bin/guest-run ssh-keygen -q -t rsa -b 3072 -N "" -C "anyroot" -f /data/ssh/ssh_host_rsa_key
fi
chmod 600 "$VOLUME_DIR"/ssh/ssh_host_*_key

# ---- 3.6 登录横幅 + 使用须知（都在卷上，重建不覆盖自定义） ---------------
# motd：镜像升级时刷新；如果用户自己改过（内容不等于上次安装的），就尊重自定义不再覆盖
MOTD_LAST="$VOLUME_DIR/.motd.last"
if [ -f /opt/motd ]; then
  motd_new=$(sha256sum /opt/motd | cut -d' ' -f1)
  motd_cur=""
  [ -f "$GUEST_DIR/etc/motd" ] && motd_cur=$(sha256sum "$GUEST_DIR/etc/motd" | cut -d' ' -f1)
  motd_last=$(cat "$MOTD_LAST" 2>/dev/null || true)
  if [ ! -f "$MOTD_LAST" ] || [ -z "$motd_cur" ] || [ "$motd_cur" = "$motd_last" ]; then
    if [ "$motd_cur" != "$motd_new" ]; then
      cp -f /opt/motd "$GUEST_DIR/etc/motd"
      log "已更新 /etc/motd（提示：详见 /root/readme.md）"
    fi
    printf '%s\n' "$motd_new" > "$MOTD_LAST"
  else
    log "/etc/motd 已被自定义，跳过更新"
  fi
fi
# readme：首次写入；镜像升级时刷新；用户自己改过的就保留不动
README_LAST="$VOLUME_DIR/.readme.last"
if [ -f /opt/ai-readme.md ]; then
  rd_new=$(sha256sum /opt/ai-readme.md | cut -d' ' -f1)
  rd_cur=""
  [ -f "$GUEST_HOME/readme.md" ] && rd_cur=$(sha256sum "$GUEST_HOME/readme.md" | cut -d' ' -f1)
  rd_last=$(cat "$README_LAST" 2>/dev/null || true)
  if [ ! -f "$README_LAST" ] || [ -z "$rd_cur" ] || [ "$rd_cur" = "$rd_last" ]; then
    if [ "$rd_cur" != "$rd_new" ]; then
      cp -f /opt/ai-readme.md "$GUEST_HOME/readme.md"
      chmod 644 "$GUEST_HOME/readme.md"
      log "已写入/更新使用须知 $GUEST_HOME/readme.md"
    fi
    printf '%s\n' "$rd_new" > "$README_LAST"
  else
    log "$GUEST_HOME/readme.md 已被自定义，跳过更新"
  fi
fi

AUTH="$GUEST_HOME/.ssh/authorized_keys"
touch "$AUTH"; chmod 600 "$AUTH"

# 4.0 镜像内置的默认公钥（构建时 /opt/authorized_keys.default）
if [ -f /opt/authorized_keys.default ]; then
  cat /opt/authorized_keys.default >> "$AUTH"
fi

# 4.1 环境变量里的公钥（用 \n 分隔或直接换行都行）
if [ -n "$SSH_AUTHORIZED_KEYS" ]; then
  printf '%s\n' "$SSH_AUTHORIZED_KEYS" | sed 's/\\n/\n/g' | grep -E '^(ssh-|ecdsa-|sk-)' >> "$AUTH" || true
fi
# 4.2 挂载的文件
if [ -n "$AUTHORIZED_KEYS_FILE" ] && [ -f "$AUTHORIZED_KEYS_FILE" ]; then
  cat "$AUTHORIZED_KEYS_FILE" >> "$AUTH"
fi

# 4.3 去重（保留顺序）
if [ -s "$AUTH" ]; then
  awk 'NF && !seen[$0]++' "$AUTH" > "$AUTH.tmp" && mv "$AUTH.tmp" "$AUTH"
  chmod 600 "$AUTH"
  log "authorized_keys: $(grep -c . "$AUTH") 条"
else
  log "警告: authorized_keys 为空，无法通过 SSH 登录（设置 SSH_AUTHORIZED_KEYS 或 AUTHORIZED_KEYS_FILE）"
fi

# ---- 5. 交给 supervisor ---------------------------------------------------
export VOLUME_DIR GUEST_DIR SSH_PORT HTTP_PORT
log "guest 就绪（$(du -sh "$GUEST_DIR" 2>/dev/null | cut -f1)），卷 $(df -h "$VOLUME_DIR" | awk 'NR==2{print $4}') 可用"
exec /usr/local/bin/supervise.sh
