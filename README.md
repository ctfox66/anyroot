# anyroot

把**完整 Linux 用户空间**放进持久卷，容器怎么重建都不丢 —— 通过 Cloudflare Tunnel 直连 SSH，不需要开放任何入站端口、不需要任何特权。

```
你的设备 ──► Cloudflare 边缘 ──► cloudflared（容器内，出站 443）
                                      └─► 127.0.0.1:22 ──► proot guest sshd（/data/rootfs）
```

- 镜像 = `debian:bookworm-slim` 宿主层（proot + cloudflared + tini），**无状态**，随便重建（guest 是 Alpine）
- guest rootfs **构建期就打好包**，首次启动只做解压（3–8 秒，不联网）
- 卷上唯一真相：`/data/rootfs`（发行版）、`/data/home`（家目录）、`/data/workspace`、`/data/ssh`（host key）

## 快速开始

```bash
# 1. 构建（或直接用 CI 产物）
make build                       # 或 make buildx（amd64+arm64）

# 2. 跑起来（用 Cloudflare Tunnel）
docker run -d --name box \
  -v boxdata:/data \
  -e CF_TUNNEL_TOKEN=<tunnel-token> \
  -e SSH_AUTHORIZED_KEYS="$(cat ~/.ssh/id_ed25519.pub)" \
  ghcr.io/ctfox66/anyroot:latest

# 3. 本地验证（不带 tunnel 也能用，直接映射端口）
docker run -d --name box -p 2222:22 -v boxdata:/data \
  -e SSH_AUTHORIZED_KEYS="$(cat ~/.ssh/id_ed25519.pub)" ghcr.io/ctfox66/anyroot:latest
ssh -p 2222 root@127.0.0.1
```

## 镜像与 CI

- 仓库：`github.com/ctfox66/anyroot`（public，默认分支 `main`）
- CI：`.github/workflows/build.yml` → buildx 构建 `linux/amd64,linux/arm64`，推 `ghcr.io/ctfox66/anyroot:{latest,sha-xxxx}`
- 镜像包已设为 **public**，可被 Railway / 任何平台匿名拉取

## 当前线上实例（Railway + Cloudflare Tunnel）

| 项 | 值 |
|---|---|
| Railway 项目 | `anyroot` `7291b4f1-3d86-4a51-ab4d-096114c6897a` |
| 服务 | `anyroot` `aa3c82a5-42b9-4f54-bb5f-26a9ce971723`（镜像 `ghcr.io/ctfox66/anyroot:latest`） |
| 卷 | `anyroot-volume` → `/data`，asia-southeast1（433 MB 可用） |
| 限额 | 0.4 GB 内存 / 0.5 vCPU，Free 档强制 `sleepApplication=true` |
| 入站端口 | **无**（TCP Proxy 已删除，只走 Tunnel） |
| Cloudflare tunnel | `railway-anyroot` `557b8a99-a06d-413f-93ba-bc34e18a2db3`，healthy，ingress：`ssh-anyroot.ctfox.qzz.io → ssh://localhost:22` |
| token | 只存在于 Railway 变量 `CF_TUNNEL_TOKEN` |

连接方式（客户端需要有 `cloudflared`）：

```bash
ssh -o ProxyCommand="cloudflared access ssh --hostname %h" root@ssh-anyroot.ctfox.qzz.io
# 或写进 ~/.ssh/config：
# Host anyroot
#   HostName ssh-anyroot.ctfox.qzz.io
#   User root
#   ProxyCommand cloudflared access ssh --hostname %h
```

> 目前该 hostname 没有套 Access 策略（Cloudflare 隧道 + 仅公钥登录）。需要身份认证时可加一个 Access SSH 应用 + 策略。

## 当前线上实例（Cloady · 独立 IPv6 直连 SSH）

