# autodeploy

一键在公网服务器 B（中转）和服务器 C（出口）之间部署代理隧道。`autodeploy.sh` 是统一入口：一个菜单里就能完成 B 端中转、各种 C 端出口的安装和日常管理。
One-stop deploy script for a relay (B) → exit (C) tunnel: sing-box / anytls-go / shadowsocks-rust, all from one menu.

```
用户 ──SS-2022──▶ B (中转, sing-box) ──AnyTLS / SS-2022 / Reality──▶ C (出口) ──▶ 互联网
```

## 快速开始

```bash
curl -O https://raw.githubusercontent.com/Cyli00/autodeploy/refs/heads/main/autodeploy.sh
bash autodeploy.sh
```

需要 root 权限。只下载这一个文件就够了：选到其他脚本的功能时，会自动从本仓库下载对应脚本，保存在 `autodeploy.sh` 旁边再运行。

### 菜单

主菜单先列出本机已经装了什么、是否在运行，再按「部署 C 出口 / 部署 B 中转 / 管理」分成三项：

```
 本机已安装
  AnyTLS 出口 · anytls-go    运行中  端口 8443  每 30 分钟轮换  QUIC 拒绝

  1. 部署 C 出口       AnyTLS（anytls-go / sing-box）、SS-2022、VLESS Reality
  2. 部署 B 中转       SS-2022 入站，转发到 C
  3. 管理已安装的服务  连接信息、padding 轮换、QUIC 开关、日志、升级、卸载
  0. 退出
```

- **1. 部署 C 出口**：所有出口类型都在这里选。
  1. AnyTLS · anytls-go：推荐，padding 按间隔轮换、可拒绝 QUIC，支持 systemd 和 OpenRC（含 Alpine），amd64 / arm64
  2. AnyTLS · sing-box：同一台机器可以添加多个入站
  3. SS-2022 · shadowsocks-rust：不依赖 sing-box，B 端需要手动加出站片段
  4. VLESS Reality · sing-box：B 端要选「部署 B 中转 → 2」
- **2. 部署 B 中转**：`SS-2022 → AnyTLS`（对接 C 出口 1、2）或 `SS-2022 → VLESS Reality`（对接 C 出口 4）。
- **3. 管理已安装的服务**：只列出本机检测到的服务。anytls-go 出口可以查看连接信息、查看或立即轮换 padding、**一键开关出站 QUIC**、看状态和日志、重装、卸载；SS-2022 出口可以升级 ssserver、查看版本；sing-box 可以查看已添加的线路、状态、日志、重启。

每个操作做完都会停下来等你按回车，再回到原来的菜单，不会直接退出。

### 命令行用法

不想走菜单时，可以直接带命令运行，适合写进文档或自动化：

```bash
bash autodeploy.sh status             # 本机已安装的服务
bash autodeploy.sh exit               # C 出口：sing-box AnyTLS 入站（也可写 c）
bash autodeploy.sh relay              # B 中转：SS-2022 → AnyTLS（也可写 b）
bash autodeploy.sh anytls-exit        # C 出口：anytls-go；后面可接 info / status / log / padding / rotate / quic / uninstall
bash autodeploy.sh anytls-exit quic off
bash autodeploy.sh ss2022             # C 出口：SS-2022；后面可接 info / status / log / update / version / uninstall
bash autodeploy.sh ss2022 update
bash autodeploy.sh reality exit       # Reality 变体的 C 出口；reality relay 是 B 中转，不带参数进入它自己的菜单
bash autodeploy.sh help
```

环境变量会原样传给子脚本，所以各脚本原有的无人值守写法照样可用，例如：

```bash
ROTATE_INTERVAL=60 REJECT_QUIC=0 bash autodeploy.sh anytls-exit
PORT=8388 bash autodeploy.sh ss2022
```

### 子脚本从哪里来

- 默认每次都下载 `Cyli00/autodeploy` 仓库 `main` 分支上的最新版，下载后先做语法检查，通过才替换本地文件；下载失败时退回本地已有的副本。
- 在本仓库的 git 工作区里运行（例如 `git clone` 后），直接使用同目录下的脚本，不下载，保证和 `autodeploy.sh` 是同一版本。
- `AUTODEPLOY_OFFLINE=1`：不下载，只用 `autodeploy.sh` 旁边已有的脚本。
- `AUTODEPLOY_REPO=你的用户名/autodeploy AUTODEPLOY_REF=分支名`：从 fork 或其他分支下载。
- 用 `bash <(curl ...)` 这类方式运行时，子脚本保存在 `/usr/local/share/autodeploy/`。

