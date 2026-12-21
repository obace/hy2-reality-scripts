#!/bin/bash

# ==========================================
# VLESS (纯 TCP 无 TLS) 一键管理脚本
#   - 协议: VLESS + TCP (encryption=none / security=none)
#   - 首次执行: 无交互自动部署 (随机高位端口 10000-65000)，直接输出连接信息
#   - 快捷指令: 安装后输入 vless 即可呼出管理菜单 (支持设置/清除落地 IP)
#   - 特性: 复用 Xray-core / SHA256 校验 / IPv4+IPv6 双栈自动适配 / 自动放行 TCP 防火墙
# ==========================================

# 脚本托管地址 (用于在线安装模式创建快捷指令)
SCRIPT_URL="https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/vless-tcp.sh"

# 颜色定义
RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
PLAIN="\033[0m"

# 路径与服务定义 (独立服务名与配置目录，不与 reality.sh 冲突)
XRAY_BIN="/usr/local/bin/xray"
SHARE_DIR="/usr/local/share/xray"
SHORTCUT_BIN="/usr/local/bin/vless"
LEGACY_SHORTCUT_BIN="/usr/local/bin/vless-tcp"
CONFIG_DIR="/usr/local/etc/xray-vless-tcp"
CONFIG_FILE="${CONFIG_DIR}/config.json"
SERVICE_NAME="xray-vless-tcp"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
RUN_USER="xraytcp"

# 检查是否为 root 用户
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}错误：${PLAIN}必须使用 root 用户运行此脚本！"
    exit 1
fi

# 校验端口号 (1-65535，安全避免前导零八进制解析)
is_valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

# 校验 UUID 格式
is_valid_uuid() {
    [[ "$1" =~ ^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$ ]]
}

# 校验 IPv4 地址
is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

# 校验 IPv6 地址 (基础格式校验)
is_valid_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* && "$ip" =~ ^[0-9A-Fa-f:]+$ && "$ip" != *:::* ]]
}

# JSON 字符串转义 (覆盖 \ 与 ")
json_escape() {
    local s="$1"
    s="${s//\\/\\\\}"
    s="${s//\"/\\\"}"
    printf '%s' "$s"
}

