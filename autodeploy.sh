#!/bin/bash

# ==========================================
# autodeploy - 聚合入口：内置 sing-box SS-2022 → AnyTLS 的 B/C 部署，
# 并从菜单调用仓库里的其他脚本（anytls-go 出口、SS-2022 出口、Reality 变体、Alpine 出口）
# ==========================================

# --- 颜色定义 ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
WHITE='\033[1;37m'
NC='\033[0m'

# --- 全局变量 ---
SB_CONFIG="/etc/sing-box/config.json"
SB_CERT_DIR="/etc/sing-box/certs"

# --- 辅助函数 ---

show_banner() {
    clear 2>/dev/null || true
    echo -e "${CYAN} ══════════════════════════════════════════════════════${NC}"
    echo -e "${WHITE}   autodeploy · B 中转 / C 出口一键部署 v3.1${NC}"
    echo -e "${CYAN} ══════════════════════════════════════════════════════${NC}"
    echo ""
}

print_info() { echo -e "${CYAN}[INFO]${NC} $1" >&2; }
print_success() { echo -e "${GREEN}[SUCCESS]${NC} $1" >&2; }
print_error() { echo -e "${RED}[ERROR]${NC} $1" >&2; }
print_warn() { echo -e "${YELLOW}[WARN]${NC} $1" >&2; }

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

check_root() {
    if [[ $EUID -ne 0 ]]; then
        print_error "请使用 root 权限运行：sudo ./autodeploy.sh"
        exit 1
    fi
}

install_dependencies() {
    # 安装 jq, openssl, curl
    if ! command -v jq &> /dev/null || ! command -v openssl &> /dev/null || ! command -v curl &> /dev/null; then
        print_info "Installing dependencies (jq, openssl, curl)..."
        if [ -x "$(command -v apt)" ]; then
            apt update -qq && apt install -y jq openssl curl wget tar > /dev/null
        elif [ -x "$(command -v yum)" ]; then
            yum install -y epel-release > /dev/null
            yum install -y jq openssl curl wget tar > /dev/null
        fi
    fi

    for dep in jq openssl curl; do
        if ! command -v "$dep" &> /dev/null; then
            print_error "缺少依赖：$dep"
            exit 1
        fi
    done

    # 检查并安装 Sing-box
    if command -v sing-box &> /dev/null; then
        print_success "Sing-box 已安装 ($(sing-box version 2>/dev/null | head -n1))"
    else
        print_info "安装 Sing-box..."
        local had_config=0
        [ -s "$SB_CONFIG" ] && had_config=1
        if curl -fsSL https://sing-box.app/install.sh | sh; then
            print_success "Sing-box 安装完成"
            # 安装前没有配置，那么现在这份就是安装包自带的示例。清空后由初始化步骤写入本脚本自己的配置
            if [ "$had_config" -eq 0 ] && [ -f "$SB_CONFIG" ]; then
                : > "$SB_CONFIG"
            fi
        else
            print_error "安装失败！请检查网络连接或手动安装"
            exit 1
        fi
    fi

    # 创建证书目录
    mkdir -p "$SB_CERT_DIR"

    remove_sample_inbound
}

gen_ss2022_key() { openssl rand -base64 16; }
gen_anytls_pass() { openssl rand -base64 16; }

base64_no_wrap() { printf '%s' "$1" | base64 | tr -d '\n'; }

