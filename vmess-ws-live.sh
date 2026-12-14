#!/usr/bin/env bash

# ==========================================
# vmess-ws-live - 中转机 (B) 上的 VMess + WebSocket 入站，外观是 WebSocket-FLV 直播拉流
#
#   用户 ──VMess+WS──▶ B (sing-box) ──已有出站 (AnyTLS 等)──▶ C ──▶ 互联网
#
# - 不套 TLS，Host 填 IP：流量里没有域名，备案拦截（检查 HTTP Host / TLS SNI）没有东西可查
# - VMess 加密里层：用户访问的网站的 Host / SNI 不会在 B 的入口暴露
# - WebSocket early data：首包随握手请求一起发，新建连接不多等一个往返
# - 只改 B 端 sing-box 配置；mihomo / sing-box / Shadowrocket 等客户端无需改内核
# ==========================================

set -u

# --- 颜色定义 ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
NC='\033[0m'

# --- 全局变量 ---
SB_CONFIG="/etc/sing-box/config.json"
SB_DIR="$(dirname "$SB_CONFIG")"
SB_SERVICE="sing-box.service"
STATE_DIR="/etc/vmess-ws-live"
DEFAULT_PORT="8080"
DEFAULT_TAG="vmess-live"
EARLY_DATA=2048
EARLY_DATA_HEADER="Sec-WebSocket-Protocol"

# 可用环境变量跳过对应的交互：
#   TAG  OUTBOUND (出站 tag 或 direct)  PORT  NODE_NAME  PUBLIC_HOST  UUID  WS_PATH
TAG="${TAG:-}"
OUTBOUND="${OUTBOUND:-}"
PORT="${PORT:-}"
NODE_NAME="${NODE_NAME:-}"
PUBLIC_HOST="${PUBLIC_HOST:-}"
UUID="${UUID:-}"
WS_PATH="${WS_PATH:-}"

MERGED=""           # /etc/sing-box 下全部 .json 合并后的视图（只读）
WORK=""             # 待写入的 config.json 副本
OVERWRITE=0
OLD_PORT="" OLD_UUID="" OLD_PATH="" OLD_OUT_TAG="" OLD_OUT_CREATED="0" OLD_HOST="" OLD_NAME=""
OUT_TAG="" OUT_CREATED="0" NEW_OUT_JSON=""
LISTEN_PORT="" VMESS_UUID="" LIVE_PATH="" LINK_HOST="" LINK_NAME=""
CLEANUP_PATHS=()

# --- 辅助函数 ---