# 安装依赖 (仅安装缺失项)
install_dependencies() {
    local missing=()
    local os_info=""
    [[ -f /etc/os-release ]] && os_info=$(cat /etc/os-release)

    local is_rhel=0
    if [[ -f /etc/redhat-release ]] || echo "$os_info" | grep -qiE '^(ID|ID_LIKE)=.*(rhel|centos|fedora|rocky|almalinux)'; then
        is_rhel=1
    fi

    command -v curl >/dev/null 2>&1 || missing+=(curl)
    command -v unzip >/dev/null 2>&1 || missing+=(unzip)
    command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)
    command -v shuf >/dev/null 2>&1 || missing+=(coreutils)
    if [[ ! -f /etc/ssl/certs/ca-certificates.crt && ! -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
        missing+=(ca-certificates)
    fi

    # 去重
    if (( ${#missing[@]} > 0 )); then
        local -A seen=()
        local uniq=() pkg
        for pkg in "${missing[@]}"; do
            if [[ -z "${seen[$pkg]:-}" ]]; then
                seen[$pkg]=1
                uniq+=("$pkg")
            fi
        done
        missing=("${uniq[@]}")
    else
        return 0
    fi

    echo -e "${YELLOW}正在检查并安装缺失依赖: ${missing[*]}...${PLAIN}"
    if (( is_rhel )); then
        if command -v dnf >/dev/null 2>&1; then
            dnf install -y "${missing[@]}" || return 1
        else
            yum install -y "${missing[@]}" || return 1
        fi
    elif echo "$os_info" | grep -qiE '^(ID|ID_LIKE)=.*(debian|ubuntu)' || [[ -f /etc/debian_version ]]; then
        apt-get update -y && apt-get install -y "${missing[@]}" || return 1
    else
        echo -e "${RED}不支持的操作系统，请使用 CentOS、Debian 或 Ubuntu。${PLAIN}"
        return 1
    fi
}

# 检查 TCP 端口是否已被占用
is_tcp_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -Htln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
    else
        return 1
    fi
}

# 生成随机未占用高位 TCP 端口 (10000-65000)
get_random_port() {
    local port attempt
    for (( attempt = 0; attempt < 20; attempt++ )); do
        port=$(shuf -i 10000-65000 -n 1)
        if ! is_tcp_port_in_use "$port"; then
            echo "$port"
            return 0
        fi
    done
    echo "$port"
}

# 生成随机 UUID
get_random_uuid() {
    local uuid=""
    if [[ -x "$XRAY_BIN" ]]; then
        uuid=$("$XRAY_BIN" uuid 2>/dev/null | tr -d '[:space:]')
    fi
    if ! is_valid_uuid "$uuid" && [[ -r /proc/sys/kernel/random/uuid ]]; then
        uuid=$(tr -d '[:space:]' < /proc/sys/kernel/random/uuid)
    fi
    if is_valid_uuid "$uuid"; then
        echo "$uuid"
        return 0
    fi
    return 1
}

# 检测系统是否启用 IPv6 (决定绑定 :: 还是 0.0.0.0)
# 注意: /proc/net/if_inet6 是 procfs 虚拟文件，st_size 始终为 0，不能用 -s 判断
get_listen_addr() {
    if [[ -r /proc/net/if_inet6 ]] && grep -q '[^[:space:]]' /proc/net/if_inet6 2>/dev/null; then
        echo "::"
    else
        echo "0.0.0.0"
    fi
}

# 获取最新 Xray-core 版本号
get_latest_xray_version() {
    local ver
    ver=$(curl -fsSL --max-time 15 "https://api.github.com/repos/XTLS/Xray-core/releases/latest" \
        | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)
    if [[ -n "$ver" ]]; then
        echo "$ver"
        return 0
    fi
    return 1
}

# 下载并安装 Xray-core (若已存在且可用则复用)
install_xray_core() {
    if [[ -x "$XRAY_BIN" ]]; then
        local cur_ver
        cur_ver=$("$XRAY_BIN" version 2>/dev/null | head -n 1)
        if [[ -n "$cur_ver" ]]; then
            echo -e "${GREEN}检测到已安装 Xray-core，直接复用: ${cur_ver}${PLAIN}"
            return 0
        fi
    fi

    echo -e "${YELLOW}正在检测系统架构并下载 Xray-core...${PLAIN}"
    local arch pkg
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)   pkg="Xray-linux-64.zip" ;;
        aarch64|arm64)  pkg="Xray-linux-arm64-v8a.zip" ;;
        *)
            echo -e "${RED}不支持的系统架构: ${arch}${PLAIN}"
            return 1
            ;;
    esac

    local version
    version=$(get_latest_xray_version) || {
        echo -e "${RED}获取 Xray-core 最新版本失败，请检查网络连接！${PLAIN}"
        return 1
    }

    local base_url="https://github.com/XTLS/Xray-core/releases/download/${version}"
    local tmp_dir
    tmp_dir=$(mktemp -d) || {
        echo -e "${RED}创建临时目录失败！${PLAIN}"
        return 1
    }

    if ! curl -fsSL --max-time 60 "${base_url}/${pkg}" -o "${tmp_dir}/${pkg}" || [[ ! -s "${tmp_dir}/${pkg}" ]]; then
        echo -e "${RED}下载 ${pkg} 失败，请检查网络连接！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi

    # SHA2-256 校验
    if curl -fsSL --max-time 20 "${base_url}/${pkg}.dgst" -o "${tmp_dir}/${pkg}.dgst" && [[ -s "${tmp_dir}/${pkg}.dgst" ]]; then
        local expected actual
        expected=$(sed -nE 's/^SHA2-256=[[:space:]]*([0-9a-fA-F]+).*/\1/p' "${tmp_dir}/${pkg}.dgst" | head -n 1 | tr 'A-F' 'a-f')
        actual=$(sha256sum "${tmp_dir}/${pkg}" | awk '{print $1}' | tr 'A-F' 'a-f')
        if [[ -z "$expected" || "$expected" != "$actual" ]]; then
            echo -e "${RED}SHA2-256 校验失败！下载文件可能已损坏。${PLAIN}"
            rm -rf "$tmp_dir"
            return 1
        fi
        echo -e "${GREEN}SHA2-256 校验通过 (${version})。${PLAIN}"
    else
        echo -e "${YELLOW}提示：未获取到校验文件，跳过 SHA2-256 校验。${PLAIN}"
    fi

    if ! unzip -oq "${tmp_dir}/${pkg}" -d "$tmp_dir"; then
        echo -e "${RED}解压 Xray-core 失败！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi

    mkdir -p /usr/local/bin "$SHARE_DIR"
    install -m 755 "${tmp_dir}/xray" "$XRAY_BIN" || {
        echo -e "${RED}安装 xray 到 ${XRAY_BIN} 失败！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    }
    [[ -f "${tmp_dir}/geoip.dat" ]] && install -m 644 "${tmp_dir}/geoip.dat" "${SHARE_DIR}/geoip.dat"
    [[ -f "${tmp_dir}/geosite.dat" ]] && install -m 644 "${tmp_dir}/geosite.dat" "${SHARE_DIR}/geosite.dat"
    rm -rf "$tmp_dir"
}

# 创建最小权限运行用户
ensure_service_user() {
    if ! id "$RUN_USER" >/dev/null 2>&1; then
        useradd --system --no-create-home --shell /usr/sbin/nologin "$RUN_USER" 2>/dev/null || \
            adduser -S -D -H -s /sbin/nologin "$RUN_USER" 2>/dev/null || true
    fi
}

# 设置配置目录与文件权限
apply_permissions() {
    if id "$RUN_USER" >/dev/null 2>&1; then
        chown "$RUN_USER:$RUN_USER" "$CONFIG_DIR" 2>/dev/null || true
        chmod 750 "$CONFIG_DIR"
        if [[ -f "$CONFIG_FILE" ]]; then
            chown "$RUN_USER:$RUN_USER" "$CONFIG_FILE" 2>/dev/null || true
            chmod 600 "$CONFIG_FILE"
        fi
    else
        chmod 755 "$CONFIG_DIR"
        [[ -f "$CONFIG_FILE" ]] && chmod 600 "$CONFIG_FILE"
    fi
}

# 解析落地代理地址 (支持 socks5://, socks5h://, http://)
parse_landing_url() {
    local input="$1"
    input=$(printf '%s' "$input" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s|/+$||')

    if [[ ! "$input" =~ ^(socks5h?|http)://(.+)$ ]]; then
        return 1
    fi

    local scheme="${BASH_REMATCH[1]}"
    local rest="${BASH_REMATCH[2]}"
    local proto="socks"
    [[ "$scheme" == "http" ]] && proto="http"

    local auth_part="" host_port=""
    local user="" pass="" host="" port=""

    if [[ "$rest" == *@* ]]; then
        auth_part="${rest%@*}"
        host_port="${rest##*@}"
        if [[ "$auth_part" != *:* ]]; then
            return 1
        fi
        user="${auth_part%%:*}"
        pass="${auth_part#*:}"
        if [[ -z "$user" || -z "$pass" ]]; then
            return 1
        fi
    else
        host_port="$rest"
    fi

    local is_ipv6=0
    if [[ "$host_port" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
        is_ipv6=1
    elif [[ "$host_port" =~ ^([^:]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        return 1
    fi

    if [[ -z "$host" ]] || ! is_valid_port "$port"; then
        return 1
    fi
    port="$((10#$port))"

    if [[ "$user" =~ [[:space:][:cntrl:]] ]] || \
       [[ "$pass" =~ [[:space:][:cntrl:]] ]] || \
       [[ "$host" =~ [\"\'\\[:space:][:cntrl:]/?#] ]]; then
        return 1
    fi
    if (( is_ipv6 )) && ! is_valid_ipv6 "$host"; then
        return 1
    fi

    PARSED_LANDING_PROTO="$proto"
    PARSED_LANDING_HOST="$host"
    PARSED_LANDING_PORT="$port"
    PARSED_LANDING_USER="$user"
    PARSED_LANDING_PASS="$pass"
    return 0
}

# 格式化落地地址用于展示
format_landing_display() {
    local proto="$1" host="$2" port="$3" user="$4"
    [[ -z "$proto" || -z "$host" || -z "$port" ]] && return 0
    local scheme="socks5"
    [[ "$proto" == "http" ]] && scheme="http"
    local disp_host="$host"
    [[ "$disp_host" == *:* ]] && disp_host="[${disp_host}]"
    if [[ -n "$user" ]]; then
        printf '%s://%s:***@%s:%s' "$scheme" "$user" "$disp_host" "$port"
    else
        printf '%s://%s:%s' "$scheme" "$disp_host" "$port"
    fi
}

# 原子写入配置文件 (VLESS + 纯 TCP，可选 SOCKS5/HTTP 落地)
write_config() {
    local port="$1"
    local uuid="$2"
    local landing_proto="${3:-}"
    local landing_host="${4:-}"
    local landing_port="${5:-}"
    local landing_user="${6:-}"
    local landing_pass="${7:-}"

    local listen_addr
    listen_addr=$(get_listen_addr)

    local outbound_block
    if [[ -n "$landing_proto" && -n "$landing_host" && -n "$landing_port" ]]; then
        local esc_host esc_user esc_pass users_block=""
        esc_host=$(json_escape "$landing_host")
        if [[ -n "$landing_user" && -n "$landing_pass" ]]; then
            esc_user=$(json_escape "$landing_user")
            esc_pass=$(json_escape "$landing_pass")
            users_block=",
                        \"users\": [
                            {
                                \"user\": \"${esc_user}\",
                                \"pass\": \"${esc_pass}\"
                            }
                        ]"
        fi
        outbound_block="{
            \"tag\": \"landing\",
            \"protocol\": \"${landing_proto}\",
            \"settings\": {
                \"servers\": [
                    {
                        \"address\": \"${esc_host}\",
                        \"port\": ${landing_port}${users_block}
                    }
                ]
            }
        },
        {
            \"tag\": \"direct\",
            \"protocol\": \"freedom\"
        }"
    else
        outbound_block="{
            \"tag\": \"direct\",
            \"protocol\": \"freedom\"
        }"
    fi

    mkdir -p "$CONFIG_DIR"
    local tmp_base tmp_file
    tmp_base=$(mktemp "${CONFIG_DIR}/.config.XXXXXX") || {
        echo -e "${RED}创建临时配置文件失败！${PLAIN}"
        return 1
    }
    tmp_file="${tmp_base}.json"
    mv -f "$tmp_base" "$tmp_file" || {
        rm -f "$tmp_base"
        echo -e "${RED}创建临时配置文件失败！${PLAIN}"
        return 1
    }

    (
        umask 077
        cat > "$tmp_file" <<EOF
{
    "log": {
        "loglevel": "warning"
    },
    "inbounds": [
        {
            "tag": "vless-tcp-in",
            "listen": "${listen_addr}",
            "port": ${port},
            "protocol": "vless",
            "settings": {
                "clients": [
                    {
                        "id": "${uuid}"
                    }
                ],
                "decryption": "none"
            },
            "streamSettings": {
                "network": "tcp",
                "security": "none"
            }
        }
    ],
    "outbounds": [
        ${outbound_block}
    ]
}
EOF
    ) || {
        rm -f "$tmp_file"
        echo -e "${RED}写入配置文件失败！${PLAIN}"
        return 1
    }

    # 若 Xray 可用，提前校验配置合法性
    if [[ -x "$XRAY_BIN" ]]; then
        local test_err
        if ! test_err=$("$XRAY_BIN" run -test -config "$tmp_file" 2>&1); then
            rm -f "$tmp_file"
            echo -e "${RED}生成的 Xray 配置校验失败！${PLAIN}"
            echo -e "${RED}${test_err}${PLAIN}"
            return 1
        fi
    fi

    mv -f "$tmp_file" "$CONFIG_FILE"
    apply_permissions
}

# 写入 systemd 服务文件
write_service_file() {
    local user_line=""
    if id "$RUN_USER" >/dev/null 2>&1; then
        user_line="User=${RUN_USER}"$'\n'"Group=${RUN_USER}"
    fi

    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Xray VLESS-TCP Service (Plain TCP)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
${user_line}
Environment=XRAY_LOCATION_ASSET=${SHARE_DIR}
ExecStart=${XRAY_BIN} run -config ${CONFIG_FILE}
Restart=on-failure
RestartSec=3
LimitNOFILE=65535
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ProtectSystem=strict
ProtectHome=true
PrivateTmp=true
ReadOnlyPaths=${CONFIG_DIR}

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
}

# 放行防火墙 TCP 端口 (互斥检测防火墙后端)
open_firewall_port() {
    local port="$1"
    is_valid_port "$port" || return 1
    echo -e "${YELLOW}正在放行防火墙 TCP 端口 ($port)...${PLAIN}"

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        if ! ufw allow "$port/tcp" >/dev/null 2>&1; then
            echo -e "${YELLOW}警告：ufw 放行 TCP $port 失败，请手动检查。${PLAIN}"
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        if ! firewall-cmd --add-port="$port/tcp" --permanent >/dev/null 2>&1 || \
           ! firewall-cmd --reload >/dev/null 2>&1; then
            echo -e "${YELLOW}警告：firewalld 放行 TCP $port 失败，请手动检查。${PLAIN}"
        fi
    elif command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || \
            iptables -I INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || \
            echo -e "${YELLOW}警告：iptables 放行 TCP $port 失败，请手动检查。${PLAIN}"
        if command -v ip6tables >/dev/null 2>&1; then
            ip6tables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || \
                ip6tables -I INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
        if command -v netfilter-persistent >/dev/null 2>&1; then
            netfilter-persistent save >/dev/null 2>&1 || true
        else
            echo -e "${YELLOW}提示：如需重启后保留 iptables 规则，请安装 netfilter-persistent 或手动保存规则。${PLAIN}"
        fi
    elif command -v nft >/dev/null 2>&1; then
        echo -e "${YELLOW}提示：检测到 nftables，未自动修改规则表，请确认已放行 TCP $port。${PLAIN}"
    fi
}

# 关闭旧的防火墙 TCP 端口
close_firewall_port() {
    local port="$1"
    is_valid_port "$port" || return 0
    echo -e "${YELLOW}正在清理旧防火墙 TCP 端口 ($port)...${PLAIN}"

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        ufw delete allow "$port/tcp" >/dev/null 2>&1 || true
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        if firewall-cmd --query-port="$port/tcp" --permanent >/dev/null 2>&1; then
            firewall-cmd --remove-port="$port/tcp" --permanent >/dev/null 2>&1 || true
            firewall-cmd --reload >/dev/null 2>&1 || true
        fi
    elif command -v iptables >/dev/null 2>&1; then
        while iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; do
            iptables -D INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || break
        done
        if command -v ip6tables >/dev/null 2>&1; then
            while ip6tables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null; do
                ip6tables -D INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || break
            done
        fi
        if command -v netfilter-persistent >/dev/null 2>&1; then
            netfilter-persistent save >/dev/null 2>&1 || true
        fi
    fi
}

# 创建快捷指令 (vless)
create_shortcut() {
    echo -e "${YELLOW}正在创建快捷指令 'vless'...${PLAIN}"

    if [[ -f "$0" && -s "$0" && "$0" != "bash" && "$0" != "-bash" && "$0" != /dev/fd/* && "$0" != /proc/self/fd/* ]]; then
        if [[ -e "$SHORTCUT_BIN" && "$0" -ef "$SHORTCUT_BIN" ]]; then
            chmod +x "$SHORTCUT_BIN" 2>/dev/null || true
            rm -f "$LEGACY_SHORTCUT_BIN"
            echo -e "${GREEN}快捷指令 'vless' 已是当前脚本，无需重复创建。${PLAIN}"
            return 0
        fi
        if cp -f "$0" "$SHORTCUT_BIN" && chmod +x "$SHORTCUT_BIN"; then
            rm -f "$LEGACY_SHORTCUT_BIN"
            echo -e "${GREEN}快捷指令创建成功！以后输入 vless 即可管理。${PLAIN}"
            return 0
        else
            echo -e "${YELLOW}警告：复制快捷指令失败，不影响当前服务使用。${PLAIN}"
            return 1
        fi
    fi

    local tmp_file
    tmp_file=$(mktemp) || {
        echo -e "${YELLOW}警告：创建临时文件失败，跳过快捷指令下载。${PLAIN}"
        return 1
    }
    if curl -fsSL --max-time 15 "$SCRIPT_URL" -o "$tmp_file" && [[ -s "$tmp_file" ]]; then
        chmod +x "$tmp_file"
        mv -f "$tmp_file" "$SHORTCUT_BIN"
        rm -f "$LEGACY_SHORTCUT_BIN"
        echo -e "${GREEN}快捷指令创建成功！以后输入 vless 即可管理。${PLAIN}"
        return 0
    fi

    rm -f "$tmp_file"
    echo -e "${YELLOW}警告：快捷指令下载失败，不影响当前服务使用。${PLAIN}"
    return 1
}

# 获取公网 IPv4 / IPv6
get_ipv4() {
    local ip
    ip=$(curl -fs4 --max-time 5 ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]')
    if ! is_valid_ipv4 "$ip"; then
        ip=$(curl -fs4 --max-time 5 ifconfig.me 2>/dev/null | tr -d '[:space:]')
    fi
    if is_valid_ipv4 "$ip"; then
        echo "$ip"
    fi
}

get_ipv6() {
    local ip
    ip=$(curl -fs6 --max-time 4 ipv6.icanhazip.com 2>/dev/null | tr -d '[:space:]')
    if is_valid_ipv6 "$ip"; then
        echo "$ip"
    fi
}

# 从 JSON 提取字符串字段 (支持转义字符)
extract_json_str() {
    local key="$1"
    local file="${2:-$CONFIG_FILE}"
    [[ -f "$file" ]] || return 1
    awk -v k="\"${key}\"[[:space:]]*:[[:space:]]*\"" '
        match($0, k) {
            s = substr($0, RSTART + RLENGTH)
            out = ""
            for (i = 1; i <= length(s); i++) {
                c = substr(s, i, 1)
                if (c == "\\" && i < length(s)) {
                    i++
                    out = out substr(s, i, 1)
                } else if (c == "\"") {
                    print out
                    exit
                } else {
                    out = out c
                }
            }
        }
    ' "$file"
}

# 从 JSON 提取指定对象作用域内的参数
get_config_port() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    local port
    port=$(awk '
        /"inbounds"/ { in_ib = 1 }
        in_ib && /"outbounds"/ { in_ib = 0 }
        in_ib && /^[[:space:]]*"port"[[:space:]]*:[[:space:]]*[0-9]+/ {
            sub(/^[[:space:]]*"port"[[:space:]]*:[[:space:]]*/, "", $0)
            sub(/[^0-9].*$/, "", $0)
            print $0
            exit
        }
    ' "$CONFIG_FILE")
    if is_valid_port "$port"; then
        echo "$((10#$port))"
    fi
}

get_config_uuid() {
    extract_json_str "id" "$CONFIG_FILE"
}

# 解析当前配置中的落地出站 (写入 CUR_LANDING_* 变量)
load_config_landing() {
    CUR_LANDING_PROTO=""
    CUR_LANDING_HOST=""
    CUR_LANDING_PORT=""
    CUR_LANDING_USER=""
    CUR_LANDING_PASS=""
    [[ -f "$CONFIG_FILE" ]] || return 0

    local block
    block=$(awk '
        /"tag"[[:space:]]*:[[:space:]]*"landing"/ { in_l = 1 }
        in_l { print }
        in_l && /"tag"[[:space:]]*:[[:space:]]*"direct"/ { exit }
    ' "$CONFIG_FILE")
    [[ -n "$block" ]] || return 0

    local tmp_b
    tmp_b=$(mktemp) || return 0
    printf '%s\n' "$block" > "$tmp_b"
    CUR_LANDING_PROTO=$(extract_json_str "protocol" "$tmp_b")
    CUR_LANDING_HOST=$(extract_json_str "address" "$tmp_b")
    CUR_LANDING_PORT=$(sed -nE 's/^[[:space:]]*"port"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' "$tmp_b" | head -n 1)
    CUR_LANDING_USER=$(extract_json_str "user" "$tmp_b")
    CUR_LANDING_PASS=$(extract_json_str "pass" "$tmp_b")
    rm -f "$tmp_b"
}

# 读取并校验当前配置参数
load_current_creds() {
    CURRENT_PORT=$(get_config_port)
    CURRENT_UUID=$(get_config_uuid)
    load_config_landing
    if ! is_valid_port "$CURRENT_PORT" || ! is_valid_uuid "$CURRENT_UUID"; then
        echo -e "${RED}错误：无法从 ${CONFIG_FILE} 正确解析当前端口或 UUID，已中止修改以避免损坏配置！${PLAIN}"
        return 1
    fi
    return 0
}

# 备份/恢复配置
backup_config() {
    BACKUP_CONFIG=""
    if [[ -f "$CONFIG_FILE" ]]; then
        BACKUP_CONFIG=$(mktemp) || return 1
        cp -p "$CONFIG_FILE" "$BACKUP_CONFIG" || { rm -f "$BACKUP_CONFIG"; return 1; }
    fi
    return 0
}

restore_config() {
    if [[ -n "$BACKUP_CONFIG" && -f "$BACKUP_CONFIG" ]]; then
        mv -f "$BACKUP_CONFIG" "$CONFIG_FILE"
        apply_permissions
    fi
}

cleanup_backup() {
    [[ -n "$BACKUP_CONFIG" ]] && rm -f "$BACKUP_CONFIG"
    BACKUP_CONFIG=""
}

# 重启服务并校验状态
restart_service() {
    systemctl restart "$SERVICE_NAME"
    sleep 1
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        return 0
    else
        echo -e "${RED}服务启动失败！请运行以下命令查看日志：${PLAIN}"
        echo -e "  journalctl -u $SERVICE_NAME --no-pager -n 30"
        return 1
    fi
}

# 安装 VLESS-TCP
install_vless_tcp() {
    local old_port=""
    CUR_LANDING_PROTO="" CUR_LANDING_HOST="" CUR_LANDING_PORT="" CUR_LANDING_USER="" CUR_LANDING_PASS=""
    if [[ -f "$CONFIG_FILE" ]]; then
        local confirm
        read -rp "检测到已安装 VLESS-TCP，重装将覆盖现有端口和 UUID，是否继续？[y/N]: " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo -e "${YELLOW}已取消重新安装。${PLAIN}"
            return 0
        fi
        old_port=$(get_config_port)
        load_config_landing
        if [[ -n "$CUR_LANDING_PROTO" ]]; then
            local disp
            disp=$(format_landing_display "$CUR_LANDING_PROTO" "$CUR_LANDING_HOST" "$CUR_LANDING_PORT" "$CUR_LANDING_USER")
            echo -e "${YELLOW}提示：将保留现有落地配置 (${disp})，如需清除请在菜单选 5。${PLAIN}"
        fi
    fi

    install_dependencies || {
        echo -e "${RED}依赖安装失败，请检查软件源或网络连接！${PLAIN}"
        return 1
    }

    install_xray_core || return 1
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true

    ensure_service_user

    local port uuid
    port=$(get_random_port)
    uuid=$(get_random_uuid) || {
        echo -e "${RED}生成 UUID 失败！${PLAIN}"
        return 1
    }

    write_config "$port" "$uuid" \
        "$CUR_LANDING_PROTO" "$CUR_LANDING_HOST" "$CUR_LANDING_PORT" "$CUR_LANDING_USER" "$CUR_LANDING_PASS" || return 1
    write_service_file
    open_firewall_port "$port"

    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
    if ! restart_service; then
        return 1
    fi

    if [[ -n "$old_port" && "$old_port" != "$port" ]]; then
        close_firewall_port "$old_port"
    fi

    create_shortcut
    echo -e "${GREEN}VLESS (纯 TCP) 安装并启动成功！${PLAIN}"
    show_config
}

# 显示配置与分享链接 (同时支持 IPv4 / IPv6)
show_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    local port uuid ip4 ip6 display_ip4 landing_text status_text link_v4 link_v6
    port=$(get_config_port)
    uuid=$(get_config_uuid)
    load_config_landing
    ip4=$(get_ipv4)
    ip6=$(get_ipv6)
    display_ip4="${ip4:-<服务器IPv4>}"

    if systemctl is-active --quiet "$SERVICE_NAME"; then
        status_text="${GREEN}运行中${PLAIN}"
    else
        status_text="${RED}未运行${PLAIN}"
    fi

    if [[ -n "$CUR_LANDING_PROTO" && -n "$CUR_LANDING_HOST" && -n "$CUR_LANDING_PORT" ]]; then
        landing_text="${GREEN}$(format_landing_display "$CUR_LANDING_PROTO" "$CUR_LANDING_HOST" "$CUR_LANDING_PORT" "$CUR_LANDING_USER")${PLAIN}"
    else
        landing_text="${YELLOW}直连 (未配置落地 IP)${PLAIN}"
    fi

    link_v4="vless://${uuid}@${display_ip4}:${port}?encryption=none&security=none&type=tcp#VLESS-TCP-${port}"

    echo -e "\n========================================"
    echo -e "       VLESS (纯 TCP) 配置信息"
    echo -e "========================================"
    echo -e "运行状态: ${status_text}"
    echo -e "IPv4    : ${GREEN}${display_ip4}${PLAIN}"
    [[ -n "$ip6" ]] && echo -e "IPv6    : ${GREEN}${ip6}${PLAIN}"
    echo -e "端口    : ${GREEN}${port}${PLAIN} (TCP)"
    echo -e "UUID    : ${GREEN}${uuid}${PLAIN}"
    echo -e "传输协议: ${GREEN}tcp (security=none / encryption=none)${PLAIN}"
    echo -e "落地出站: ${landing_text}"
    echo -e "========================================"
    echo -e "IPv4 分享链接:"
    echo -e "${YELLOW}${link_v4}${PLAIN}"
    if [[ -n "$ip6" ]]; then
        link_v6="vless://${uuid}@[${ip6}]:${port}?encryption=none&security=none&type=tcp#VLESS-TCP-v6-${port}"
        echo -e "IPv6 分享链接:"
        echo -e "${YELLOW}${link_v6}${PLAIN}"
    fi
    echo -e "========================================"
    echo -e "${YELLOW}提示：纯 VLESS-TCP (security=none) 无传输层加密/伪装，适合中转、落地或内网场景。${PLAIN}\n"
}

# 修改端口
change_port() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    load_current_creds || return 1

    local new_port
    read -rp "请输入新端口 [1-65535] (留空则随机高位端口): " new_port
    if [[ -z "$new_port" ]]; then
        new_port=$(get_random_port)
    elif ! is_valid_port "$new_port"; then
        echo -e "${RED}无效端口，请输入 1 到 65535 之间的数字！${PLAIN}"
        return 1
    else
        new_port="$((10#$new_port))"
    fi

    backup_config || {
        echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
        return 1
    }

    if ! write_config "$new_port" "$CURRENT_UUID" \
        "$CUR_LANDING_PROTO" "$CUR_LANDING_HOST" "$CUR_LANDING_PORT" "$CUR_LANDING_USER" "$CUR_LANDING_PASS"; then
        restore_config
        return 1
    fi
    open_firewall_port "$new_port"

    if restart_service; then
        cleanup_backup
        if [[ "$CURRENT_PORT" != "$new_port" ]]; then
            close_firewall_port "$CURRENT_PORT"
        fi
        echo -e "${GREEN}端口已修改为: ${new_port}${PLAIN}"
        show_config
    else
        echo -e "${YELLOW}正在回滚至原配置 (端口: ${CURRENT_PORT})...${PLAIN}"
        restore_config
        [[ "$CURRENT_PORT" != "$new_port" ]] && close_firewall_port "$new_port"
        systemctl restart "$SERVICE_NAME" 2>/dev/null || true
        return 1
    fi
}

# 重置或自定义 UUID
change_uuid() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    load_current_creds || return 1

    local new_uuid
    read -rp "请输入新 UUID (留空则随机生成): " new_uuid
    if [[ -z "$new_uuid" ]]; then
        new_uuid=$(get_random_uuid) || {
            echo -e "${RED}生成 UUID 失败！${PLAIN}"
            return 1
        }
    elif ! is_valid_uuid "$new_uuid"; then
        echo -e "${RED}UUID 格式无效！${PLAIN}"
        return 1
    fi

    backup_config || {
        echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
        return 1
    }

    if ! write_config "$CURRENT_PORT" "$new_uuid" \
        "$CUR_LANDING_PROTO" "$CUR_LANDING_HOST" "$CUR_LANDING_PORT" "$CUR_LANDING_USER" "$CUR_LANDING_PASS"; then
        restore_config
        return 1
    fi

    if restart_service; then
        cleanup_backup
        echo -e "${GREEN}UUID 已修改为: ${new_uuid}${PLAIN}"
        show_config
    else
        echo -e "${YELLOW}正在回滚至原配置...${PLAIN}"
        restore_config
        systemctl restart "$SERVICE_NAME" 2>/dev/null || true
        return 1
    fi
}

# 设置或清除落地 IP (SOCKS5 / HTTP)
manage_landing_ip() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    load_current_creds || return 1

    echo -e "\n----------------------------------------"
    if [[ -n "$CUR_LANDING_PROTO" && -n "$CUR_LANDING_HOST" && -n "$CUR_LANDING_PORT" ]]; then
        echo -e "当前落地出站: ${GREEN}$(format_landing_display "$CUR_LANDING_PROTO" "$CUR_LANDING_HOST" "$CUR_LANDING_PORT" "$CUR_LANDING_USER")${PLAIN}"
    else
        echo -e "当前落地出站: ${YELLOW}直连 (未配置落地 IP)${PLAIN}"
    fi
    echo -e "----------------------------------------"
    echo -e "请输入落地代理地址 (支持 socks5 / http)，例如:"
    echo -e "  ${GREEN}socks5://user:pass@1.2.3.4:1080${PLAIN}"
    echo -e "  ${GREEN}socks5://1.2.3.4:1080${PLAIN} (无认证)"
    echo -e "  ${GREEN}http://user:pass@1.2.3.4:8080${PLAIN}"
    echo -e "提示: 输入 ${YELLOW}clear${PLAIN} 或 ${YELLOW}0${PLAIN} 恢复默认直连，直接回车取消。"

    local input
    read -rp "落地地址: " input || return 0
    if [[ -z "$input" ]]; then
        echo -e "${YELLOW}已取消修改。${PLAIN}"
        return 0
    fi

    local np="" nh="" nport="" nu="" npass=""
    if [[ "$input" == "clear" || "$input" == "0" ]]; then
        np="" nh="" nport="" nu="" npass=""
    elif parse_landing_url "$input"; then
        np="$PARSED_LANDING_PROTO"
        nh="$PARSED_LANDING_HOST"
        nport="$PARSED_LANDING_PORT"
        nu="$PARSED_LANDING_USER"
        npass="$PARSED_LANDING_PASS"
    else
        echo -e "${RED}格式无效！请按 socks5://[user:pass@]IP:端口 或 http://[user:pass@]IP:端口 输入。${PLAIN}"
        return 1
    fi

    backup_config || {
        echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
        return 1
    }

    if ! write_config "$CURRENT_PORT" "$CURRENT_UUID" "$np" "$nh" "$nport" "$nu" "$npass"; then
        restore_config
        return 1
    fi

    if restart_service; then
        cleanup_backup
        if [[ -z "$np" ]]; then
            echo -e "${GREEN}已清除落地 IP，恢复默认直连并重启 VLESS-TCP！${PLAIN}"
        else
            echo -e "${GREEN}落地出站已设置为 $(format_landing_display "$np" "$nh" "$nport" "$nu") 并重启 VLESS-TCP！${PLAIN}"
        fi
        show_config
    else
        echo -e "${YELLOW}正在回滚至原配置...${PLAIN}"
        restore_config
        systemctl restart "$SERVICE_NAME" 2>/dev/null || true
        return 1
    fi
}

# 检查是否仍有其他 xray 服务在使用 /usr/local/bin/xray
has_other_xray_service() {
    local svc
    for svc in /etc/systemd/system/xray*.service; do
        [[ -e "$svc" ]] || continue
        [[ "$svc" == "$SERVICE_FILE" ]] && continue
        return 0
    done
    return 1
}

# 卸载 VLESS-TCP
uninstall_vless_tcp() {
    local confirm
    read -rp "确定要卸载 VLESS-TCP 吗？此操作将删除服务、配置和快捷指令 [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo -e "${YELLOW}已取消卸载。${PLAIN}"
        return 1
    fi

    local old_port=""
    [[ -f "$CONFIG_FILE" ]] && old_port=$(get_config_port)

    echo -e "${YELLOW}正在卸载 VLESS-TCP...${PLAIN}"
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true

    [[ -n "$old_port" ]] && close_firewall_port "$old_port"

    rm -f "$SERVICE_FILE"
    rm -rf "$CONFIG_DIR"
    rm -f "$SHORTCUT_BIN" "$LEGACY_SHORTCUT_BIN"
    userdel "$RUN_USER" 2>/dev/null || true

    if ! has_other_xray_service; then
        rm -f "$XRAY_BIN"
        rm -rf "$SHARE_DIR"
    else
        echo -e "${YELLOW}提示：检测到其他 xray 服务（如 xray-reality），已保留 ${XRAY_BIN}。${PLAIN}"
    fi

    systemctl daemon-reload
    echo -e "${GREEN}卸载完成！${PLAIN}"
    return 0
}

# 获取状态摘要
get_status_banner() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${YELLOW}未安装${PLAIN}"
    elif systemctl is-active --quiet "$SERVICE_NAME"; then
        echo -e "${GREEN}已安装 (运行中)${PLAIN}"
    else
        echo -e "${RED}已安装 (未运行)${PLAIN}"
    fi
}

# 菜单
menu() {
    while true; do
        clear
        local cur_port="" landing_disp=""
        if [[ -f "$CONFIG_FILE" ]]; then
            cur_port=$(get_config_port)
            load_config_landing
            landing_disp=$(format_landing_display "$CUR_LANDING_PROTO" "$CUR_LANDING_HOST" "$CUR_LANDING_PORT" "$CUR_LANDING_USER")
        fi
        echo -e "#############################################"
        echo -e "#     VLESS (纯 TCP) 一键管理脚本           #"
        echo -e "#############################################"
        echo -e " 当前状态: $(get_status_banner)"
        if [[ -n "$cur_port" ]]; then
            echo -e " 监听端口: ${GREEN}${cur_port}${PLAIN} (TCP / 无 TLS)"
        fi
        if [[ -n "$landing_disp" ]]; then
            echo -e " 落地出站: ${GREEN}${landing_disp}${PLAIN}"
        else
            echo -e " 落地出站: ${YELLOW}直连${PLAIN}"
        fi
        echo -e "---------------------------------------------"
        echo -e " 1. 安装 VLESS-TCP"
        echo -e " 2. 查看当前配置 / 分享链接"
        echo -e " 3. 修改端口"
        echo -e " 4. 修改 UUID"
        echo -e " 5. 设置 / 清除落地 IP (SOCKS5 / HTTP)"
        echo -e " 6. 重启服务"
        echo -e " 7. 卸载 VLESS-TCP"
        echo -e " 0. 退出"
        echo -e "#############################################"
        echo -e " 提示: 输入 ${GREEN}vless${PLAIN} 可随时调出此菜单"
        echo -e "#############################################"

        read -rp "请选择 [0-7]: " choice || exit 0
        case "$choice" in
            1) install_vless_tcp ;;
            2) show_config ;;
            3) change_port ;;
            4) change_uuid ;;
            5) manage_landing_ip ;;
            6)
                if [[ ! -f "$CONFIG_FILE" ]]; then
                    echo -e "${RED}尚未安装 VLESS-TCP！${PLAIN}"
                elif restart_service; then
                    echo -e "${GREEN}服务已重启。${PLAIN}"
                fi
                ;;
            7)
                if uninstall_vless_tcp; then
                    exit 0
                fi
                ;;
            0) exit 0 ;;
            *) echo -e "${RED}无效输入，请输入 0-7。${PLAIN}" ;;
        esac

        read -rp "按回车键返回主菜单..." _ || exit 0
    done
}

# 入口：未安装时无交互自动部署，已安装时进入管理菜单
main() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${YELLOW}检测到尚未安装 VLESS-TCP，开始无交互自动部署（随机高位端口）...${PLAIN}"
        install_vless_tcp
        exit $?
    fi
    menu
}

main