url_encode() {
    local value="$1"
    local encoded=""
    local char hex i
    local LC_ALL=C
    for (( i = 0; i < ${#value}; i++ )); do
        char="${value:i:1}"
        case "$char" in
            [a-zA-Z0-9.~_-]) encoded+="$char" ;;
            *) printf -v hex '%%%02X' "'$char"; encoded+="$hex" ;;
        esac
    done
    printf '%s' "$encoded"
}

valid_port() {
    [[ "$1" =~ ^[0-9]+$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 ))
}

require_valid_port() {
    local port="$1"
    local label="$2"
    if ! valid_port "$port"; then
        print_error "${label}无效：$port"
        exit 1
    fi
}

normalize_tag() {
    local raw="$1"
    local fallback="$2"
    local normalized
    normalized=$(printf '%s' "$raw" | sed 's/[^a-zA-Z0-9-]//g')
    printf '%s' "${normalized:-$fallback}"
}

get_public_ipv4() {
    local endpoint public_ip
    for endpoint in https://api.ipify.org https://ifconfig.me https://icanhazip.com; do
        public_ip=$(curl -4 -fsS --max-time 5 "$endpoint" 2>/dev/null | tr -d '[:space:]')
        if [[ "$public_ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
            echo "$public_ip"
            return 0
        fi
    done
    return 1
}

prompt_public_host() {
    local label="$1"
    local public_host
    if public_host=$(get_public_ipv4); then
        echo "$public_host"
        return 0
    fi

    print_warn "无法自动获取公网 IP"
    read -p "   ${label}公网 Host/IP: " public_host
    if [[ -z "$public_host" ]]; then
        print_error "公网地址为空，无法生成有效 URI"
        exit 1
    fi
    echo "$public_host"
}

apply_config_update() {
    local filter="$1"
    local tmp
    tmp=$(mktemp) || { print_error "创建临时配置文件失败"; exit 1; }

    if ! jq "$filter" "$SB_CONFIG" > "$tmp"; then
        rm -f "$tmp"
        print_error "写入 sing-box 配置失败"
        exit 1
    fi

    if ! mv "$tmp" "$SB_CONFIG"; then
        rm -f "$tmp"
        print_error "替换 sing-box 配置失败"
        exit 1
    fi
}

# sing-box 安装包自带的 config.json 是一份示例，里面有个监听 [::]:8080 的 Shadowsocks 入站。
# 它的密码写死在安装包里、所有机器都一样，留着它等于开放代理，所以发现就移除。
# 只删没有 tag 且使用这两个密码的入站（1.12 起 / 1.11 及以前），本脚本添加的线路都有 tag，不受影响
remove_sample_inbound() {
    local sample='select(.tag == null and (.password == "Gn1JUS14bLUHgv1cWDDp4A==" or .password == "8JCsPssfgS8tiRwiMlhARg=="))'
    if ! jq -e ".inbounds[]? | $sample" "$SB_CONFIG" >/dev/null 2>&1; then
        return 0
    fi

    apply_config_update "del(.inbounds[] | $sample)"
    print_warn "已移除 sing-box 安装包自带的示例入站（8080 端口，密码公开，等于开放代理）"

    # 服务正在运行时，重启之后 8080 才会真正关闭
    if systemctl is-active --quiet sing-box.service; then
        if sing-box check -C "$(dirname "$SB_CONFIG")" && systemctl restart sing-box.service; then
            print_success "已重启 sing-box，其他线路的端口和密码不变"
        else
            print_error "sing-box 未能重启，示例入站可能仍在运行！请修复配置后执行：systemctl restart sing-box"
        fi
    fi
}

# 生成自签证书 (用于 C 端)
gen_self_signed_cert() {
    local cn_name="internal.anytls"
    local key_path="$SB_CERT_DIR/anytls.key"
    local crt_path="$SB_CERT_DIR/anytls.crt"

    print_info "Generating Self-Signed Cert..."
    openssl req -x509 -newkey rsa:2048 -nodes -sha256 \
        -keyout "$key_path" -out "$crt_path" -days 3650 \
        -subj "/CN=$cn_name" >/dev/null 2>&1
    
    chmod 644 "$crt_path"
    chmod 600 "$key_path"
    echo "$crt_path|$key_path"
}

# 生成 Shadowsocks URI
gen_ss_uri() {
    local method="$1"
    local password="$2"
    local host="$3"
    local port="$4"
    local name="${5:-ss2anytls-SS}"

    # Base64编码 method:password
    local userinfo="${method}:${password}"
    local encoded
    encoded=$(base64_no_wrap "$userinfo")

    # URL编码节点名称
    local encoded_name
    encoded_name=$(url_encode "$name")

    # 生成完整URI
    echo "ss://${encoded}@${host}:${port}?udp=1#${encoded_name}"
}

# 生成 AnyTLS URI (用于 C 端导入)
gen_anytls_uri() {
    local password="$1"
    local host="$2"
    local port="$3"
    local name="${4:-ss2anytls-AnyTLS}"
    local sni="$5"

    local encoded_userinfo
    # AnyTLS URI 的 auth 是实际密码，base64 密码里的保留字符需要百分号编码
    encoded_userinfo=$(url_encode "$password")

    # URL编码节点名称
    local encoded_name
    encoded_name=$(url_encode "$name")

    # 生成完整URI
    if [[ -n "$sni" ]]; then
        local encoded_sni
        encoded_sni=$(url_encode "$sni")
        echo "anytls://${encoded_userinfo}@${host}:${port}?insecure=1&sni=${encoded_sni}#${encoded_name}"
    else
        echo "anytls://${encoded_userinfo}@${host}:${port}?insecure=1#${encoded_name}"
    fi
}

# 检查 tag 是否存在
check_tag_exists() {
    local tag="$1"
    if jq -e ".inbounds[]? | select(.tag == \"$tag\")" "$SB_CONFIG" >/dev/null 2>&1; then
        return 0  # 存在
    fi
    if jq -e ".outbounds[]? | select(.tag == \"$tag\")" "$SB_CONFIG" >/dev/null 2>&1; then
        return 0  # 存在
    fi
    return 1  # 不存在
}

# --- 逻辑 C: 出口端 (Pure AnyTLS Server) ---

logic_C() {
    echo -e "${WHITE}>>> Mode: ${CYAN}C. 出口机器 (Exit / Server C)${NC}"
    echo -e "${WHITE}    Role: Inbound (Pure AnyTLS + Self-Signed Cert)${NC}"
    echo -e "${YELLOW}    [Feature] Supports adding MULTIPLE inbounds.${NC}"
    
    install_dependencies

    # 初始化配置（如果不存在）
    if [ ! -f "$SB_CONFIG" ] || [ ! -s "$SB_CONFIG" ]; then
        echo '{"log":{"level":"warn"},"inbounds":[],"outbounds":[{"type":"direct","tag":"direct"}]}' > "$SB_CONFIG"
    fi
    
    # 备份现有配置
    if [ -f "$SB_CONFIG" ]; then
        print_info "Config exists. Appending new inbound..."
        cp "$SB_CONFIG" "${SB_CONFIG}.bak"
    fi

    # 端口和Tag设置
    read -p "   Set Listen Port [Default 8443]: " listen_port
    listen_port=${listen_port:-8443}
    require_valid_port "$listen_port" "C 端监听端口"

    # SNI server_name 设置（可选）
    read -p "   SNI Server Name (留空则不添加): " sni_server_name
    sni_server_name=${sni_server_name:-""}
    
    # 检查端口冲突
    if jq -e ".inbounds[]? | select(.listen_port == $listen_port)" "$SB_CONFIG" >/dev/null 2>&1; then
        print_error "端口 $listen_port 已被占用！"
        jq -r '.inbounds[] | "  Port: \(.listen_port) - Tag: \(.tag)"' "$SB_CONFIG"
        exit 1
    fi
    
    # 让用户输入 tag 名称
    while true; do
        read -p "   Tag Name (英文/数字/短横线) [anytls-in]: " user_tag
        user_tag=${user_tag:-"anytls-in"}
        # 清理 tag，只保留字母数字和短横线
        user_tag=$(normalize_tag "$user_tag" "anytls-in")
        
        # 检查 tag 是否已存在
        if check_tag_exists "$user_tag"; then
            print_warn "Tag '$user_tag' 已存在！"
            read -p "   是否覆盖现有配置? [y/N]: " overwrite
            if [[ "$overwrite" =~ ^[Yy]$ ]]; then
                # 删除旧的 inbound
                apply_config_update "del(.inbounds[] | select(.tag == \"$user_tag\"))"
                print_success "已删除旧配置"
                break
            else
                print_info "请重新输入不同的 Tag 名称"
                continue
            fi
        else
            break
        fi
    done

    # 1. 生成证书
    cert_paths=$(gen_self_signed_cert)
    crt_path=${cert_paths%%|*}
    key_path=${cert_paths#*|}

    # 2. 生成密码
    anytls_password=$(gen_anytls_pass)

    print_info "Appending AnyTLS Inbound via jq..."

    # 构造 Inbound (AnyTLS)
    if [[ -n "$sni_server_name" ]]; then
        json_ib=$(jq -n \
            --arg tag "$user_tag" \
            --arg port "$listen_port" \
            --arg pass "$anytls_password" \
            --arg crt "$crt_path" \
            --arg key "$key_path" \
            --arg sni "$sni_server_name" \
            '{
                type: "anytls",
                tag: $tag,
                listen: "::",
                listen_port: ($port|tonumber),
                users: [ { name: "user1", password: $pass } ],
                tls: {
                    enabled: true,
                    certificate_path: $crt,
                    key_path: $key,
                    server_name: $sni
                }
            }')
    else
        json_ib=$(jq -n \
            --arg tag "$user_tag" \
            --arg port "$listen_port" \
            --arg pass "$anytls_password" \
            --arg crt "$crt_path" \
            --arg key "$key_path" \
            '{
                type: "anytls",
                tag: $tag,
                listen: "::",
                listen_port: ($port|tonumber),
                users: [ { name: "user1", password: $pass } ],
                tls: {
                    enabled: true,
                    certificate_path: $crt,
                    key_path: $key
                }
            }')
    fi

    # 写入配置
    apply_config_update ".inbounds += [$json_ib]"
    
    # 确保有 direct outbound
    if ! jq -e '.outbounds[]? | select(.tag == "direct")' "$SB_CONFIG" >/dev/null 2>&1; then
        apply_config_update '.outbounds += [{"type":"direct","tag":"direct"}]'
    fi

    # 启用并重启服务
    systemctl enable sing-box.service >/dev/null 2>&1
    
    if systemctl restart sing-box.service; then
        public_ip=$(prompt_public_host "C 端")

        print_success "Server C Inbound Added!"

        # 生成 AnyTLS URI
        anytls_uri=$(gen_anytls_uri "$anytls_password" "$public_ip" "$listen_port" "$user_tag" "$sni_server_name")

        # 根据是否有 server_name 动态生成输出
        if [[ -n "$sni_server_name" ]]; then
            print_card "Copy to Server B" \
                "IP          : $public_ip" \
                "Port        : $listen_port" \
                "Password    : $anytls_password" \
                "SNI server name : $sni_server_name" \
                "Tag         : $user_tag"
        else
            print_card "Copy to Server B" \
                "IP       : $public_ip" \
                "Port     : $listen_port" \
                "Password : $anytls_password" \
                "Tag      : $user_tag"
        fi

        # 打印 AnyTLS URI
        echo -e "${CYAN}╔════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${CYAN}║${WHITE} AnyTLS URI (一键导入链接)${CYAN}                              ║${NC}"
        echo -e "${CYAN}╠════════════════════════════════════════════════════════════╣${NC}"
        echo -e "${CYAN}║${NC} ${GREEN}$anytls_uri${NC}"
        echo -e "${CYAN}╚════════════════════════════════════════════════════════════╝${NC}\n"

        # 引导步骤
        echo -e "${YELLOW}╔══════════════════════════════════════════════╗${NC}"
        echo -e "${YELLOW}║${WHITE}  下一步操作指引 (Next Steps)${YELLOW}              ║${NC}"
        echo -e "${YELLOW}╠══════════════════════════════════════════════╣${NC}"
        echo -e "${YELLOW}║${NC}  1. 复制上方的 IP、Port、Password           ${YELLOW}║${NC}"
        echo -e "${YELLOW}║${NC}  2. 登录到服务器 B (中转服务器)             ${YELLOW}║${NC}"
        echo -e "${YELLOW}║${NC}  3. 运行本脚本：部署 B 中转 → 1            ${YELLOW}║${NC}"
        echo -e "${YELLOW}║${NC}  4. 粘贴上方信息以建立 B → C 隧道           ${YELLOW}║${NC}"
        echo -e "${YELLOW}║${NC}  5. 可再次运行本脚本添加更多 C 端口         ${YELLOW}║${NC}"
        echo -e "${YELLOW}╚══════════════════════════════════════════════╝${NC}\n"

        print_warn "若配置无法使用，可访问 /etc/sing-box/config.json.bak 退回之前配置"
    else
        print_error "服务启动失败！Restoring backup..."
        cp "${SB_CONFIG}.bak" "$SB_CONFIG" 2>/dev/null
        systemctl restart sing-box.service
        journalctl -u sing-box.service -n 20 --no-pager
    fi
}

# --- 逻辑 B: 中转端 (Incremental Relay) ---

logic_B() {
    echo -e "${WHITE}>>> Mode: ${CYAN}B. 中转机器 (Relay / Server B)${NC}"
    echo -e "${WHITE}    Role: SS-2022 -> AnyTLS Tunnel -> C${NC}"
    echo -e "${YELLOW}    [Feature] Supports adding MULTIPLE C-nodes.${NC}"
    
    install_dependencies

    # 初始化配置
    if [ ! -f "$SB_CONFIG" ] || [ ! -s "$SB_CONFIG" ]; then
        echo '{ "log": {"level":"warn"}, "inbounds":[], "outbounds":[{"type":"direct","tag":"direct"}], "route":{"rules":[]} }' > "$SB_CONFIG"
    fi
    
    # 备份现有配置
    if [ -f "$SB_CONFIG" ]; then
        print_info "Config exists. Appending new route..."
        cp "$SB_CONFIG" "${SB_CONFIG}.bak"
    fi

    # 1. 输入 C 端信息
    echo -e "\n${YELLOW}? Target Server C Info${NC}"
    read -p "   C Server IP: " c_ip
    read -p "   C Server Port: " c_port
    read -p "   C AnyTLS Password: " c_pass
    read -p "   C SNI Server Name (留空则不添加): " c_server_name
    c_server_name=${c_server_name:-""}

    if [[ -z "$c_ip" || -z "$c_pass" ]]; then print_error "Empty input!"; exit 1; fi
    require_valid_port "$c_port" "C 端端口"

    # 2. B 端入站设置
    echo -e "\n${YELLOW}? Local Inbound Settings${NC}"
    read -p "   Local Listen Port [Random]: " local_port
    local_port=${local_port:-$(shuf -i 20000-30000 -n 1)}
    require_valid_port "$local_port" "B 端本地监听端口"
    
    # 让用户输入 tag 名称（不再添加时间戳）
    while true; do
        read -p "   Tag Name (英文/数字/短横线) [ss-relay]: " user_tag
        user_tag=${user_tag:-"ss-relay"}
        # 清理 tag，只保留字母数字和短横线
        user_tag=$(normalize_tag "$user_tag" "ss-relay")
        
        ib_tag="${user_tag}-in"
        ob_tag="${user_tag}-out"
        
        # 检查 tag 是否已存在
        if check_tag_exists "$ib_tag" || check_tag_exists "$ob_tag"; then
            print_warn "Tag '$user_tag' 已存在！"
            read -p "   是否覆盖现有配置? [y/N]: " overwrite
            if [[ "$overwrite" =~ ^[Yy]$ ]]; then
                # 删除旧的 inbound/outbound/route
                apply_config_update "del(.inbounds[] | select(.tag == \"$ib_tag\"))"
                apply_config_update "del(.outbounds[] | select(.tag == \"$ob_tag\"))"
                apply_config_update "del(.route.rules[] | select(.inbound == \"$ib_tag\"))"
                print_success "已删除旧配置"
                break
            else
                print_info "请重新输入不同的 Tag 名称"
                continue
            fi
        else
            break
        fi
    done
    
    read -p "   Node Display Name [ss2anytls-SS]: " node_name
    node_name=${node_name:-"ss2anytls-SS"}
    local_ss_pass=$(gen_ss2022_key)

    print_info "Appending Config via jq..."

    # --- 构造 Inbound (SS-2022) ---
    json_ib=$(jq -n \
        --arg tag "$ib_tag" \
        --arg port "$local_port" \
        --arg pass "$local_ss_pass" \
        '{
            type: "shadowsocks",
            tag: $tag,
            listen: "::",
            listen_port: ($port|tonumber),
            method: "2022-blake3-aes-128-gcm",
            password: $pass,
            multiplex: { enabled: false, padding: false }
        }')

    # --- 构造 Outbound (Pure AnyTLS) ---
    if [[ -n "$c_server_name" ]]; then
        json_ob=$(jq -n \
            --arg tag "$ob_tag" \
            --arg server "$c_ip" \
            --arg port "$c_port" \
            --arg pass "$c_pass" \
            --arg sni "$c_server_name" \
            '{
                type: "anytls",
                tag: $tag,
                server: $server,
                server_port: ($port|tonumber),
                password: $pass,
                tls: {
                    enabled: true,
                    insecure: true,
                    server_name: $sni
                }
            }')
    else
        json_ob=$(jq -n \
            --arg tag "$ob_tag" \
            --arg server "$c_ip" \
            --arg port "$c_port" \
            --arg pass "$c_pass" \
            '{
                type: "anytls",
                tag: $tag,
                server: $server,
                server_port: ($port|tonumber),
                password: $pass,
                tls: {
                    enabled: true,
                    insecure: true
                }
            }')
    fi

    # --- 构造 Route Rule ---
    json_rule=$(jq -n --arg ib "$ib_tag" --arg ob "$ob_tag" '{ inbound: $ib, outbound: $ob }')

    # --- 写入 ---
    apply_config_update ".inbounds += [$json_ib]"
    apply_config_update ".outbounds += [$json_ob]"
    apply_config_update ".route.rules += [$json_rule]"

    # 启用并重启服务
    systemctl enable sing-box.service >/dev/null 2>&1
    
    if systemctl restart sing-box.service; then
        pub_ip=$(prompt_public_host "B 端")
        
        # 生成 SS URI
        ss_uri=$(gen_ss_uri "2022-blake3-aes-128-gcm" "$local_ss_pass" "$pub_ip" "$local_port" "$node_name")
        
        print_success "Route Added! You can run this again to add another C."
        print_card "Client Config (Give to User)" \
            "B Host     : $pub_ip" \
            "B Port     : $local_port" \
            "Password   : $local_ss_pass" \
            "Method     : 2022-blake3-aes-128-gcm" \
            "Tag        : $ib_tag → $ob_tag"
        
        # 打印 SS URI
        echo -e "${CYAN}╔════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${CYAN}║${WHITE} Shadowsocks URI (一键导入链接)${CYAN}                           ║${NC}"
        echo -e "${CYAN}╠════════════════════════════════════════════════════════════╣${NC}"
        echo -e "${CYAN}║${NC} ${GREEN}$ss_uri${NC}"
        echo -e "${CYAN}╚════════════════════════════════════════════════════════════╝${NC}\n"
        
        print_warn "复制上方 URI 链接，在客户端使用一键导入功能即可使用"
        print_warn "若配置无法使用，可访问 /etc/sing-box/config.json.bak 退回之前配置"

        
    else
        print_error "Failed. Restoring backup..."
        cp "${SB_CONFIG}.bak" "$SB_CONFIG"
        systemctl restart sing-box.service
        journalctl -u sing-box.service -n 10 --no-pager
    fi
}

# ==========================================
# 聚合入口：从菜单或命令行调用仓库里的其他脚本
# ==========================================

# 其他脚本从这里下载。仓库 fork 或要试某个分支时可以改：
#   AUTODEPLOY_REPO=you/autodeploy AUTODEPLOY_REF=dev bash autodeploy.sh
AUTODEPLOY_REPO="${AUTODEPLOY_REPO:-Cyli00/autodeploy}"
AUTODEPLOY_REF="${AUTODEPLOY_REF:-main}"

# 各出口脚本安装后的固定位置，用来显示本机状态
ANYTLS_BIN="/usr/local/bin/anytls-server"
ANYTLS_CONF="/etc/anytls/config.env"
SS_BIN="/usr/local/bin/ssserver"
SS_CONF="/etc/ss2022-exit/config.env"
LEGACY_ALPINE_SERVICE="/etc/init.d/anytls"

# 本次运行中已经找到的子脚本，避免同一个脚本重复下载
declare -A RESOLVED_SCRIPTS=()

# 子脚本放在本脚本旁边；用 bash <(curl ...) 这类方式运行、本脚本不是普通文件时，放到固定目录
script_dir() {
    local self="${BASH_SOURCE[0]}"
    if [[ -f "$self" ]]; then
        (cd "$(dirname "$self")" && pwd)
    else
        echo "/usr/local/share/autodeploy"
    fi
}

# 找到子脚本并输出它的路径：
# - 在仓库的 git 工作区里运行（或设置了 AUTODEPLOY_OFFLINE=1）时，直接用旁边的文件，保证与本脚本同一版本
# - 否则下载最新版到本脚本旁边（先下到临时文件并做语法检查，通过才替换），下载失败时退回已有的本地副本
resolve_script() {
    local name="$1"
    local interp="$2"
    local dir local_copy url tmp

    dir=$(script_dir)
    local_copy="$dir/$name"

    if [[ -f "$local_copy" ]] && { [[ -e "$dir/.git" ]] || [[ "${AUTODEPLOY_OFFLINE:-0}" == "1" ]]; }; then
        echo "$local_copy"
        return 0
    fi

    if command -v curl &> /dev/null && mkdir -p "$dir" 2>/dev/null && tmp=$(mktemp "$dir/.${name}.XXXXXX" 2>/dev/null); then
        url="https://raw.githubusercontent.com/${AUTODEPLOY_REPO}/${AUTODEPLOY_REF}/${name}"
        print_info "下载 $name ($AUTODEPLOY_REPO@$AUTODEPLOY_REF)..."
        if curl -fsSL --max-time 30 "$url" -o "$tmp" \
            && [[ -s "$tmp" ]] \
            && head -n 1 "$tmp" | grep -q '^#!' \
            && "$interp" -n "$tmp" 2>/dev/null \
            && chmod 755 "$tmp" \
            && mv -f "$tmp" "$local_copy"; then
            print_success "已保存到 $local_copy"
            echo "$local_copy"
            return 0
        fi
        rm -f "$tmp"
    fi

    if [[ -f "$local_copy" ]]; then
        print_warn "下载 $name 失败，使用本地已有的副本：$local_copy"
        echo "$local_copy"
        return 0
    fi

    print_error "无法获取 $name：请检查网络，或把它和本脚本放在同一目录后重试"
    return 1
}

script_path() {
    local name="$1" interp="$2"
    if [[ -z "${RESOLVED_SCRIPTS[$name]:-}" ]]; then
        RESOLVED_SCRIPTS[$name]=$(resolve_script "$name" "$interp") || return 1
    fi
    echo "${RESOLVED_SCRIPTS[$name]}"
}

# 命令行用法：交给子脚本后不再回来（exec），退出码就是子脚本的
exec_script() {
    local name="$1" interp="$2" path
    shift 2
    path=$(script_path "$name" "$interp") || exit 1
    exec "$interp" "$path" "$@"
}

# 菜单用法：运行子脚本，结束后回到菜单
run_script() {
    local name="$1" interp="$2" path
    shift 2
    path=$(script_path "$name" "$interp") || return 1
    echo ""
    "$interp" "$path" "$@"
}

# --- 本机状态 ---

init_system() {
    if command -v systemctl &> /dev/null && [[ -d /run/systemd/system ]]; then
        echo systemd
    elif command -v rc-service &> /dev/null; then
        echo openrc
    else
        echo none
    fi
}

service_running() {
    case "$(init_system)" in
        systemd) systemctl is-active --quiet "$1" ;;
        openrc)  rc-service "$1" status >/dev/null 2>&1 ;;
        *)       return 1 ;;
    esac
}

conf_value() {
    [[ -r "$1" ]] || return 0
    grep -m1 "^$2=" "$1" | cut -d= -f2-
}

anytls_installed()  { [[ -x "$ANYTLS_BIN" && -f "$ANYTLS_CONF" ]]; }
ss2022_installed()  { [[ -x "$SS_BIN" && -f "$SS_CONF" ]]; }
singbox_installed() { command -v sing-box &> /dev/null; }

run_state() {
    if service_running "$1"; then
        echo -e "${GREEN}运行中${NC}"
    else
        echo -e "${RED}未运行${NC}"
    fi
}

quic_state() {
    if [[ "$(conf_value "$ANYTLS_CONF" REJECT_QUIC)" == "0" ]]; then
        echo "放行"
    else
        echo "拒绝"
    fi
}

singbox_inbound_count() {
    if command -v jq &> /dev/null && [[ -s "$SB_CONFIG" ]]; then
        jq '[.inbounds[]? | select(.tag != null)] | length' "$SB_CONFIG" 2>/dev/null
    fi
}

show_status() {
    local count any=0
    echo -e "${WHITE} 本机已安装${NC}"
    if anytls_installed; then
        any=1
        echo -e "  AnyTLS 出口 · anytls-go    $(run_state anytls-server)  端口 $(conf_value "$ANYTLS_CONF" LISTEN_PORT)  每 $(conf_value "$ANYTLS_CONF" ROTATE_INTERVAL) 分钟轮换  QUIC $(quic_state)"
    fi
    if ss2022_installed; then
        any=1
        echo -e "  SS-2022 出口 · ssserver    $(run_state ss2022-exit)  端口 $(conf_value "$SS_CONF" LISTEN_PORT)"
    fi
    if singbox_installed; then
        any=1
        count=$(singbox_inbound_count)
        echo -e "  sing-box                   $(run_state sing-box)  ${count:-?} 个入站"
    fi
    if [[ -f "$LEGACY_ALPINE_SERVICE" ]]; then
        any=1
        echo -e "  旧版 Alpine AnyTLS 出口     $(run_state anytls)  ${YELLOW}可用「部署 C 出口 → 1」重装，端口和密码沿用，并获得 padding 轮换${NC}"
    fi
    (( any )) || echo "  （还没有安装任何服务）"
    echo ""
}

# --- 菜单 ---

# 读一个选项；读不到（标准输入已结束）时退出，避免菜单空转
ask() {
    local prompt="$1"
    REPLY=""
    read -rp "$prompt" REPLY || { echo ""; exit 0; }
}

pause() {
    echo ""
    read -rp "按回车返回菜单..." _ || exit 0
}

# 一级菜单里选中的功能执行完后，停一下让人看清输出，再回到菜单
then_pause() {
    "$@"
    pause
}

menu_exit() {
    while true; do
        show_banner
        echo -e "${WHITE} 部署 C 出口${NC}（先在 C 上部署，再去 B 上对接）\n"
        echo "  1. AnyTLS · anytls-go        推荐：padding 按间隔轮换、可拒绝 QUIC"
        echo "                               systemd / OpenRC（含 Alpine），amd64 / arm64"
        echo "  2. AnyTLS · sing-box         同一台机器可添加多个入站"
        echo "  3. SS-2022 · shadowsocks-rust  不依赖 sing-box；B 端需手动加出站片段"
        echo "  4. VLESS Reality · sing-box  B 端要选「部署 B 中转 → 2」"
        echo ""
        echo "  0. 返回"
        ask "选择 [0-4]: "
        case "$REPLY" in
            1) then_pause run_script anytls-exit.sh bash install ;;
            2) then_pause logic_C ;;
            3) then_pause run_script ss2022-exit.sh bash install ;;
            4) then_pause run_script autodeploy-reality.sh bash exit ;;
            ""|0) return 0 ;;
            *) print_error "无效选项：$REPLY"; sleep 1 ;;
        esac
    done
}

