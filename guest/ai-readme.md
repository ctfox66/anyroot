<!-- anyroot-readme-v2 -->
# anyroot 环境使用须知（给人和 AI 看）

你现在登录的是 **anyroot 容器的 guest 环境**：一个 Alpine Linux 用户空间，通过 `proot` 跑在容器里。
`/data` 是它的持久层——但**它是否真的持久，取决于容器运行在哪种模式**，先看第 2 节。

---

## 1. 先认清环境（别当成普通 VPS）

```bash
tr '\0' ' ' < /proc/1/cmdline     # → /usr/bin/tini -- /usr/local/bin/entrypoint.sh
ps -o pid,ppid,comm -p $$         # 父链里能看到 proot → supervise.sh → tini
grep CapEff /proc/self/status     # 没有 CAP_SYS_ADMIN
```

- **没有 init 系统**：PID 1 是 `tini`。`systemctl`、`rc-service`、`rc-update` **全部不可用**
  （`rc-service` 会报 “openrc did not boot” —— 不要浪费时间尝试）
- **没有内核权限**：不能 `mount`、不能跑 Docker / Podman、不能加载内核模块、不能改 sysctl
- 你看到的 `/proc` `/sys` `/dev` 是宿主（容器）的，被 proot 绑定进来；`/` 才是卷上的 Alpine
- 共享宿主内核（`uname -r` 显示的是容器的内核版本，不是 Alpine 的）

## 2. 两种模式：先确认你在哪一种

```bash
cat /data/.anyroot-mode        # → persist 或 ephemeral
```

| 内容 | `persist`（挂载了持久卷） | `ephemeral`（无持久卷，如 Render 免费档） |
|---|---|---|
| `/data/rootfs/**` 里 `apk add` 装的包 | ✅ 保留 | ❌ 重启/重部署即丢 |
| `/data/home`（= `/root`，家目录） | ✅ 保留 | ❌ 丢 |
| `/data/workspace` | ✅ 保留 | ❌ 丢 |
| `/data/services/*.sh` | ✅ 保留 | ❌ 丢（重启后不会自动跑） |
| `/data/ssh`（host key / SSH 指纹） | ✅ 指纹不变 | ❌ 每次重启指纹都变（除非运维设了 `HOST_KEY_B64`） |

两种模式下都一样：`/`、`/usr`、`/etc`、`/var`、`/tmp` 属于 rootfs，
**重建容器后一定重置为镜像初始状态**（`persist` 模式下也只是因为它在 `/data/rootfs` 上才得以保留）。

> `ephemeral` 模式的含义：容器每次启动都从镜像里的 tarball 重新解包（约 3–8 秒），跑起来和 `persist` 一模一样，
> 只是**什么都不跨重启**。要长期保留的东西必须放在容器外面（写进镜像，或由运维做外部快照/对象存储同步）。

## 3. 装软件

```bash
apk update
apk add --no-cache <包名>        # 装在 /data/rootfs 里
```

- `persist` 模式：装完就一直在，重建容器也在
- `ephemeral` 模式：**只在本次容器生命周期内有效**，重启即丢。要让包长期存在，
  得让运维把包写进镜像（`Dockerfile` 的 `GUEST_PACKAGES` 或自备 `GUEST_TARBALL`）
- 仓库：`/etc/apk/repositories`（v3.21 main + community）
- Python：`apk add python3 py3-pip`，pip 建议 `pip install --user`（落到 /root/.local，持久）
- Node：`apk add nodejs npm`；`npm i -g` 会装到 `/usr/local`（在 rootfs 里，持久）

## 4. 常驻服务（替代 systemd）

**把前台脚本放进 `/data/services/`。这个目录被持续监视（每 5 秒对账），增删改都会自动处理——不需要重启容器，也不需要重新部署。**

```bash
cat > /data/services/10-myapp.sh <<'EOF'
#!/bin/sh
exec /opt/myapp/run.sh      # 必须前台（exec / 不要 &）
EOF
chmod +x /data/services/10-myapp.sh
```

### 增删改会怎样

| 你做什么 | 结果 | 生效时间 |
|---|---|---|
| 新建 `xxx.sh` | 自动拉起并守护 | 约 5–7 秒 |
| 修改 `xxx.sh` | 自动重启该服务（保存即可，`touch` 也行） | 约 5–7 秒 |
| 删除 `xxx.sh` | 自动停止并从守护列表移除 | 约 5 秒 |
| 改名为 `_xxx.sh` / `.xxx.sh` | 停止（临时禁用的标准做法） | 约 5 秒 |
| 手动 `kill` 服务进程 | **会被自动拉起**（要停就删/改名脚本） | 立即 |

保存时会有 2 秒防抖（避免编辑器多次写盘导致连着重启），所以从「保存」到「新进程跑起来」通常是 5–7 秒。

### 规则

- 只扫描 `/data/services/*.sh`（**不递归子目录**），首次加载按文件名排序 → 用 `10-`、`20-` 控顺序
- 后续新增的脚本在「被发现的时刻」启动，不保证与已在运行的服务的先后关系；需要严格顺序就把它们写进同一个脚本里
- `_` 或 `.` 开头的文件被忽略（`_example.sh` 就是示例 + 禁用手段）
- **必须是前台程序**：nginx 用 `-g 'daemon off;'`、crond 用 `-f`；写成 `nohup ... &` 后退出会被判为崩溃 → 反复重启
- 崩溃自动重启：1s→2s→4s… 封顶 60s
- 日志带 `[svc:脚本名]` 前缀，直接进容器日志（`railway logs` / `docker logs` 可见）
- 脚本本身在卷上（`/data/services`）→ 容器重建后依然存在、依然自动运行
- 停止手段只有一个：删文件或改名加 `_` 前缀（没有 `systemctl stop` 这类命令）