print_info()    { echo -e "${CYAN}[INFO]${NC} $1" >&2; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1" >&2; }
print_error()   { echo -e "${RED}[ERROR]${NC} $1" >&2; }
print_warn()    { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }

cleanup() {
    local p
    for p in ${CLEANUP_PATHS[@]+"${CLEANUP_PATHS[@]}"}; do
        rm -rf "$p"
    done
}
trap cleanup EXIT

new_temp() {
    local p
    p=$(mktemp "$@") || { print_error "创建临时文件失败"; exit 1; }
    CLEANUP_PATHS+=("$p")
    echo "$p"
}

show_banner() {
    echo -e "${CYAN}=========================================================="
    echo -e "${WHITE}   VMess + WebSocket 中转入站（直播流外观，抗备案拦截）"
    echo -e "${CYAN}==========================================================${NC}\n"
}

print_card() {
    local title="$1"
    shift
    echo -e "\n${GREEN}╔════════════════════════════════════════╗${NC}"
    echo -e "${GREEN}║${WHITE} $title${NC}"
    echo -e "${GREEN}╠════════════════════════════════════════╣${NC}"
    while [ $# -gt 0 ]; do
        echo -e "${GREEN}║${NC} $1"
        shift
    done
    echo -e "${GREEN}╚════════════════════════════════════════╝${NC}\n"
}

usage() {
    cat <<EOF
用法: bash $0 [命令]

  install          添加 / 重装一个 VMess+WS 入站（默认）
  info [TAG]       输出连接信息、vmess:// 链接和 mihomo 配置
  list             列出本脚本创建的入站
  remove TAG       删除入站及其路由
  help             显示本帮助

无人值守安装（未指定的项会询问）:
  TAG=vmess-live OUTBOUND=ss-relay-out PORT=8080 NODE_NAME=B-live PUBLIC_HOST=1.2.3.4 bash $0
EOF
}

check_root() {
    if [[ $EUID -ne 0 ]]; then
        print_error "请使用 root 权限运行：sudo bash $0"
        exit 1
    fi
}

check_systemd() {
    if ! command -v systemctl &>/dev/null || [[ ! -d /run/systemd/system ]]; then
        print_error "当前系统未使用 systemd，本脚本无法管理 sing-box 服务"
        exit 1
    fi
}

install_dependencies() {
    local missing=0 dep had_config=0
    for dep in jq curl ss base64 od; do
        command -v "$dep" &>/dev/null || missing=1
    done
    if [[ $missing -eq 1 ]]; then
        print_info "安装依赖 (jq, curl, iproute2)..."
        if command -v apt-get &>/dev/null; then
            apt-get update -qq && apt-get install -y -qq jq curl iproute2 coreutils ca-certificates >/dev/null
        elif command -v dnf &>/dev/null; then
            dnf install -y -q jq curl iproute coreutils ca-certificates >/dev/null
        elif command -v yum &>/dev/null; then
            yum install -y -q epel-release >/dev/null 2>&1
            yum install -y -q jq curl iproute coreutils ca-certificates >/dev/null
        fi
    fi
    for dep in jq curl ss base64 od; do
        if ! command -v "$dep" &>/dev/null; then
            print_error "缺少依赖：$dep，请手动安装后重试"
            exit 1
        fi
    done

    if command -v sing-box &>/dev/null; then
        print_info "sing-box 已安装 ($(sing-box version 2>/dev/null | head -n1))"
        return 0
    fi
    print_info "未检测到 sing-box，使用官方脚本安装..."
    [[ -s "$SB_CONFIG" ]] && had_config=1
    if ! curl -fsSL https://sing-box.app/install.sh | sh; then
        print_error "sing-box 安装失败，请检查网络或手动安装"
        exit 1
    fi
    # 安装前没有配置，那么现在这份是安装包自带的示例（含一个密码公开、监听 8080 的入站），清空后重新初始化
    if [[ $had_config -eq 0 && -f "$SB_CONFIG" ]]; then
        : > "$SB_CONFIG"
    fi
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

port_in_use() {
    [[ -n "$(ss -lntH "sport = :$1" 2>/dev/null)" ]]
}

wait_listening() {
    local i
    for (( i = 0; i < 10; i++ )); do
        port_in_use "$1" && return 0
        sleep 0.5
    done
    return 1
}

normalize_tag() {
    local normalized
    normalized=$(printf '%s' "$1" | sed 's/[^a-zA-Z0-9-]//g')
    printf '%s' "${normalized:-$2}"
}

valid_uuid() {
    [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

# 路径里不能有 ?：链接里要在路径后面拼 ?ed=
valid_ws_path() {
    [[ "$1" =~ ^/[A-Za-z0-9._~/-]*$ ]]
}

is_ip() {
    [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || "$1" == *:* ]]
}

gen_uuid() {
    if [[ -r /proc/sys/kernel/random/uuid ]]; then
        cat /proc/sys/kernel/random/uuid
    else
        sing-box generate uuid
    fi
}

gen_hex() {
    od -An -N"$1" -tx1 /dev/urandom | tr -d ' \n'
}

# 像 flv.js 等播放器拉 WebSocket-FLV 直播流的路径
gen_live_path() {
    echo "/live/$(gen_hex 4).flv"
}

get_public_ipv4() {
    local endpoint ip
    # 中转机在国内，先试国内的服务
    for endpoint in https://4.ipw.cn https://ip.3322.net https://api.ipify.org https://ifconfig.me; do
        ip=$(curl -4 -fsS --max-time 5 "$endpoint" 2>/dev/null | tr -d '[:space:]')
        if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

# 浏览器访问非 80 端口时，Host 头会带上端口；IPv6 要加方括号
ws_host_header() {
    local host="$1" port="$2"
    [[ "$host" == *:* ]] && host="[$host]"
    if [[ "$port" == "80" ]]; then
        echo "$host"
    else
        echo "$host:$port"
    fi
}

state_file() { echo "$STATE_DIR/$1.env"; }

read_state() {
    local f
    f=$(state_file "$1")
    [[ -f "$f" ]] || return 0
    grep -m1 "^$2=" "$f" | cut -d= -f2-
}

write_state() {
    mkdir -p "$STATE_DIR"
    chmod 700 "$STATE_DIR"
    umask 077
    {
        printf 'PUBLIC_HOST=%s\n' "$LINK_HOST"
        printf 'NODE_NAME=%s\n' "$LINK_NAME"
        printf 'OUT_TAG=%s\n' "$OUT_TAG"
        printf 'OUT_CREATED=%s\n' "$OUT_CREATED"
    } > "$(state_file "$TAG")"
    umask 022
}

# --- sing-box 配置 ---

init_config() {
    mkdir -p "$SB_DIR"
    if [[ ! -s "$SB_CONFIG" ]]; then
        echo '{"log":{"level":"warn"},"inbounds":[],"outbounds":[{"type":"direct","tag":"direct"}],"route":{"rules":[]}}' > "$SB_CONFIG"
    fi
    if ! jq -e . "$SB_CONFIG" >/dev/null 2>&1; then
        print_error "$SB_CONFIG 不是合法的 JSON，请先修复"
        exit 1
    fi
}

# 官方 systemd 服务以 -C /etc/sing-box 运行，会合并目录下所有 .json；读取时要看合并后的结果
load_merged() {
    local -a files
    shopt -s nullglob
    files=("$SB_DIR"/*.json)
    shopt -u nullglob
    if (( ${#files[@]} == 0 )); then
        MERGED='{"inbounds":[],"outbounds":[],"rules":[]}'
        return 0
    fi
    if ! MERGED=$(jq -s '{inbounds: [.[].inbounds[]?], outbounds: [.[].outbounds[]?], rules: [.[].route.rules[]?]}' "${files[@]}"); then
        print_error "$SB_DIR 下有无法解析的 JSON 文件"
        exit 1
    fi
}

# sing-box 安装包自带的 config.json 是一份示例，里面有个监听 [::]:8080 的 Shadowsocks 入站。
# 它的密码写死在安装包里、所有机器都一样，留着它等于开放代理，而且正好占着本脚本的默认端口
remove_sample_inbound() {
    local sample='select(.tag == null and (.password == "Gn1JUS14bLUHgv1cWDDp4A==" or .password == "8JCsPssfgS8tiRwiMlhARg=="))'
    local tmp
    if ! jq -e ".inbounds[]? | $sample" "$SB_CONFIG" >/dev/null 2>&1; then
        return 0
    fi
    tmp=$(new_temp)
    if ! jq "del(.inbounds[] | $sample)" "$SB_CONFIG" > "$tmp"; then
        print_error "移除示例入站失败"
        exit 1
    fi
    cat "$tmp" > "$SB_CONFIG"
    print_warn "已移除 sing-box 安装包自带的示例入站（8080 端口，密码公开，等于开放代理）"
    if systemctl is-active --quiet "$SB_SERVICE"; then
        if systemctl restart "$SB_SERVICE"; then
            print_success "已重启 sing-box，其他线路的端口和密码不变"
        else
            print_error "sing-box 未能重启，示例入站可能仍在运行！请修复配置后执行：systemctl restart sing-box"
        fi
    fi
}

tag_taken() {
    jq -e --arg t "$1" '[.inbounds[], .outbounds[]] | any(.tag == $t)' <<<"$MERGED" >/dev/null
}

inbound_json() {
    jq -c --arg t "$1" 'first(.inbounds[] | select(.tag == $t and .type == "vmess")) // empty' <<<"$MERGED"
}

rule_outbound() {
    jq -r --arg t "$1" '
        first(.rules[] | select(.inbound == $t or ((.inbound | type) == "array" and (.inbound | index($t)) != null)) | .outbound)
        // "(无路由规则)"' <<<"$MERGED"
}

# 修改 WORK：stage FILTER [jq 参数...]
stage() {
    local filter="$1" tmp
    shift
    tmp=$(new_temp)
    if ! jq "$@" "$filter" "$WORK" > "$tmp"; then
        print_error "生成 sing-box 配置失败"
        exit 1
    fi
    cat "$tmp" > "$WORK"
}

# 本脚本新建的出站，没有规则再用它时一并删除
stage_prune_outbound() {
    local tag="$1"
    stage 'if any((.route.rules // [])[]; .outbound == $o) then . else del(.outbounds[]? | select(.tag == $o)) end' --arg o "$tag"
}

# 用和 systemd 服务相同的目录方式检查：把 WORK 放进目录副本里跑 sing-box check
validate_work() {
    local dir out f
    dir=$(new_temp -d)
    shopt -s nullglob
    for f in "$SB_DIR"/*.json; do
        cp -p "$f" "$dir/"
    done
    shopt -u nullglob
    cp "$WORK" "$dir/$(basename "$SB_CONFIG")"
    if ! out=$(sing-box check -C "$dir" 2>&1); then
        print_error "新配置未通过 sing-box check，未做任何修改："
        echo "$out" >&2
        exit 1
    fi
}

# 写入并重启；失败时恢复原配置。参数：需要确认在监听的端口（可空）
commit_and_restart() {
    local port="${1:-}"
    cp -p "$SB_CONFIG" "${SB_CONFIG}.bak"
    cat "$WORK" > "$SB_CONFIG"
    systemctl enable "$SB_SERVICE" >/dev/null 2>&1
    if systemctl restart "$SB_SERVICE" && systemctl is-active --quiet "$SB_SERVICE" \
        && { [[ -z "$port" ]] || wait_listening "$port"; }; then
        return 0
    fi
    print_error "sing-box 启动失败，已恢复原配置。最近日志："
    journalctl -u "$SB_SERVICE" -n 20 --no-pager >&2 2>/dev/null
    cat "${SB_CONFIG}.bak" > "$SB_CONFIG"
    systemctl restart "$SB_SERVICE"
    exit 1
}

open_firewall() {
    local port="$1"
    if command -v ufw &>/dev/null && ufw status 2>/dev/null | grep -q "Status: active"; then
        ufw allow "${port}/tcp" >/dev/null 2>&1 && print_info "已在 ufw 放行 ${port}/tcp"
    fi
    if command -v firewall-cmd &>/dev/null && firewall-cmd --state &>/dev/null; then
        firewall-cmd --permanent --add-port="${port}/tcp" >/dev/null 2>&1 \
            && firewall-cmd --reload >/dev/null 2>&1 \
            && print_info "已在 firewalld 放行 ${port}/tcp"
    fi
}

# --- 交互 ---

load_old() {
    local t="$1" ib
    ib=$(inbound_json "$t")
    OLD_PORT=$(jq -r '.listen_port // empty' <<<"$ib")
    OLD_UUID=$(jq -r '.users[0].uuid // empty' <<<"$ib")
    OLD_PATH=$(jq -r '.transport.path // empty' <<<"$ib")
    OLD_OUT_TAG=$(read_state "$t" OUT_TAG)
    OLD_OUT_CREATED=$(read_state "$t" OUT_CREATED)
    OLD_OUT_CREATED="${OLD_OUT_CREATED:-0}"
    OLD_HOST=$(read_state "$t" PUBLIC_HOST)
    OLD_NAME=$(read_state "$t" NODE_NAME)
}

prompt_tag() {
    local t answer from_env=0
    [[ -n "$TAG" ]] && from_env=1
    while true; do
        if (( from_env )); then
            t="$TAG"
        else
            read -rp "   入站 Tag (英文/数字/短横线) [默认 ${DEFAULT_TAG}]: " t
            t="${t:-$DEFAULT_TAG}"
        fi
        t=$(normalize_tag "$t" "$DEFAULT_TAG")

        if [[ -f "$(state_file "$t")" && -n "$(inbound_json "$t")" ]]; then
            # 本脚本建的入站：重装时沿用 UUID、路径和端口，客户端不用重新导入
            answer="y"
            if (( ! from_env )); then
                read -rp "   '$t' 已存在，重装并沿用它的 UUID、路径和端口? [Y/n]: " answer
            fi
            if [[ ! "$answer" =~ ^[Nn]$ ]]; then
                OVERWRITE=1
                TAG="$t"
                load_old "$t"
                return 0
            fi
        elif tag_taken "$t"; then
            print_error "Tag '$t' 已被其他入站/出站使用，请换一个"
        else
            TAG="$t"
            return 0
        fi
        (( from_env )) && exit 1
    done
}

prompt_new_anytls() {
    local c_ip c_port c_pass c_sni n=2
    echo -e "\n${YELLOW}? 新建去往 C 的 AnyTLS 出站${NC}"
    read -rp "   C 地址 (IP/域名): " c_ip
    read -rp "   C 端口: " c_port
    read -rp "   C AnyTLS 密码: " c_pass
    read -rp "   C SNI (留空则不添加): " c_sni
    if [[ -z "$c_ip" || -z "$c_pass" ]]; then
        print_error "C 地址和密码不能为空"
        exit 1
    fi
    if ! valid_port "$c_port"; then
        print_error "C 端口无效：$c_port"
        exit 1
    fi
    OUT_TAG="${TAG}-out"
    while tag_taken "$OUT_TAG"; do
        OUT_TAG="${TAG}-out-${n}"
        n=$((n + 1))
    done
    NEW_OUT_JSON=$(jq -n --arg tag "$OUT_TAG" --arg server "$c_ip" --argjson port "$((10#$c_port))" \
        --arg pass "$c_pass" --arg sni "$c_sni" '{
            type: "anytls",
            tag: $tag,
            server: $server,
            server_port: $port,
            password: $pass,
            tls: ({enabled: true, insecure: true} + (if $sni != "" then {server_name: $sni} else {} end))
        }')
    OUT_CREATED=1
}

select_outbound() {
    local -a tags=() descs=()
    local t ty ad i choice def=""
    while IFS=$'\t' read -r t ty ad; do
        tags+=("$t")
        descs+=("$ty $ad")
    done < <(jq -r '.outbounds[]
        | select(.tag != null and ((.type // "") | IN("direct", "block", "dns") | not))
        | [.tag, (.type // "?"), ((.server // "") + (if .server_port then ":" + (.server_port | tostring) else "" end))]
        | @tsv' <<<"$MERGED")

    if [[ -n "$OUTBOUND" ]]; then
        if [[ "$OUTBOUND" == "direct" ]]; then
            OUT_TAG="direct"
            return 0
        fi
        for t in ${tags[@]+"${tags[@]}"}; do
            if [[ "$t" == "$OUTBOUND" ]]; then
                OUT_TAG="$t"
                [[ "$t" == "$OLD_OUT_TAG" ]] && OUT_CREATED="$OLD_OUT_CREATED"
                return 0
            fi
        done
        print_error "出站 '$OUTBOUND' 不存在"
        exit 1
    fi

    echo -e "\n${YELLOW}? 用户流量转发到哪个出站${NC}"
    for i in "${!tags[@]}"; do
        echo "     [$((i + 1))] ${tags[$i]}  (${descs[$i]})"
        [[ -z "$def" && "${tags[$i]}" == "$OLD_OUT_TAG" ]] && def=$((i + 1))
    done
    echo "     [n] 新建 AnyTLS 出站（输入 C 的信息）"
    echo "     [d] direct：从 B 直接出网（仅用于测试）"
    if [[ -z "$def" ]]; then
        if [[ "$OLD_OUT_TAG" == "direct" ]]; then
            def="d"
        elif (( ${#tags[@]} )); then
            def=1
        else
            def="n"
        fi
    fi

    while true; do
        read -rp "   请选择 [默认 ${def}]: " choice
        choice="${choice:-$def}"
        case "$choice" in
            n|N) prompt_new_anytls; return 0 ;;
            d|D) OUT_TAG="direct"; return 0 ;;
        esac
        if [[ "$choice" =~ ^[0-9]+$ ]] && (( 10#$choice >= 1 && 10#$choice <= ${#tags[@]} )); then
            OUT_TAG="${tags[$((10#$choice - 1))]}"
            [[ "$OUT_TAG" == "$OLD_OUT_TAG" ]] && OUT_CREATED="$OLD_OUT_CREATED"
            return 0
        fi
        print_error "无效选择：$choice"
    done
}

check_port() {
    local p="$1" owner
    if ! valid_port "$p"; then
        print_error "端口无效：$p"
        return 1
    fi
    p=$((10#$p))
    owner=$(jq -r --argjson p "$p" --arg self "$TAG" \
        '[.inbounds[] | select(.listen_port == $p and .tag != $self) | (.tag // "(无 tag)")] | join(", ")' <<<"$MERGED")
    if [[ -n "$owner" ]]; then
        print_error "端口 $p 已被 sing-box 入站使用：$owner"
        return 1
    fi
    # 重装时旧端口正被本入站占用，属于正常情况
    if [[ "$p" != "$OLD_PORT" ]] && port_in_use "$p"; then
        print_error "端口 $p 已被其他程序占用（如 sshd、nginx），请换一个"
        return 1
    fi
    if (( p == 80 || p == 443 )); then
        print_warn "80/443 是云厂商检查最严的端口，建议用 8080 等端口"
    fi
    return 0
}

prompt_port() {
    local p def="${OLD_PORT:-$DEFAULT_PORT}"
    if [[ -n "$PORT" ]]; then
        check_port "$PORT" || exit 1
        LISTEN_PORT=$((10#$PORT))
        return 0
    fi
    while true; do
        read -rp "   监听端口 [默认 ${def}]: " p
        p="${p:-$def}"
        if check_port "$p"; then
            LISTEN_PORT=$((10#$p))
            return 0
        fi
    done
}

resolve_identity() {
    VMESS_UUID="${UUID:-${OLD_UUID:-$(gen_uuid)}}"
    if ! valid_uuid "$VMESS_UUID"; then
        print_error "UUID 格式无效：$VMESS_UUID"
        exit 1
    fi
    LIVE_PATH="${WS_PATH:-${OLD_PATH:-$(gen_live_path)}}"
    if ! valid_ws_path "$LIVE_PATH"; then
        print_error "WS_PATH 无效：'$LIVE_PATH'（以 / 开头，只能含字母、数字和 . _ ~ / -）"
        exit 1
    fi
}

prompt_name_host() {
    local def detected=""
    def="${OLD_NAME:-$TAG}"
    LINK_NAME="$NODE_NAME"
    if [[ -z "$LINK_NAME" ]]; then
        read -rp "   节点名称 [默认 ${def}]: " LINK_NAME
        LINK_NAME="${LINK_NAME:-$def}"
    fi
    if [[ "$LINK_NAME" =~ [[:cntrl:]] ]]; then
        print_error "节点名称不能包含控制字符"
        exit 1
    fi

    LINK_HOST="$PUBLIC_HOST"
    if [[ -z "$LINK_HOST" ]]; then
        def="$OLD_HOST"
        if [[ -z "$def" ]] && detected=$(get_public_ipv4); then
            def="$detected"
        fi
        if [[ -n "$def" ]]; then
            read -rp "   用户连接用的公网 IP [默认 ${def}]: " LINK_HOST
            LINK_HOST="${LINK_HOST:-$def}"
        else
            print_warn "无法自动获取公网 IP"
            read -rp "   用户连接用的公网 IP: " LINK_HOST
        fi
    fi
    if [[ -z "$LINK_HOST" || "$LINK_HOST" =~ [[:space:]/] ]]; then
        print_error "公网地址无效：'$LINK_HOST'"
        exit 1
    fi
    if ! is_ip "$LINK_HOST"; then
        print_warn "'$LINK_HOST' 不是 IP：WebSocket 的 Host 头会带上这个域名，域名没在本机云厂商备案就会被拦截"
    fi
}

# --- 命令 ---

do_install() {
    local ib_json rule_json
    show_banner
    check_root
    check_systemd
    install_dependencies
    init_config
    remove_sample_inbound
    load_merged

    echo -e "\n${YELLOW}? 入站设置${NC}"
    prompt_tag
    select_outbound
    echo ""
    prompt_port
    resolve_identity
    prompt_name_host

    ib_json=$(jq -n --arg tag "$TAG" --argjson port "$LISTEN_PORT" --arg uuid "$VMESS_UUID" \
        --arg path "$LIVE_PATH" --argjson ed "$EARLY_DATA" --arg edh "$EARLY_DATA_HEADER" '{
            type: "vmess",
            tag: $tag,
            listen: "::",
            listen_port: $port,
            users: [ { name: "user1", uuid: $uuid, alterId: 0 } ],
            transport: {
                type: "ws",
                path: $path,
                max_early_data: $ed,
                early_data_header_name: $edh
            }
        }')
    rule_json=$(jq -n --arg ib "$TAG" --arg ob "$OUT_TAG" '{ inbound: $ib, outbound: $ob }')

    WORK=$(new_temp)
    cp "$SB_CONFIG" "$WORK"
    if (( OVERWRITE )); then
        stage 'del(.inbounds[]? | select(.tag == $t))
            | .route.rules = [(.route.rules // [])[] | select(.inbound != $t)]' --arg t "$TAG"
    fi
    if [[ -n "$NEW_OUT_JSON" ]]; then
        stage '.outbounds = ((.outbounds // []) + [$ob])' --argjson ob "$NEW_OUT_JSON"
    fi
    if [[ "$OUT_TAG" == "direct" ]] && ! jq -e '.outbounds | any(.tag == "direct")' <<<"$MERGED" >/dev/null; then
        stage '.outbounds = ((.outbounds // []) + [{type: "direct", tag: "direct"}])'
    fi
    stage '.inbounds = ((.inbounds // []) + [$ib])' --argjson ib "$ib_json"
    # 放在规则最前面：只匹配本入站，不受其他规则（如兜底规则）影响
    stage '.route = (.route // {}) | .route.rules = [$r] + (.route.rules // [])' --argjson r "$rule_json"
    # 重装时换了出站，之前由本脚本新建、现在没人用的出站一并删除
    if (( OVERWRITE )) && [[ "$OLD_OUT_CREATED" == "1" && -n "$OLD_OUT_TAG" && "$OLD_OUT_TAG" != "$OUT_TAG" ]]; then
        stage_prune_outbound "$OLD_OUT_TAG"
    fi

    validate_work
    print_info "写入配置并重启 sing-box（B 上现有连接会短暂中断）..."
    commit_and_restart "$LISTEN_PORT"
    write_state
    open_firewall "$LISTEN_PORT"

    print_success "VMess+WS 入站已启动：${TAG} (:${LISTEN_PORT}) → ${OUT_TAG}"
    show_info "$TAG"
    print_warn "云厂商的安全组 / 防火墙也需放行 TCP ${LISTEN_PORT}"
    print_warn "不要给这个入站加 TLS 或域名：SNI / Host 里一出现未备案域名就会被拦截"
    print_warn "管理命令：bash $0 {info|list|remove|help}"
}

show_info() {
    local tag="$1" ib port uuid path ed out host name header link_path vmess_json uri q_name
    load_merged
    ib=$(inbound_json "$tag")
    if [[ -z "$ib" ]]; then
        print_error "找不到 VMess 入站 '$tag'"
        exit 1
    fi
    port=$(jq -r '.listen_port' <<<"$ib")
    uuid=$(jq -r '.users[0].uuid' <<<"$ib")
    path=$(jq -r '.transport.path // "/"' <<<"$ib")
    ed=$(jq -r '.transport.max_early_data // 0' <<<"$ib")
    out=$(rule_outbound "$tag")
    name=$(read_state "$tag" NODE_NAME)
    name="${name:-$tag}"

    host="${PUBLIC_HOST:-$(read_state "$tag" PUBLIC_HOST)}"
    if [[ -z "$host" ]] && ! host=$(get_public_ipv4); then
        read -rp "   用户连接用的公网 IP: " host
        [[ -n "$host" ]] || { print_error "公网地址为空"; exit 1; }
    fi
    header=$(ws_host_header "$host" "$port")

    link_path="$path"
    (( ed > 0 )) && link_path="${path}?ed=${ed}"

    # v2rayN 格式：base64(JSON)。mihomo 导入时会把 ?ed= 转成 max-early-data
    vmess_json=$(jq -cn --arg ps "$name" --arg add "$host" --arg port "$port" --arg id "$uuid" \
        --arg host "$header" --arg path "$link_path" \
        '{v: "2", ps: $ps, add: $add, port: $port, id: $id, aid: "0", scy: "auto",
          net: "ws", type: "none", host: $host, path: $path, tls: "", sni: "", alpn: "", fp: ""}')
    uri="vmess://$(printf '%s' "$vmess_json" | base64 | tr -d '\n')"

    print_card "B 端 VMess+WS 入站 (给用户)" \
        "地址     : $host" \
        "端口     : $port" \
        "UUID     : $uuid" \
        "alterId  : 0    加密: auto" \
        "传输     : ws   路径: $path" \
        "Host     : $header" \
        "Early data: $ed (头: $EARLY_DATA_HEADER)" \
        "TLS      : 关闭" \
        "转发到   : $out"

    echo -e "${CYAN}VMess URI (一键导入链接):${NC}"
    echo -e "${GREEN}${uri}${NC}\n"

    # JSON 字符串本身就是合法的 YAML 双引号标量，用 jq 生成可以安全转义任意节点名
    q_name=$(jq -n --arg v "$name" '$v')
    echo -e "${CYAN}mihomo 配置 (粘到 proxies 下):${NC}"
    cat <<EOF
proxies:
  - name: ${q_name}
    type: vmess
    server: $(jq -n --arg v "$host" '$v')
    port: ${port}
    uuid: ${uuid}
    alterId: 0
    cipher: auto
    udp: true
    xudp: true
    network: ws
    ws-opts:
      path: $(jq -n --arg v "$path" '$v')
      headers:
        Host: $(jq -n --arg v "$header" '$v')
EOF
    if (( ed > 0 )); then
        cat <<EOF
      max-early-data: ${ed}
      early-data-header-name: ${EARLY_DATA_HEADER}
EOF
    fi
    echo ""
}

our_tags() {
    local f
    shopt -s nullglob
    for f in "$STATE_DIR"/*.env; do
        basename "$f" .env
    done
    shopt -u nullglob
}

do_info() {
    local tag="${1:-}"
    local -a tags
    if [[ -z "$tag" ]]; then
        mapfile -t tags < <(our_tags)
        if (( ${#tags[@]} == 1 )); then
            tag="${tags[0]}"
        elif (( ${#tags[@]} == 0 )); then
            print_error "还没有用本脚本创建过入站，请先执行安装"
            exit 1
        else
            do_list
            print_error "有多个入站，请指定：bash $0 info TAG"
            exit 1
        fi
    fi
    show_info "$tag"
}

do_list() {
    local tag ib
    load_merged
    echo -e "${CYAN}本脚本创建的入站：${NC}"
    while read -r tag; do
        [[ -n "$tag" ]] || continue
        ib=$(inbound_json "$tag")
        if [[ -z "$ib" ]]; then
            echo "  $tag  (配置中已不存在)"
        else
            echo "  $tag  :$(jq -r '.listen_port' <<<"$ib")  $(jq -r '.transport.path' <<<"$ib")  → $(rule_outbound "$tag")"
        fi
    done < <(our_tags)
}

do_remove() {
    local tag="${1:-}" answer out_tag out_created port
    if [[ -z "$tag" ]]; then
        print_error "用法：bash $0 remove TAG"
        do_list
        exit 1
    fi
    tag=$(normalize_tag "$tag" "$tag")
    if [[ ! -f "$(state_file "$tag")" ]]; then
        print_error "'$tag' 不是本脚本创建的入站，不做处理"
        exit 1
    fi
    read -rp "确认删除入站 '$tag' 及其路由? [y/N]: " answer
    if [[ ! "$answer" =~ ^[Yy]$ ]]; then
        print_info "已取消"
        exit 0
    fi
    check_systemd
    load_merged
    port=$(jq -r '.listen_port // empty' <<<"$(inbound_json "$tag")")
    out_tag=$(read_state "$tag" OUT_TAG)
    out_created=$(read_state "$tag" OUT_CREATED)

    WORK=$(new_temp)
    cp "$SB_CONFIG" "$WORK"
    stage 'del(.inbounds[]? | select(.tag == $t))
        | .route.rules = [(.route.rules // [])[] | select(.inbound != $t)]' --arg t "$tag"
    if [[ "$out_created" == "1" && -n "$out_tag" ]]; then
        stage_prune_outbound "$out_tag"
    fi
    validate_work
    commit_and_restart ""
    rm -f "$(state_file "$tag")"
    print_success "已删除入站 '$tag'"
    [[ -n "$port" ]] && print_info "如之前在防火墙 / 安全组放行过 TCP ${port}，可以手动关闭"
}

case "${1:-install}" in
    install)          do_install ;;
    info)             check_root; do_info "${2:-}" ;;
    list)             check_root; do_list ;;
    remove|uninstall) check_root; do_remove "${2:-}" ;;
    help|-h|--help)   usage ;;
    *)                usage; exit 1 ;;
esac