menu_relay() {
    while true; do
        show_banner
        echo -e "${WHITE} 部署 B 中转${NC}（用户 ──SS-2022──▶ B ──▶ C，需要先部署好 C）\n"
        echo "  1. SS-2022 → AnyTLS          对接「C 出口 1 / 2」"
        echo "  2. SS-2022 → VLESS Reality   对接「C 出口 4」"
        echo ""
        echo "  C 用 SS-2022 出口时，把 C 端输出的 sing-box 出站片段手动加入 B 的配置，见 README。"
        echo ""
        echo "  0. 返回"
        ask "选择 [0-2]: "
        case "$REPLY" in
            1) then_pause logic_B ;;
            2) then_pause run_script autodeploy-reality.sh bash relay ;;
            ""|0) return 0 ;;
            *) print_error "无效选项：$REPLY"; sleep 1 ;;
        esac
    done
}

manage_anytls() {
    local quic next
    while true; do
        show_banner
        quic=$(quic_state)
        [[ "$quic" == "拒绝" ]] && next="放行" || next="拒绝"
        echo -e "${WHITE} 管理：AnyTLS 出口 · anytls-go${NC}  $(run_state anytls-server)\n"
        echo "  1. 连接信息 / URI"
        echo "  2. 查看 padding scheme 与下次轮换时间"
        echo "  3. 立即轮换一次 padding（不断连）"
        echo "  4. 出站 QUIC：当前${quic}，切换为${next}（会重启服务，现有连接断开一次）"
        echo "  5. 服务状态"
        echo "  6. 服务与轮换日志"
        echo "  7. 重装 / 更新（保留端口、密码和当前 scheme）"
        echo "  8. 卸载"
        echo ""
        echo "  0. 返回"
        ask "选择 [0-8]: "
        case "$REPLY" in
            1) then_pause run_script anytls-exit.sh bash info ;;
            2) then_pause run_script anytls-exit.sh bash padding ;;
            3) then_pause run_script anytls-exit.sh bash rotate ;;
            4) then_pause run_script anytls-exit.sh bash quic toggle ;;
            5) then_pause run_script anytls-exit.sh bash status ;;
            6) then_pause run_script anytls-exit.sh bash log ;;
            7) then_pause run_script anytls-exit.sh bash install ;;
            8) run_script anytls-exit.sh bash uninstall; pause; anytls_installed || return 0 ;;
            ""|0) return 0 ;;
            *) print_error "无效选项：$REPLY"; sleep 1 ;;
        esac
    done
}