## 脚本一览

每个脚本仍然可以单独下载、单独运行；`autodeploy.sh` 只是把它们放进同一个菜单。

| 脚本 | 部署位置 | 内核 | 说明 |
| --- | --- | --- | --- |
| `autodeploy.sh` | B 和 C | sing-box | 统一入口；内置 B 端 SS-2022 入站 + AnyTLS 出站、C 端 AnyTLS 入站 |
| `anytls-exit.sh` | 仅 C | anytls-go | **padding scheme 按间隔轮换且不断连**、出站 QUIC 开关；systemd 和 OpenRC（含 Alpine），amd64 / arm64 |
| `ss2022-exit.sh` | 仅 C | shadowsocks-rust | C 端改用 SS-2022 出口，**不依赖 sing-box**，自动安装 shadowsocks-rust 最新正式版（systemd，amd64 / arm64） |
| `autodeploy-reality.sh` | B 和 C | sing-box | 变体：B → C 之间改用 VLESS + Reality + Vision；可带 `relay` / `exit` 直接进入 |
| `autodeploy-alpine.sh` | 仅 C | anytls-go | Alpine 上的快捷入口：用 `sh` 运行，先装好 bash、curl，再运行 `anytls-exit.sh` |
| `anytls-padding.sh` | 仅 C | - | padding scheme 生成 / 校验 / 轮换工具，由 `anytls-exit.sh` 安装到 `/usr/local/bin/anytls-padding` |

C 端的 anytls-go 和 sing-box 两种 AnyTLS 出口都与 B 端「SS-2022 → AnyTLS」兼容，任选其一。

### Alpine Linux（OpenRC）

`anytls-exit.sh` 现在同时支持 OpenRC，Alpine 上的功能和 Debian / Ubuntu 一样，**包括 padding 按间隔轮换和 QUIC 开关**。Alpine 默认没有 bash，最省事的是：

```sh
wget https://raw.githubusercontent.com/Cyli00/autodeploy/refs/heads/main/autodeploy-alpine.sh
sh autodeploy-alpine.sh            # 后面的参数原样传给 anytls-exit.sh，例如 sh autodeploy-alpine.sh quic off
```

也可以先 `apk add bash curl`，再用 `bash autodeploy.sh` 走菜单。

- 建议 Alpine 3.17 及以上：受限模式（nobody + 只保留 `CAP_NET_BIND_SERVICE`）依赖较新的 OpenRC；BusyBox 自带的 `flock` 不支持超时，脚本会自动 `apk add flock`。
- 服务用 `supervise-daemon` 托管，崩溃后自动拉起；补丁版支持 `rc-service anytls-server reload`，热加载 scheme 不断连。
- 轮换由常驻的 `anytls-padding-rotate` 服务负责：每分钟检查一次，`padding.txt` 的修改时间距今超过间隔就轮换一次。
- **从旧版 `autodeploy-alpine.sh` 迁移**：直接运行新的 `sh autodeploy-alpine.sh`，一路回车。会沿用旧配置 `/opt/anytls/config` 里的端口和密码，停用并删除旧的 `anytls` 服务（`/opt/anytls` 保留），换成新的 `anytls-server` 服务。
- 这部分没有在真实的 Alpine 机器上跑过，部署后请用 `bash anytls-exit.sh status` 和 `log` 确认。

### 建议流程

1. **在服务器 C** 运行 `bash autodeploy.sh`，选 `1. 部署 C 出口`，再选一种出口，按提示设置端口
2. 复制显示的 IP、Port、Password（以及 AnyTLS URI）
3. **在服务器 B** 运行 `bash autodeploy.sh`，选 `2. 部署 B 中转`，再选与 C 对应的类型
4. 粘贴 C 的信息，设置本地端口和节点名称（C 使用 anytls-go 时，SNI 留空即可）
5. 获得 SS URI 链接，分享给用户直接导入客户端

### 输出说明

