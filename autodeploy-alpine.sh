#!/bin/sh
# ==========================================
# autodeploy-alpine - Alpine Linux（OpenRC）AnyTLS 出口
#
# 已并入 anytls-exit.sh：同一套功能（补丁版 anytls-go、padding scheme 按间隔轮换且不断连、
# 拒绝出站 QUIC 开关），支持 amd64 / arm64。本脚本只负责在 Alpine 上装好 bash 和 curl，
# 然后把参数原样交给 anytls-exit.sh，例如：
#   sh autodeploy-alpine.sh             安装 / 重装
#   sh autodeploy-alpine.sh padding     其他管理命令同 anytls-exit.sh
#
# 用旧版本脚本部署过的机器，重新运行一次即可迁移：端口和密码沿用（B 端不用改），
# 旧的 anytls 服务由 anytls-server 接管；旧配置目录 /opt/anytls 保留，确认正常后可手动删除。
# ==========================================

set -eu

REPO="${AUTODEPLOY_REPO:-Cyli00/autodeploy}"
REF="${AUTODEPLOY_REF:-main}"

if [ "$(id -u)" != "0" ]; then
    echo "请使用 root 运行"
    exit 1
fi

if ! command -v bash >/dev/null 2>&1 || ! command -v curl >/dev/null 2>&1; then
    if ! command -v apk >/dev/null 2>&1; then
        echo "缺少 bash 或 curl，且没有找到 apk，请手动安装后重试"
        exit 1
    fi
    echo "安装 bash、curl..."
    apk add --no-cache bash curl ca-certificates >/dev/null
fi

# anytls-exit.sh 放在本脚本旁边：在仓库的 git 工作区里（或 AUTODEPLOY_OFFLINE=1）直接用现成的，
# 否则下载最新版，语法检查通过才替换；下载失败时退回已有的本地副本
dir=$(cd "$(dirname "$0")" 2>/dev/null && pwd) || dir=""
if [ -z "$dir" ] || [ ! -w "$dir" ]; then
    dir="/usr/local/share/autodeploy"
fi
mkdir -p "$dir"
target="$dir/anytls-exit.sh"

if [ -f "$target" ] && { [ -e "$dir/.git" ] || [ "${AUTODEPLOY_OFFLINE:-0}" = "1" ]; }; then
    :
else
    tmp=$(mktemp "$dir/.anytls-exit.sh.XXXXXX")
    if curl -fsSL --max-time 30 "https://raw.githubusercontent.com/${REPO}/${REF}/anytls-exit.sh" -o "$tmp" \
        && [ -s "$tmp" ] && bash -n "$tmp" 2>/dev/null; then
        chmod 755 "$tmp"
        mv -f "$tmp" "$target"
    else
        rm -f "$tmp"
        if [ -f "$target" ]; then
            echo "下载 anytls-exit.sh 失败，使用本地已有的副本：$target"
        else
            echo "下载 anytls-exit.sh 失败，请检查网络后重试"
            exit 1
        fi
    fi
fi

exec bash "$target" "$@"