manage_ss2022() {
    while true; do
        show_banner
        echo -e "${WHITE} 管理：SS-2022 出口 · shadowsocks-rust${NC}  $(run_state ss2022-exit)\n"
        echo "  1. 连接信息 / URI / sing-box 出站片段"
        echo "  2. 升级 ssserver 到最新正式版"
        echo "  3. 当前 ssserver 版本"
        echo "  4. 服务状态"
        echo "  5. 服务日志"
        echo "  6. 重装（保留端口、加密方式和密钥）"
        echo "  7. 卸载"
        echo ""
        echo "  0. 返回"
        ask "选择 [0-7]: "
        case "$REPLY" in
            1) then_pause run_script ss2022-exit.sh bash info ;;
            2) then_pause run_script ss2022-exit.sh bash update ;;
            3) then_pause run_script ss2022-exit.sh bash version ;;
            4) then_pause run_script ss2022-exit.sh bash status ;;
            5) then_pause run_script ss2022-exit.sh bash log ;;
            6) then_pause run_script ss2022-exit.sh bash install ;;
            7) run_script ss2022-exit.sh bash uninstall; pause; ss2022_installed || return 0 ;;
            ""|0) return 0 ;;
            *) print_error "无效选项：$REPLY"; sleep 1 ;;
        esac
    done
}

