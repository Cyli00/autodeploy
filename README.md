# autodeploy

一键部署 B（中转）→ C（出口）代理隧道，所有操作都在 `autodeploy.sh` 一个菜单里完成。

```
用户 ──SS-2022──▶ B (中转) ──AnyTLS / SS-2022 / Reality──▶ C (出口) ──▶ 互联网
```

## 快速开始

```bash
curl -O https://raw.githubusercontent.com/Cyli00/autodeploy/refs/heads/main/autodeploy.sh
bash autodeploy.sh
```

需要 root。只下载这一个文件即可，用到其他功能时会自动下载对应脚本。

Alpine 没有 bash，改用：

```sh
wget https://raw.githubusercontent.com/Cyli00/autodeploy/refs/heads/main/autodeploy-alpine.sh
sh autodeploy-alpine.sh
```

## 菜单

```
  1. 部署 C 出口
  2. 部署 B 中转
  3. 管理已安装的服务
  0. 退出
```

主菜单顶部会显示本机已安装的服务和运行状态。

**部署 C 出口**

| 选项 | 说明 |
| --- | --- |
| AnyTLS · anytls-go | 推荐。padding 按间隔自动轮换且不断连，可拒绝出站 QUIC；支持 systemd 和 OpenRC（Alpine），amd64 / arm64 |
| AnyTLS · sing-box | 一台机器可添加多个入站 |
| SS-2022 · shadowsocks-rust | 不依赖 sing-box |
| VLESS Reality · sing-box | B 端对应选「SS-2022 → VLESS Reality」 |

**部署 B 中转**

| 选项 | 对接的 C 出口 |
| --- | --- |
| SS-2022 → AnyTLS | AnyTLS（anytls-go 或 sing-box） |
| SS-2022 → VLESS Reality | VLESS Reality |

C 用 SS-2022 出口时，把 C 端输出的 sing-box 出站片段加入 B 端 `/etc/sing-box/config.json` 的 `outbounds`，并在 `route.rules` 中把对应入站指向它。

**管理已安装的服务**

- anytls-go：连接信息、查看或立即轮换 padding、开关出站 QUIC、状态、日志、重装、卸载
- SS-2022：连接信息、升级、查看版本、状态、日志、重装、卸载
- sing-box：查看已添加的线路、状态、日志、重启

## 部署流程

1. 在 C 上运行 `bash autodeploy.sh`，选「部署 C 出口」，记下输出的 IP、端口和密码
2. 在 B 上运行 `bash autodeploy.sh`，选「部署 B 中转」中对应的类型，填入 C 的信息
3. 把 B 输出的 `ss://` 链接导入客户端

## 命令行

```bash
bash autodeploy.sh status                 # 本机已安装的服务
bash autodeploy.sh exit                   # C：sing-box AnyTLS 入站
bash autodeploy.sh relay                  # B：SS-2022 → AnyTLS
bash autodeploy.sh anytls-exit [子命令]   # C：anytls-go，子命令 info|status|log|padding|rotate|quic [on|off]|uninstall
bash autodeploy.sh ss2022 [子命令]        # C：SS-2022，子命令 info|status|log|update|version|uninstall
bash autodeploy.sh reality [relay|exit]   # B / C：VLESS Reality
bash autodeploy.sh help
```

环境变量会传给子脚本，可用于无人值守安装：

```bash
ROTATE_INTERVAL=60 REJECT_QUIC=0 bash autodeploy.sh anytls-exit   # 每 60 分钟轮换，放行 QUIC
PORT=8388 bash autodeploy.sh ss2022
```

| 变量 | 作用 |
| --- | --- |
| `AUTODEPLOY_OFFLINE=1` | 不下载，只用 `autodeploy.sh` 旁边已有的脚本 |
| `AUTODEPLOY_REPO` / `AUTODEPLOY_REF` | 子脚本的下载来源，默认 `Cyli00/autodeploy` 的 `main` |