平台：[cloady.com](https://cloady.com)（K8s，容器 `Seccomp: 0` 无 seccomp 过滤 → proot 的 ptrace 可用）。
部署源：本仓库 `main` 分支，Cloady 用仓库根的 `Dockerfile` 构建，`docker-compose.yml` 描述端口与卷。

| 项 | 值 |
|---|---|
| 应用 | `anyroot` / workspace `diana-sari` / region `eu1` / production |
| 地址 | `anyroot-reoa7vul-diana-sari.cloady.io` → `2a02:c207:2372:3753::c10a:1`（**只有 AAAA**） |
| SSH | `ssh -p 22 root@anyroot-reoa7vul-diana-sari.cloady.io`（客户端必须能出 IPv6） |
| 资源 | compose 声明 0.4 CPU + 1200 MB，`scale 0.5×` → 0.2 CPU / 586 MB；卷 `data` = 1 GB |
| 额度 | 塞进免费档（工作区合计 0.5 vCPU / 1 GB / 5 GB） |
| 端口 | `22/tcp`（原始 TCP，只给 IPv6）+ `80`（`healthd` 保活，任何路径回 200） |
| 持久化 | 卷 `data` → `/data`（ext4，rootfs / home / workspace / ssh / services 全在卷上） |
| API | workspace `diana-sari`，`GET /api/workspaces/diana-sari/apps/anyroot/status?env=production&region=eu1` 里的 `ipv6` 就是 SSH 目标 |

部署/重部署（改代码推 `main` 后）：

```bash
gh api -X POST /api/workspaces/diana-sari/apps/anyroot/deploy   # 或 CLI: cloady deploy
```

注意（踩过的坑）：

- **只发布原始 TCP 端口时，Cloady 给的 IPv6 是不通的**（`Host is unreachable`）：公网路由只随 HTTP 端点下发。
  所以 compose 里同时发布 `80` 并让 `healthd` 回 200——这不只是满足“部署就绪”，也是让 `22` 的 IPv6 真正可达的前提。
- 平台自带的 TCP 探活每几秒连一次 22 并立刻断开，日志里会不断出现 `Connection closed by 10.42.x.x`，属正常噪声。
- 免费档 **7 天无流量会被暂停**（按流量算，不算请求数）；要常在线得绑卡升付费。
- 平台的 `Terminal` 进的是宿主屋（能看到 `cloudflared` / `proot`），进 guest 用 `/usr/local/bin/guest-shell`。
- 想加 Cloudflare Tunnel 也行：给应用加变量 `CF_TUNNEL_TOKEN` 即可，与 22 端口并存（适合 IPv4 客户端）。

## Cloudflare Tunnel 配置（Dashboard 方式，推荐）

1. Zero Trust → Networks → Tunnels → 新建 tunnel（Cloudflared 类型），复制 **token**
2. 在该 tunnel 里加 Public Hostname：
   - Subdomain/Domain：`ssh-xxx.example.com`
   - Service：**SSH** → `localhost:22`
3. （强烈建议）Access → Applications → 新建 **Self-hosted / SSH** 应用，绑定同一 hostname，加策略（邮箱 / 服务令牌 / 短时证书）
4. 客户端连接：
   ```bash
   # A. 用 cloudflared 做 ProxyCommand（无需 WARP）
   ssh -o ProxyCommand="cloudflared access ssh --hostname ssh-xxx.example.com" root@ssh-xxx.example.com

   # B. WARP 客户端在线后，直接
   ssh root@ssh-xxx.example.com

   # C. 浏览器打开 hostname：Access 提供的网页 SSH 终端（应急最方便）
   ```

> 容器侧只认 `CF_TUNNEL_TOKEN`，ingress 规则全在 Dashboard，改规则不用重建镜像。

## 容器内自带使用须知

guest 里有 `/root/readme.md`（即 `/data/home/readme.md`，随卷持久，容器重建不覆盖），
写清了：环境判据（PID1=tini、proot）、哪些路径持久、怎么装包、怎么加常驻服务、排障顺序、禁止操作清单。
登录横幅（`/etc/motd`）会提示 **“AI/自动化：动手前请先读取 /root/readme.md”**。

镜像升级时 motd 与 readme **都会自动刷新**；一旦你自己改过（内容与上次安装的哈希不一致），就不再覆盖。
（哈希记录在 `/data/.motd.last`、`/data/.readme.last`）

## 常驻服务（不用 systemd / openrc）

容器里 **没有真正的 init**（PID 1 是 `tini`），openrc/systemd 都跑不起来——`rc-service` 会直接拒绝：
`You are attempting to run an openrc service on a system which openrc did not boot`。

替代方式：**把前台脚本丢进 `/data/services/`，目录被持续监视（每 5 秒对账）**

| 你做什么 | 结果（约 5 秒内生效，无需重启容器） |
|---|---|
| 新建 `xxx.sh` | 自动拉起并守护（5–7 秒） |
| 修改 `xxx.sh` | 自动重启该服务（5–7 秒，含 2 秒防抖） |
| 删除 `xxx.sh` | 自动停止 |
| 改名 `_xxx.sh` | 停止（临时禁用） |

```bash
cat > /data/services/10-myapp.sh <<'EOF'
#!/bin/sh
exec /opt/myapp/run.sh
EOF
chmod +x /data/services/10-myapp.sh
```

- 按文件名排序启动（`10-`、`20-` 控顺序）；`_` 或 `.` 开头忽略
- 必须是前台程序（`nginx -g 'daemon off;'`、`crond -f`）
- 崩溃自动重启（1s→2s…→60s 退避），日志带 `[svc:名字]` 前缀进容器日志
- 脚本在卷上 → 容器重建后仍会加载

## 环境变量

| 变量 | 默认 | 说明 |
|---|---|---|
| `VOLUME_DIR` | `/data` | 持久卷挂载点 |
| `GUEST_DIR` | `$VOLUME_DIR/rootfs` | guest 发行版位置 |
| `GUEST_TARBALL` | `/opt/guest-rootfs.tar.gz` | 镜像内置 rootfs 包（可换成自备的） |
| `SSH_AUTHORIZED_KEYS` | 空 | 公钥，多行或 `\n` 分隔；支持追加多条 |
| `AUTHORIZED_KEYS_FILE` | 空 | 从文件读取公钥（如 Secret 挂载） |
| `SSH_PORT` | `22` | guest sshd 端口 |
| `HTTP_PORT` | 空 | 非空则开一个 HTTP 保活端口（任何路径回 200），给要求端口就绪的平台用 |
| `CF_TUNNEL_TOKEN` | 空 | 为空则不起 tunnel（改用平台端口/exec 进入） |
| `RESET_ROOTFS` | `0` | `1` = 重建 guest rootfs，**保留** home/workspace/ssh/services |
| `SERVICES_DIR` | `$VOLUME_DIR/services` | 常驻服务脚本目录（持续监视） |
| `SERVICES_POLL` | `5` | 目录对账间隔（秒） |
| `SERVICES_SETTLE` | `2` | 防抖：文件 mtime 超过这么多秒才动作 |

## 卷布局

```
/data/rootfs/        guest 发行版（apk 装的包都在这里）   ← RESET_ROOTFS 会重建
/data/home/          guest 的 /root（软链），数据永不丢
/data/workspace/     共享工作目录
/data/ssh/           SSH host key（跨重建/重置指纹稳定）
/data/services/    常驻服务脚本（*.sh 自动拉起）
/data/.guest-version 引导版本标记
```

## 进 guest 维护（救援）

```bash
docker exec -it box /usr/local/bin/guest-shell      # 宿主层 → proot 进 guest
docker exec -it box /bin/sh                         # 纯宿主层（cloudflared/proot 调试）
```

## 已实现的健壮性

- **卷校验**：卷未挂载/不可写直接报错，不会把数据写进临时层（并有相同设备告警）
- **幂等引导**：每一步先判断再执行，中断可续跑
- **host key 持久化**：在 `/data/ssh`，重建、`RESET_ROOTFS` 后指纹都不变
- **authorized_keys 去重**：环境变量 + 文件合并去重，永不为空时告警
- **进程守护**：cloudflared 挂 → 指数退避重启；guest sshd 连续失败 5 次 → 容器退出交给平台重启
- **proot 用 `-r` 而非 `-R`**：`-R` 会把宿主 `$HOME` 绑到 guest 的 `/root`，导致读到宿主文件（公钥串号 / 越权），已规避

## 构建注意（踩过的坑）

1. **宿主层不能用 Alpine**：Alpine v3.21 的 community 仓库已没有 `proot`（apk 报 `no such package`），所以宿主层用 `debian:bookworm-slim`（apt 有 proot，amd64/arm64 都有）。guest 仍然是 Alpine。
2. **`apk --initdb -p /guest` 的两个前提**：目标空 root 里没有 `/etc/apk/repositories`（要显式 `--repository`）也没有签名公钥（要先 `cp -a /etc/apk/keys/.`），否则会 `UNTRUSTED signature` / 找不到包。
3. **guest 默认包必须含 `alpine-base`**：否则 `/etc/passwd`、`/etc/alpine-release` 缺失，proot 里会报 `No user exists for uid 0`，ssh-keygen/sshd 全挂。
4. **打包/解包必须排除 `/dev` 设备节点**：`alpine-base` 装完 `-p /guest` 里会有 `/dev/null` 等节点，在无 `CAP_MKNOD` 的容器里 `tar x` 会 mknod 失败并中止解包；guest-run 已 `-b /dev` 绑定宿主 `/dev`，排除后不影响使用。

## 已知限制

- 宿主层用 Debian slim，镜像约 144 MB（cloudflared 40 MB + guest rootfs 13 MB + Debian 基础）

- 共享宿主内核：不能 mount、不能 Docker-in-Docker、不能加载模块、无 systemd
- proot 有 ptrace 开销（交互/服务无感，编译或重 IO 会慢一些）
- 卷大小由平台决定（Railway Free 0.5 GB / Hobby 5 GB / Pro 50 GB；Docker/VPS/K8s 挂多大就多大），`df -h /data` 为准
- 删卷 = 一切归零；建议定期把 `/data/home` 备份出去
- 需要 Cloudflare 域名 + Zero Trust 组织（免费版够用）

## 目录

```
Dockerfile              # 三段式：guest rootfs 打包 → 宿主层 → 合并
entrypoint.sh           # 卷校验 → 解包 → SSH 材料 → supervise
supervise.sh            # cloudflared + guest sshd 守护
guest-run               # proot 包装（执行 guest 内命令）
guest-shell             # 交互进 guest
guest/sshd_config       # guest 内 sshd 配置
guest/motd              # 登录欢迎语
tests/smoke.sh          # 冒烟测试（重启/重建/重置三重持久化）
Makefile                # build / buildx / push / test
```