list_singbox_routes() {
    if ! command -v jq &> /dev/null || [[ ! -s "$SB_CONFIG" ]]; then
        print_warn "没有找到 sing-box 配置（$SB_CONFIG）"
        return 0
    fi
    echo -e "${WHITE}入站${NC}"
    jq -r '.inbounds[]? | select(.tag != null) | "  \(.tag)\t\(.type)\t端口 \(.listen_port)"' "$SB_CONFIG"
    echo -e "${WHITE}B 端线路（入站 → 出站）${NC}"
    jq -r '.route.rules[]? | select(.inbound != null) | "  \(.inbound) → \(.outbound)"' "$SB_CONFIG"
}

manage_singbox() {
    while true; do
        show_banner
        echo -e "${WHITE} 管理：sing-box${NC}  $(run_state sing-box)\n"
        echo "  1. 列出入站和线路"
        echo "  2. 服务状态"
        echo "  3. 最近日志"
        echo "  4. 重启 sing-box（现有连接会断开）"
        echo ""
        echo "  添加线路请回到上一级，选「部署 C 出口」或「部署 B 中转」。"
        echo ""
        echo "  0. 返回"
        ask "选择 [0-4]: "
        case "$REPLY" in
            1) then_pause list_singbox_routes ;;
            2) then_pause systemctl status sing-box --no-pager ;;
            3) then_pause journalctl -u sing-box -n 50 --no-pager ;;
            4) then_pause systemctl restart sing-box ;;
            ""|0) return 0 ;;
            *) print_error "无效选项：$REPLY"; sleep 1 ;;
        esac
    done
}

