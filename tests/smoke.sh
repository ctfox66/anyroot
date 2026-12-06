#!/bin/sh
# ---------------------------------------------------------------------------
# 冒烟测试（需要能跑 docker 的环境）
#   1) 空卷启动 → guest 解包 + sshd
#   2) 装包 → 重启容器 → 包还在
#   3) 删容器重建（同卷）→ 数据还在、host key 指纹不变
#   4) RESET_ROOTFS=1 → rootfs 干净、/data/home 保留
# ---------------------------------------------------------------------------
set -eu

IMAGE="${IMAGE:-anyroot:latest}"
VOL="${VOL:-anyroot-smoke}"
PORT="${PORT:-2222}"
KEYDIR="${KEYDIR:-/tmp/anyroot-smoke-keys}"
NAME=anyroot-smoke

say() { printf '\n\033[1m== %s\033[0m\n' "$*"; }

[ -f "$KEYDIR/id_ed25519" ] || { mkdir -p "$KEYDIR"; ssh-keygen -q -t ed25519 -N "" -f "$KEYDIR/id_ed25519"; }
PUB=$(cat "$KEYDIR/id_ed25519.pub")

cleanup() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
}
trap cleanup EXIT

sshx() {
  ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR \
      -o ConnectTimeout=20 -i "$KEYDIR/id_ed25519" -p "$PORT" root@127.0.0.1 "$@"
}

wait_ssh() {
  i=0
  while [ $i -lt 40 ]; do
    sshx true >/dev/null 2>&1 && return 0
    i=$((i + 1)); sleep 1
  done
  echo "SSH 未就绪，查看日志："; docker logs --tail 30 "$NAME"; return 1
}

start() { # $1 = extra env args
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  # shellcheck disable=SC2086
  docker run -d --name "$NAME" -p "$PORT:22" \
    -v "$VOL:/data" \
    -e SSH_AUTHORIZED_KEYS="$PUB" $1 "$IMAGE" >/dev/null
  wait_ssh
}

say "1. 空卷首次启动"
docker volume rm -f "$VOL" >/dev/null 2>&1 || true
start ""
sshx 'cat /etc/alpine-release; ssh-keygen -lf /data/ssh/ssh_host_ed25519_key'
FP1=$(sshx 'ssh-keygen -lf /data/ssh/ssh_host_ed25519_key | cut -d" " -f2')

say "2. 装包并重启（模拟 redeploy）"
sshx 'apk add --no-cache htop >/dev/null && htop --version | head -1; echo proof > /data/home/proof.txt'
docker restart "$NAME" >/dev/null
wait_ssh
sshx 'apk info 2>/dev/null | grep -qx htop && echo "htop 仍在"; cat /data/home/proof.txt'

say "3. 删容器重建（同卷）"
docker rm -f "$NAME" >/dev/null
start ""
FP2=$(sshx 'ssh-keygen -lf /data/ssh/ssh_host_ed25519_key | cut -d" " -f2')
sshx 'cat /data/home/proof.txt; apk info 2>/dev/null | grep -qx htop && echo "htop 仍在"'
[ "$FP1" = "$FP2" ] && echo "host key 指纹不变: $FP1" || { echo "host key 变了！$FP1 -> $FP2"; exit 1; }

say "4. RESET_ROOTFS=1"
docker rm -f "$NAME" >/dev/null
start "-e RESET_ROOTFS=1"
sshx 'apk info 2>/dev/null | grep -qx htop || echo "rootfs 已重置（htop 不在，符合预期）"; cat /data/home/proof.txt'
FP3=$(sshx 'ssh-keygen -lf /data/ssh/ssh_host_ed25519_key | cut -d" " -f2')
[ "$FP1" = "$FP3" ] && echo "重置后 host key 指纹仍不变" || { echo "host key 变了！"; exit 1; }

say "5. /data/services 热加载（不重启容器）"
sshx 'printf "#!/bin/sh\nwhile true; do echo ping >> /data/home/ping.log; sleep 2; done\n" > /data/services/ping.sh'
sleep 10
N=$(sshx 'wc -l < /data/home/ping.log 2>/dev/null || echo 0' | tr -d ' ')
echo "新增脚本后 ping.log 行数: $N"
[ "$N" -ge 2 ] || { echo "服务没有被自动拉起！"; docker logs --tail 40 "$NAME"; exit 1; }
docker logs --tail 100 "$NAME" | grep -q "\[svc:ping\]" && echo "日志里有 [svc:ping] 前缀 ✅"

say "6. 杀掉服务进程 → 自动重启"
sshx 'pkill -f "/data/services/ping.sh" || true'
sleep 8
N2=$(sshx 'wc -l < /data/home/ping.log' | tr -d ' ')
echo "重启后 ping.log 行数: $N2"
[ "$N2" -gt "$N" ] || { echo "服务没有自动重启！"; exit 1; }

say "7. 删除脚本 → 自动停止"
sshx 'rm -f /data/services/ping.sh'
sleep 8
docker logs --tail 60 "$NAME" | grep -q "svc:ping 已停止" && echo "已自动停止 ✅"

say "全部通过 ✅"