- **C 端（Exit）**：输出 AnyTLS URI（`anytls://`），可直接导入支持 sing-box URI 的客户端
- **B 端（Relay）**：输出 Shadowsocks URI（`ss://`），用户可直接导入客户端使用

### 功能特性

- 支持多次运行，添加多个入站/路由
- 自签 TLS 证书，无需域名
- 可选 SNI Server Name 配置
- 自动检测端口和 Tag 冲突，支持覆盖
- 输出 URI 一键导入链接

### 安全提示：sing-box 自带的示例入站

sing-box 的安装包自带一份示例配置，里面有一个监听 8080 端口的 Shadowsocks 入站，**密码写死在安装包里，所有机器都一样**。旧版的 `autodeploy.sh` 和 `autodeploy-reality.sh` 会把线路追加到这份配置里，示例入站也就一直开着：只要防火墙放行了 8080，任何人都能拿这台机器当代理。脚本自己添加的线路不受影响，它们的密码都是随机生成的。

现在两个脚本都会处理：

- **新机器**：不再沿用示例配置。
- **已部署的机器**：下载最新的脚本运行一次。显示菜单之前就会自动移除示例入站并重启 sing-box，看到菜单后直接回车退出即可。其他线路的端口和密码不变。

检查是否已经关闭（没有输出就是已关闭）：

```bash
ss -lntp | grep ':8080 .*sing-box'
```

## SS-2022 出口端（ss2022-exit.sh）