menu_manage() {
    local -a keys=() labels=()
    local i
    while true; do
        keys=(); labels=()
        if anytls_installed; then keys+=(anytls); labels+=("AnyTLS 出口 · anytls-go     $(run_state anytls-server)"); fi
        if ss2022_installed; then keys+=(ss2022); labels+=("SS-2022 出口 · ssserver     $(run_state ss2022-exit)"); fi
        if singbox_installed; then keys+=(singbox); labels+=("sing-box                    $(run_state sing-box)"); fi

        show_banner
        echo -e "${WHITE} 管理已安装的服务${NC}\n"
        if (( ${#keys[@]} == 0 )); then
            echo "  本机还没有安装任何服务。"
            pause
            return 0
        fi
        for i in "${!keys[@]}"; do
            echo -e "  $((i + 1)). ${labels[$i]}"
        done
        echo ""
        echo "  0. 返回"
        ask "选择 [0-${#keys[@]}]: "
        if [[ -z "$REPLY" || "$REPLY" == "0" ]]; then
            return 0
        fi
        if ! [[ "$REPLY" =~ ^[0-9]+$ ]] || (( 10#$REPLY > ${#keys[@]} )); then
            print_error "无效选项：$REPLY"; sleep 1; continue
        fi
        case "${keys[$((10#$REPLY - 1))]}" in
            anytls)  manage_anytls ;;
            ss2022)  manage_ss2022 ;;
            singbox) manage_singbox ;;
        esac
    done
}

main_menu() {
    while true; do
        show_banner
        show_status
        echo "  1. 部署 C 出口       AnyTLS（anytls-go / sing-box）、SS-2022、VLESS Reality"
        echo "  2. 部署 B 中转       SS-2022 入站，转发到 C"
        echo "  3. 管理已安装的服务  连接信息、padding 轮换、QUIC 开关、日志、升级、卸载"
        echo ""
        echo "  0. 退出"
        ask "选择 [0-3]: "
        case "$REPLY" in
            1) menu_exit ;;
            2) menu_relay ;;
            3) menu_manage ;;
            ""|0) exit 0 ;;
            *) print_error "无效选项：$REPLY"; sleep 1 ;;
        esac
    done
}