### 查看状态

```bash
ls -l /data/services/                                   # 有哪些服务
ps -o pid,ppid,comm,args | grep services                # 哪些在跑（能看到 proot 命令行）
# 日志在容器日志里（带 [svc:xxx] 前缀）；容器内部看不到宿主 supervisor 的日志
```

## 5. SSH 与认证

- sshd 由容器 supervisor 拉起来，公钥在 `/root/.ssh/authorized_keys`（= `/data/home/.ssh/authorized_keys`）
- 主机密钥在 `/data/ssh/`（`persist` 模式重建后指纹不变；`ephemeral` 模式每次启动重新生成，
  客户端会报 `REMOTE HOST IDENTIFICATION HAS CHANGED`，临时可用
  `-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/dev/null`）
- 追加公钥：直接编辑 `/root/.ssh/authorized_keys`，或让运维改容器环境变量 `SSH_AUTHORIZED_KEYS`
- 当前环境**只允许公钥登录**，没有密码登录

## 6. 排障顺序（推荐按这个来）

```bash
# 1) 服务有没有被拉起？
ls -l /data/services/
# 2) 进程树长什么样？
ps -o pid,ppid,comm,args | head -20
# 3) 服务日志（带 [svc:xxx] 前缀的都在容器日志里）
#    在容器内部看不到宿主的 supervisor 日志，需要运维侧 railway logs / docker logs
# 4) 磁盘是不是满了（卷只有几百 MB）
df -h /data; du -sh /data/* 2>/dev/null | sort -h | tail
# 5) apk 装不上？先 apk update，再确认网络
ping -c1 dl-cdn.alpinelinux.org
```

## 7. 卷容量与清理

**容量不是 anyroot 决定的**，而是平台挂载给 `/data` 的那块盘有多大：

```bash
df -h /data        # 唯一可信答案（总容量 / 已用 / 剩余）
du -sh /data/* | sort -h | tail -5
```

- `ephemeral` 模式：`/data` 落在容器的临时层上，容量由平台给（Render 免费档约 200+ GB 可用，
  但**重启即清空**），`df -h /data` 看得到，别把它当保险
- Railway：Free 0.5 GB（实得约 433 MB）、Hobby 5 GB、Pro 50 GB（可自助扩到 1 TB）
- Docker / VPS / Proxmox：你 `-v` 挂多大就有多大（10 GB、100 GB 都行）
- K8s：PVC 请求多大就多大
- anyroot 只认 `VOLUME_DIR`（默认 `/data`），换平台/换大卷都不用改镜像

清理（只在卷紧张时需要）：
```bash
apk cache clean 2>/dev/null; rm -rf /var/cache/apk/*      # rootfs 内缓存
rm -rf /root/.cache/* /root/.npm/_cacache                 # 家目录缓存
du -sh /data/* | sort -h | tail -5                        # 看谁最大
```
- 大头一般是 `/data/rootfs`（Alpine + apk 包）与 `/data/home` 缓存
- 别往卷里塞镜像/大二进制（卷小时尤其注意）

## 8. 禁止 / 无效操作清单（省时间）

| 操作 | 结果 |
|---|---|
| `systemctl ...` / `rc-service ...` / `rc-update add ...` | ❌ 没有 init，必然失败 |
| `mount` / `mount --bind` | ❌ 没有 CAP_SYS_ADMIN |
| Docker / Docker-in-Docker / Podman | ❌ 同上 |
| `modprobe` / 改 sysctl / 操作上层内核 | ❌ |
| 把重要数据放在 `/tmp`、`/var` | ❌ 容器重建即丢 |
| 服务脚本里 `nohup ... &` 后退出 | ❌ supervisor 会以为它挂了，反复重启 |
| 直接 `kill` 服务进程来停止服务 | ⚠️ 会被自动拉起（要停就删/改名脚本文件） |

## 9. 给 AI 助手的行动建议

1. 动手前先跑第 1 节的探测命令，确认是 proot guest，不要假设有 systemd
2. 再跑 `cat /data/.anyroot-mode`：**`ephemeral` 下不要向用户承诺任何持久化**，装包/写文件都只是本次有效
3. 需要跨重启存在的东西：写进镜像（找运维），或明确告诉用户「这里会丢」
4. 需要常驻的东西 → 写 `/data/services/*.sh`（前台），不要尝试装 init
5. 装软件用 `apk`；`persist` 模式下它天然持久，`ephemeral` 模式下它本次有效
6. 数据、配置、脚本一律放 `/data`（home / workspace / services）
7. 增删改 `/data/services/` 内的脚本约 5 秒后自动生效，**不需要重新部署**；只有改环境变量/镜像才需要
8. 判断持久化是否真的生效：重启容器 / 重新部署后再检查一次文件与 `apk info`

---

（本文件位于 `/data/home/readme.md`，随卷持久；容器重建不会被覆盖。想改就改。）