在 C 端用 [shadowsocks-rust](https://github.com/shadowsocks/shadowsocks-rust) 的 `ssserver` 提供 SS-2022 入站，B → C 之间走 SS-2022 而不是 AnyTLS。

```
用户 ──SS-2022──▶ B (中转, sing-box) ──SS-2022──▶ C (出口, ssserver) ──▶ 互联网
```

```bash
curl -O https://raw.githubusercontent.com/Cyli00/autodeploy/refs/heads/main/ss2022-exit.sh
bash ss2022-exit.sh            # 安装 / 重装（保留端口、加密方式和密钥）
```

也可以用统一入口：`bash autodeploy.sh` 选「部署 C 出口 → 3」，或 `bash autodeploy.sh ss2022 [子命令]`，子命令与下面的管理命令相同。

- **版本**：每次安装都通过 GitHub 查询 shadowsocks-rust 最新正式版（API 限流时改从 `releases/latest` 的跳转地址解析，都失败时回退到脚本内置版本）。下载的是静态链接的 musl 构建，不受系统 glibc 版本影响，并用 release 自带的 `.sha256` 校验。指定版本：`SS_VERSION=v1.24.0 bash ss2022-exit.sh`。
- **加密方式**：`2022-blake3-aes-128-gcm`（默认，与 B 端一致）、`2022-blake3-aes-256-gcm`、`2022-blake3-chacha20-poly1305`。密钥按加密方式随机生成（16 / 32 字节 base64）；手动输入时会校验 base64 格式和解码后的长度。
- **TCP + UDP**：以 `tcp_and_udp` 模式监听，防火墙（ufw / firewalld）同时放行两种协议。有 IPv6 时监听 `::`（同时接受 IPv4），否则监听 `0.0.0.0`。
- **权限**：以专用系统用户 `ss-rust` 运行，只保留 `CAP_NET_BIND_SERVICE`；容器类 VPS 上受限模式启动失败时，自动改用 root 模式。
- **输出**：IP / 端口 / 加密方式 / 密钥、SIP002 格式的 `ss://` 链接，以及可直接粘到 B 端 sing-box `outbounds` 里的 `shadowsocks` 出站片段。

> `autodeploy.sh` 的 B 端模式目前只会生成 AnyTLS 出站。C 端使用本脚本时，需要把输出的 sing-box 出站片段手动加入 B 端 `/etc/sing-box/config.json` 的 `outbounds`，并在 `route.rules` 中把对应入站指向它。

无人值守安装（所有变量都可选，未指定的会询问）：

```bash
PORT=8388 METHOD=2022-blake3-aes-128-gcm PASSWORD="$(head -c 16 /dev/urandom | base64)" bash ss2022-exit.sh
```

管理命令：

```bash
bash ss2022-exit.sh info       # 连接信息 / URI / sing-box 片段
bash ss2022-exit.sh update     # 升级 ssserver 到最新正式版（保留配置，已是最新则不重启；FORCE=1 强制重装）
bash ss2022-exit.sh version    # 当前 ssserver 版本
bash ss2022-exit.sh status
bash ss2022-exit.sh log
bash ss2022-exit.sh uninstall
```

| 路径 | 说明 |
| --- | --- |
| `/usr/local/bin/ssserver` | shadowsocks-rust 服务端 |
| `/etc/ss2022-exit/config.env` | 端口、加密方式、密钥（root，权限 600） |
| `/etc/ss2022-exit/config.json` | ssserver 配置（root:ss-rust，权限 640） |
| `ss2022-exit.service` | systemd 服务 |

## 出口端 padding scheme 轮换（anytls-exit.sh）

AnyTLS 用 padding scheme 控制每个会话开头若干个包的长度，以掩盖"TLS 套 TLS"的特征。上游默认的 scheme 是公开的，而且含有定长包（例如认证包恒为 64 字节）。`anytls-exit.sh` 默认**每 30 分钟**自动更换一次，间隔可以自定义。

```bash
curl -O https://raw.githubusercontent.com/Cyli00/autodeploy/refs/heads/main/anytls-exit.sh
bash anytls-exit.sh            # 安装 / 重装（保留端口、密码和当前 scheme）
```

也可以用统一入口：`bash autodeploy.sh` 选「部署 C 出口 → 1」，或 `bash autodeploy.sh anytls-exit [子命令]`，子命令与下面的管理命令相同。

### 工作原理

- **只需要更新服务端。** 客户端每次新建会话都会上报自己当前 scheme 的 md5，服务端发现不一致，就通过 `cmdUpdatePaddingScheme` 下发新方案，之后的新会话都会使用它。B 端 sing-box、直连 C 端的 mihomo 都不需要任何改动，轮换频率也不受客户端限制。
- **轮换不断连。** 安装的是本仓库 CI 构建的 anytls-go（上游 v0.0.13 + [`patches/anytls-go-sighup-reload.patch`](patches/anytls-go-sighup-reload.patch)），收到 SIGHUP 时热加载 scheme 文件，已建立的连接不受影响。相比之下，sing-box 的 reload 会关闭并重建整个实例，所有连接都会断开。
- **出错不生效。** 每份新 scheme 都先经过严格校验，不合格就保留当前 scheme；之后才写入文件并热加载。
- **紧跟重启的轮换也安全。** 为防止 SIGHUP 在服务刚启动、还没注册信号处理器时到达：补丁把信号注册放在 `main()` 第一行；轮换前会等服务进程至少运行 3 秒；服务配置了 `RestartForceExitStatus=SIGHUP`，万一被 SIGHUP 终止也会被自动拉起。
- **自动与手动轮换不会冲突。** `rotate` 和 `pool` 用 `flock` 串行执行。

### 管理命令

以下命令都需要 root 权限：

```bash
bash anytls-exit.sh padding    # 查看当前 scheme、md5、是否支持热加载、下次轮换时间
bash anytls-exit.sh rotate     # 立即轮换一次
bash anytls-exit.sh log        # 服务与轮换日志
bash anytls-exit.sh quic off   # 放行出站 QUIC（quic on 拒绝，quic toggle 切换，quic status 查看）
bash anytls-exit.sh info       # 连接信息 / URI
bash anytls-exit.sh status
bash anytls-exit.sh uninstall

anytls-padding gen             # 生成一份随机 scheme 打印出来（不应用）
anytls-padding validate FILE   # 校验 scheme 文件
anytls-padding pool [N]        # 重新生成 N 份固定 scheme（pool 模式用）
```

### 轮换模式

安装时选择，保存在 `/etc/anytls/config.env` 的 `PADDING_MODE` 中：

- `random`（默认）：每次轮换时现场随机生成一份新 scheme。
- `pool`：安装时在服务器本机随机生成 5 份固定 scheme（`scheme-01.txt` ~ `scheme-05.txt`），按文件名顺序轮流使用。
  - 只识别 `/etc/anytls/padding-pool/` 下名为 `scheme-*.txt` 的文件，可以手动编辑、增删，也可以用 `anytls-padding pool [N]` 整体重新生成（先全部生成并校验通过，才替换旧池）。
  - 池中至少要有 2 份。如果轮到的那份被手动改坏、没通过校验，轮换会保留当前 scheme，并且一直停在这里，直到你修好那份文件。用 `anytls-padding validate` 可以先检查。

固定 scheme 不放在仓库里：仓库是公开的，写进去就等于公开了特征。

### 轮换间隔

```bash
ROTATE_INTERVAL=30 bash anytls-exit.sh    # 每隔 30 分钟（默认）
```

- 单位是分钟，取 5 ~ 1440 的整数。从上一次轮换开始计时，不对齐整点，也与时区无关；开机后先等满一个间隔。
- 设置保存到 `config.env`，以后重装时如果没有再传，会沿用上次的值。
- 按间隔轮换依赖补丁版的热加载。退回上游原版时，每次轮换都会断开现有连接，所以不自动轮换（`bash anytls-exit.sh rotate` 仍可手动轮换）；间隔设置保留，装回补丁版后恢复。

#### 从每天固定时间点迁移

早先的版本按每天固定时间点轮换（`ROTATE_TIMES` / `ROTATE_TZ`，例如 06:00 / 15:00），这种方式已经去掉。这类 C 端**直接重新运行一次 `bash anytls-exit.sh` 即可**，一路回车：

- 端口、密码、`PADDING_MODE`、当前 scheme 和 pool 都保留；
- `config.env` 中的 `ROTATE_TIMES` / `ROTATE_TZ` 被去掉，换成 `ROTATE_INTERVAL`（之前没有设置过时取默认 30）；
- timer 的 `OnCalendar` + `Persistent=true` 换成按间隔触发，`Persistent` 留下的时间戳文件一并删除；
- 距离上一次轮换已超过一个间隔时，重装完成后会立即补一次轮换，之后按间隔进行。

重跑时再带上 `ROTATE_TIMES` / `ROTATE_TZ` 也不会报错，只会提示已忽略。重跑时如果补丁版下载失败，会继续使用已安装的补丁版，不会降级成上游原版。

### scheme 格式与随机生成规则

```
stop=8                             # 只处理第 0 ~ 7 个包
0=86-191                           # 认证包 padding 长度，只能是单一范围
1=152-304                          # 每片 "lo-hi" 表示在范围内随机取长度
2=299-525,c,732-1077,c,475-740     # c：如果数据已经发完，就不再发送后面的填充片
3=111-209,446-632
...
```

随机生成时遵守以下约束（详见 [`anytls-padding.sh`](anytls-padding.sh) 中的注释）：

- `stop` 取 6 ~ 10；不使用定长（`lo == hi`），包括认证包
- 每片不超过 1400 字节：加上 TLS 开销后仍能装进一个 TCP 包，包长才真正由 scheme 决定
- pkt1（settings + 目标地址，实测约 115 ~ 170 字节）取 120 ~ 610
- pkt2（用户的第一个数据包，通常是内层 TLS ClientHello，带后量子密钥交换时约 2KB）切成 4 ~ 6 片，各片最小值之和 ≥ 2000

校验会拒绝以下情况（上游的两个解析器 anytls-go / sing-anytls 都会静默跳过写错的行，所以这一步必须在本地做）：

- 缺少 `stop` 或 `0`；`stop` 不是 1 ~ 32 的十进制整数（含前导零，如 `stop=08`）；键 ≥ `stop`；重复的键
- 空分片（首尾逗号或连续逗号，如 `1=100-200,`）；以 `c` 开头或结尾；连续的 `c`
- 非法分片或范围（需满足 `1 ≤ lo ≤ hi ≤ 16384`）；`0` 不是单一范围
- 空文件、目录等非普通文件；Windows 换行（CRLF，会导致 `stop` 解析失败）；超过 65535 字节

定长分片（`lo == hi`）和超过 1400 字节的分片只给出警告。

### 拒绝出站 QUIC（目标 UDP 443）

AnyTLS 用 TCP 承载 UDP。QUIC 自带重传和拥塞控制，再套进 TCP 里，一丢包就容易变慢。所以补丁版服务端默认拒绝客户端经本节点**发往目标端口 443 的 UDP**（[`patches/anytls-go-reject-quic.patch`](patches/anytls-go-reject-quic.patch)）：浏览器等不到回应，会自动改用 TCP，并在一段时间内不再尝试 QUIC。在服务端拦截，所以 mihomo 等客户端不需要任何改动。

这里的 443 是代理出去的目标端口，和 anytls 自己的监听端口无关：anytls 只监听 TCP，监听端口上本来就没有 UDP 可拦。

```bash
REJECT_QUIC=1 bash anytls-exit.sh    # 安装时：拒绝（默认）
REJECT_QUIC=0 bash anytls-exit.sh    # 安装时：放行

bash anytls-exit.sh quic off         # 装好以后：放行
bash anytls-exit.sh quic on          # 装好以后：拒绝
bash anytls-exit.sh quic             # 查看当前状态
```

菜单里在「管理已安装的服务 → AnyTLS 出口」中，一项就能切换，选项上会显示当前是拒绝还是放行。切换会重启服务，现有连接断开一次。

- 需要使用只走 UDP 443 的应用时（例如监听在 443 端口的 WireGuard 或 Hysteria 2），请放行。
- 设置保存在 `/etc/anytls/config.env` 的 `REJECT_QUIC` 中，重装时沿用。
- 上游原版不支持，QUIC 会照常转发；安装结束和切换时都会提示。

### 服务器上的文件

| 路径 | 说明 |
| --- | --- |
| `/etc/anytls/config.env` | 端口、密码、`REJECT_QUIC`、`PADDING_MODE`、`ROTATE_INTERVAL`（权限 600） |
| `/etc/anytls/padding.txt` | 当前生效的 scheme，权限 644 以便 nobody 读取（`padding.prev.txt` 为上一份） |
| `/etc/anytls/padding-pool/` | pool 模式的固定 scheme |
| `/usr/local/bin/anytls-padding` | 生成 / 校验 / 轮换工具 |
| `anytls-padding-rotate.timer` / `.service` | 按间隔轮换（systemd） |
| `/etc/init.d/anytls-server`、`/etc/init.d/anytls-padding-rotate` | 服务与按间隔轮换（OpenRC） |
| `/var/log/anytls-server.log`、`/var/log/anytls-padding-rotate.log` | 日志（OpenRC；systemd 用 journal） |

### 注意事项

- 补丁版二进制由 [`.github/workflows/build-anytls-reload.yml`](.github/workflows/build-anytls-reload.yml) 构建：上游源码按 commit SHA 锁定，两个架构都检查热加载标记，只有 main 分支会发布到本仓库 Release `anytls-go-v0.0.13-reload`。安装时会校验 sha256。下载失败（且本机没有已装的补丁版）或指定了 `ANYTLS_VERSION` 时，会退回上游原版，此时不自动轮换；手动轮换改为 restart，**现有连接会断开**。`bash anytls-exit.sh padding` 会显示当前是哪种。
- 补丁版的自签证书是 ECDSA P-256（[`patches/anytls-go-ecdsa-cert.patch`](patches/anytls-go-ecdsa-cert.patch)），上游原版是 RSA-2048。换证书只降低每次握手的 CPU 开销，对小机器或大量新建连接才有意义，不影响传输速度。
- 上游原版收到 SIGHUP 会直接退出，systemd 也不会自动拉起，所以只有补丁版的服务才配置了 `ExecReload`（OpenRC 下同理，只有补丁版才有 `reload`）。
- B 端 sing-box 重启后，第一个会话仍使用默认 scheme，被服务端纠正后才会更新。这是协议本身的设计。

### 升级 anytls-go 版本

1. 同时修改 workflow 中的 `ANYTLS_REF` 和 `ANYTLS_SHA`（新 tag 对应的 commit）
2. 同步修改 `anytls-exit.sh` 中的 `PATCHED_RELEASE_TAG`
3. 开 PR：[`check.yml`](.github/workflows/check.yml) 会检查补丁能否应用到新 commit 并通过编译和测试、内嵌工具是否与 `anytls-padding.sh` 一致，并跑 shellcheck
4. 合并到 main 后，CI 会自动构建并发布新的 Release

修改 `anytls-padding.sh` 时，记得同步更新 `anytls-exit.sh` 中 `PADDING_TOOL_EOF` 之间的内嵌副本，两者必须逐字节一致（`check.yml` 会检查）。