show_usage() {
    cat <<EOF
用法: bash autodeploy.sh [命令] [参数...]

不带命令时显示交互菜单。命令：
  status                   显示本机已安装的服务
  relay  | b               B 中转：添加 SS-2022 → AnyTLS 线路（sing-box）
  exit   | c               C 出口：添加 AnyTLS 入站（sing-box）
  anytls-exit [子命令]     C 出口：anytls-go + padding 轮换，systemd / OpenRC（含 Alpine）
                           子命令：install|info|status|log|padding|rotate|quic [on|off|toggle]|uninstall
  ss2022 [子命令]          C 出口：SS-2022 / shadowsocks-rust
                           子命令：install|info|status|log|update|version|uninstall
  reality [relay|exit]     B / C：VLESS + Reality + Vision（不带参数时进入它自己的菜单）
  alpine                   同 anytls-exit，先在 Alpine 上装好 bash 和 curl
  help                     显示本帮助

环境变量：
  AUTODEPLOY_REPO / AUTODEPLOY_REF   子脚本的下载来源（默认 Cyli00/autodeploy@main）
  AUTODEPLOY_OFFLINE=1               不下载，直接用本脚本旁边的子脚本
  其他变量（PORT、ROTATE_INTERVAL、REJECT_QUIC 等）会原样传给子脚本
EOF
}

case "${1:-}" in
    help|-h|--help) show_usage; exit 0 ;;
esac

check_root
# 放在菜单之前：已部署的机器只要运行一次脚本就会处理，不需要再添加线路
remove_sample_inbound

cmd="${1:-}"
[[ $# -gt 0 ]] && shift
case "$cmd" in
    "")             main_menu ;;
    status)         show_status ;;
    relay|b|B)      show_banner; logic_B ;;
    exit|c|C)       show_banner; logic_C ;;
    anytls-exit)    exec_script anytls-exit.sh bash "$@" ;;
    ss2022|ss2022-exit) exec_script ss2022-exit.sh bash "$@" ;;
    reality)        exec_script autodeploy-reality.sh bash "$@" ;;
    alpine)         exec_script autodeploy-alpine.sh sh "$@" ;;
    *)              print_error "未知命令：$cmd"; show_usage >&2; exit 1 ;;
esac
