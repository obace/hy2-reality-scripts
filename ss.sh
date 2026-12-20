#!/bin/bash

# ==========================================
# Shadowsocks (shadowsocks-rust) 一键管理脚本
#   - 加密方式: aes-128-gcm
#   - 传输协议: 纯 TCP (tcp_only)
#   - 快捷指令: 输入 ssmgr 即可呼出菜单 (不与系统 ss 命令冲突)
#   - 特性: 自动校验 SHA256 / 随机高位端口 / 自动放行 TCP 防火墙 / 最小权限运行 / 支持落地出站
# ==========================================

# 脚本托管地址 (用于在线安装模式创建快捷指令)
SCRIPT_URL="https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/ss.sh"

# 颜色定义
RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
PLAIN="\033[0m"

# 路径与服务定义
SS_BIN="/usr/local/bin/ssserver"
SHORTCUT_BIN="/usr/local/bin/ssmgr"
CONFIG_DIR="/etc/shadowsocks-rust"
CONFIG_FILE="${CONFIG_DIR}/config.json"
SERVICE_NAME="shadowsocks-rust"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
RUN_USER="ssrust"
SS_METHOD="aes-128-gcm"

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

# 校验 IPv4 地址
is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

# URL 编码 (用于 outbound_proxy 用户名与密码)
url_encode() {
    local LC_ALL=C
    local input="$1"
    local i ch out=""
    for (( i = 0; i < ${#input}; i++ )); do
        ch="${input:i:1}"
        case "$ch" in
            [a-zA-Z0-9.~_-]) out+="$ch" ;;
            *) printf -v ch '%%%02X' "'$ch"
               out+="$ch" ;;
        esac
    done
    printf '%s' "$out"
}

# URL-safe Base64 无填充编码 (符合 SIP002 规范)
base64url_encode() {
    printf '%s' "$1" | base64 | tr -d '\r\n' | tr '+/' '-_' | tr -d '='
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
    command -v tar >/dev/null 2>&1 || missing+=(tar)
    command -v xz >/dev/null 2>&1 || {
        if (( is_rhel )); then
            missing+=(xz)
        else
            missing+=(xz-utils)
        fi
    }
    command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)
    command -v base64 >/dev/null 2>&1 || missing+=(coreutils)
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

# 生成随机密码 (16位字母数字，兼容 pipefail)
get_random_pass() {
    local pass="" chunk
    while (( ${#pass} < 16 )); do
        chunk=$(head -c 256 /dev/urandom | LC_ALL=C tr -dc 'A-Za-z0-9')
        pass+="$chunk"
    done
    printf '%s\n' "${pass:0:16}"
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

# 获取最新 shadowsocks-rust 版本号
get_latest_version() {
    local ver
    ver=$(curl -fsSL --max-time 15 "https://api.github.com/repos/shadowsocks/shadowsocks-rust/releases/latest" \
        | sed -nE 's/.*"tag_name"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' | head -n 1)
    if [[ -n "$ver" ]]; then
        echo "$ver"
        return 0
    fi
    return 1
}

# 下载并安装 shadowsocks-rust (静态 musl 版本 + SHA256 校验)
install_ss_core() {
    echo -e "${YELLOW}正在检测架构并下载 shadowsocks-rust...${PLAIN}"
    local arch target
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)   target="x86_64-unknown-linux-musl" ;;
        aarch64|arm64)  target="aarch64-unknown-linux-musl" ;;
        *)
            echo -e "${RED}不支持的系统架构: ${arch}${PLAIN}"
            return 1
            ;;
    esac

    local version
    version=$(get_latest_version) || {
        echo -e "${RED}获取 shadowsocks-rust 最新版本失败，请检查网络连接！${PLAIN}"
        return 1
    }

    local pkg="shadowsocks-${version}.${target}.tar.xz"
    local base_url="https://github.com/shadowsocks/shadowsocks-rust/releases/download/${version}"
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

    # SHA256 校验
    if curl -fsSL --max-time 20 "${base_url}/${pkg}.sha256" -o "${tmp_dir}/${pkg}.sha256" && [[ -s "${tmp_dir}/${pkg}.sha256" ]]; then
        local expected actual
        expected=$(awk '{print $1}' "${tmp_dir}/${pkg}.sha256" | tr -d '[:space:]')
        actual=$(sha256sum "${tmp_dir}/${pkg}" | awk '{print $1}')
        if [[ -z "$expected" || "$expected" != "$actual" ]]; then
            echo -e "${RED}SHA256 校验失败！下载文件可能已损坏。${PLAIN}"
            rm -rf "$tmp_dir"
            return 1
        fi
        echo -e "${GREEN}SHA256 校验通过 (${version})。${PLAIN}"
    else
        echo -e "${YELLOW}提示：未获取到校验文件，跳过 SHA256 校验。${PLAIN}"
    fi

    if ! tar -xJf "${tmp_dir}/${pkg}" -C "$tmp_dir" ssserver; then
        echo -e "${RED}解压 ssserver 失败！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi

    install -m 755 "${tmp_dir}/ssserver" "$SS_BIN" || {
        echo -e "${RED}安装 ssserver 到 ${SS_BIN} 失败！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    }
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

# 解析落地代理地址 (支持 socks5://, socks5h://, http://, https://，自动 URL 编码认证信息)
parse_outbound_proxy_url() {
    local input="$1"
    input=$(printf '%s' "$input" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s|/+$||')

    if [[ ! "$input" =~ ^(socks5h?|https?)://(.+)$ ]]; then
        return 1
    fi

    local scheme="${BASH_REMATCH[1]}"
    local rest="${BASH_REMATCH[2]}"
    [[ "$scheme" == "socks5h" ]] && scheme="socks5"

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
    if (( is_ipv6 )) && [[ "$host" != *:* ]]; then
        return 1
    fi

    local url_host="$host"
    if (( is_ipv6 )); then
        url_host="[${host}]"
    fi

    if [[ -n "$user" ]]; then
        local enc_user enc_pass
        enc_user=$(url_encode "$user")
        enc_pass=$(url_encode "$pass")
        PARSED_OUTBOUND_URL="${scheme}://${enc_user}:${enc_pass}@${url_host}:${port}"
    else
        PARSED_OUTBOUND_URL="${scheme}://${url_host}:${port}"
    fi
    return 0
}

# 原子写入配置文件 (纯 TCP + aes-128-gcm，可选 outbound_proxy 落地)
write_config() {
    local port="$1"
    local password="$2"
    local outbound_proxy="${3:-}"
    local listen_addr
    listen_addr=$(get_listen_addr)
    local esc_pass
    esc_pass=$(json_escape "$password")
    local outbound_line=""
    if [[ -n "$outbound_proxy" ]]; then
        local esc_outbound
        esc_outbound=$(json_escape "$outbound_proxy")
        outbound_line=","$'\n'"    \"outbound_proxy\": \"${esc_outbound}\""
    fi

    mkdir -p "$CONFIG_DIR"
    local tmp_file
    tmp_file=$(mktemp "${CONFIG_DIR}/.config.json.XXXXXX") || {
        echo -e "${RED}创建临时配置文件失败！${PLAIN}"
        return 1
    }

    (
        umask 077
        cat > "$tmp_file" <<EOF
{
    "server": "${listen_addr}",
    "server_port": ${port},
    "password": "${esc_pass}",
    "method": "${SS_METHOD}",
    "mode": "tcp_only",
    "timeout": 300,
    "fast_open": false${outbound_line}
}
EOF
    ) || {
        rm -f "$tmp_file"
        echo -e "${RED}写入配置文件失败！${PLAIN}"
        return 1
    }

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
Description=Shadowsocks-Rust Server Service (TCP / aes-128-gcm)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
${user_line}
ExecStart=${SS_BIN} -c ${CONFIG_FILE}
Restart=on-failure
RestartSec=3
LimitNOFILE=65535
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

# 创建快捷指令 (ssmgr)
create_shortcut() {
    echo -e "${YELLOW}正在创建快捷指令 'ssmgr'...${PLAIN}"

    if [[ -f "$0" && -s "$0" && "$0" != "bash" && "$0" != "-bash" && "$0" != /dev/fd/* && "$0" != /proc/self/fd/* ]]; then
        if [[ -e "$SHORTCUT_BIN" && "$0" -ef "$SHORTCUT_BIN" ]]; then
            chmod +x "$SHORTCUT_BIN" 2>/dev/null || true
            echo -e "${GREEN}快捷指令 'ssmgr' 已是当前脚本，无需重复创建。${PLAIN}"
            return 0
        fi
        if cp -f "$0" "$SHORTCUT_BIN" && chmod +x "$SHORTCUT_BIN"; then
            echo -e "${GREEN}快捷指令创建成功！以后输入 ssmgr 即可管理。${PLAIN}"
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
        echo -e "${GREEN}快捷指令创建成功！以后输入 ssmgr 即可管理。${PLAIN}"
        return 0
    fi

    rm -f "$tmp_file"
    echo -e "${YELLOW}警告：快捷指令下载失败，不影响当前服务使用。${PLAIN}"
    return 1
}

# 获取公网 IPv4
get_ip() {
    local ip
    ip=$(curl -fs4 --max-time 5 ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]')
    if ! is_valid_ipv4 "$ip"; then
        ip=$(curl -fs4 --max-time 5 ifconfig.me 2>/dev/null | tr -d '[:space:]')
    fi
    if is_valid_ipv4 "$ip"; then
        echo "$ip"
    fi
}

# 从 JSON 配置读取端口
get_config_port() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    local port
    port=$(sed -nE 's/^[[:space:]]*"server_port"[[:space:]]*:[[:space:]]*([0-9]+).*/\1/p' "$CONFIG_FILE" | head -n 1)
    if is_valid_port "$port"; then
        echo "$((10#$port))"
    fi
}

# 从 JSON 配置读取加密方式
get_config_method() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    sed -nE 's/^[[:space:]]*"method"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' "$CONFIG_FILE" | head -n 1
}

# 从 JSON 配置读取密码 (支持转义字符)
get_config_password() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    awk '
        match($0, /"password"[[:space:]]*:[[:space:]]*"/) {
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
    ' "$CONFIG_FILE"
}

# 从 JSON 配置读取 outbound_proxy (支持转义字符)
get_config_outbound_proxy() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    awk '
        match($0, /"outbound_proxy"[[:space:]]*:[[:space:]]*"/) {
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
    ' "$CONFIG_FILE"
}

# 读取并校验当前配置参数
load_current_creds() {
    CURRENT_PORT=$(get_config_port)
    CURRENT_PASS=$(get_config_password)
    CURRENT_METHOD=$(get_config_method)
    CURRENT_METHOD="${CURRENT_METHOD:-$SS_METHOD}"
    CURRENT_OUTBOUND=$(get_config_outbound_proxy)
    if ! is_valid_port "$CURRENT_PORT" || [[ -z "$CURRENT_PASS" ]]; then
        echo -e "${RED}错误：无法从 ${CONFIG_FILE} 正确解析当前端口或密码，已中止修改以避免损坏配置！${PLAIN}"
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

# 安装 Shadowsocks
install_ss() {
    local old_port="" old_outbound=""
    if [[ -f "$CONFIG_FILE" || -f "$SS_BIN" ]]; then
        local confirm
        read -rp "检测到已安装 Shadowsocks，重装将覆盖现有端口和密码，是否继续？[y/N]: " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo -e "${YELLOW}已取消重新安装。${PLAIN}"
            return 0
        fi
        old_port=$(get_config_port)
        old_outbound=$(get_config_outbound_proxy)
        if [[ -n "$old_outbound" ]]; then
            echo -e "${YELLOW}提示：将保留现有落地配置 (${old_outbound})，如需清除请在菜单选 5。${PLAIN}"
        fi
    fi

    install_dependencies || {
        echo -e "${RED}依赖安装失败，请检查软件源或网络连接！${PLAIN}"
        return 1
    }

    install_ss_core || return 1
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true

    ensure_service_user

    local port password
    port=$(get_random_port)
    password=$(get_random_pass)

    write_config "$port" "$password" "$old_outbound" || return 1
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
    echo -e "${GREEN}Shadowsocks (aes-128-gcm / TCP) 安装并启动成功！${PLAIN}"
    show_config
}

# 显示配置与 SIP002 分享链接
show_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    local port password method outbound ip display_ip link_host userinfo ss_link status_text landing_text
    port=$(get_config_port)
    password=$(get_config_password)
    method=$(get_config_method)
    method="${method:-$SS_METHOD}"
    outbound=$(get_config_outbound_proxy)
    ip=$(get_ip)
    display_ip="${ip:-<服务器IP>}"
    link_host="$display_ip"
    if [[ "$link_host" == *:* && "$link_host" != \[*\] ]]; then
        link_host="[${link_host}]"
    fi

    if systemctl is-active --quiet "$SERVICE_NAME"; then
        status_text="${GREEN}运行中${PLAIN}"
    else
        status_text="${RED}未运行${PLAIN}"
    fi

    if [[ -n "$outbound" ]]; then
        landing_text="${GREEN}${outbound}${PLAIN}"
    else
        landing_text="${YELLOW}直连 (未配置落地 IP)${PLAIN}"
    fi

    userinfo=$(base64url_encode "${method}:${password}")
    ss_link="ss://${userinfo}@${link_host}:${port}#Shadowsocks-${port}"

    echo -e "\n========================================"
    echo -e "       Shadowsocks 配置信息"
    echo -e "========================================"
    echo -e "运行状态: ${status_text}"
    echo -e "IP 地址 : ${GREEN}${display_ip}${PLAIN}"
    echo -e "端口    : ${GREEN}${port}${PLAIN} (TCP)"
    echo -e "加密方式: ${GREEN}${method}${PLAIN}"
    echo -e "传输模式: ${GREEN}纯 TCP (tcp_only)${PLAIN}"
    echo -e "密码    : ${GREEN}${password}${PLAIN}"
    echo -e "落地出站: ${landing_text}"
    echo -e "========================================"
    echo -e "SIP002 分享链接 (复制导入客户端):"
    echo -e "${YELLOW}${ss_link}${PLAIN}"
    echo -e "========================================\n"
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

    if ! write_config "$new_port" "$CURRENT_PASS" "$CURRENT_OUTBOUND"; then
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

# 修改密码
change_password() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    load_current_creds || return 1

    local new_pass
    read -rp "请输入新密码 (留空则随机): " new_pass
    if [[ -z "$new_pass" ]]; then
        new_pass=$(get_random_pass)
    elif [[ "$new_pass" =~ [[:space:][:cntrl:]] ]]; then
        echo -e "${RED}密码不能包含空格或控制字符！${PLAIN}"
        return 1
    fi

    backup_config || {
        echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
        return 1
    }

    if ! write_config "$CURRENT_PORT" "$new_pass" "$CURRENT_OUTBOUND"; then
        restore_config
        return 1
    fi

    if restart_service; then
        cleanup_backup
        echo -e "${GREEN}密码已修改为: ${new_pass}${PLAIN}"
        show_config
    else
        echo -e "${YELLOW}正在回滚至原配置...${PLAIN}"
        restore_config
        systemctl restart "$SERVICE_NAME" 2>/dev/null || true
        return 1
    fi
}

# 设置或清除落地出站 (outbound_proxy: SOCKS5 / HTTP / HTTPS)
manage_landing_ip() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    load_current_creds || return 1

    echo -e "\n----------------------------------------"
    if [[ -n "$CURRENT_OUTBOUND" ]]; then
        echo -e "当前落地出站: ${GREEN}${CURRENT_OUTBOUND}${PLAIN}"
    else
        echo -e "当前落地出站: ${YELLOW}直连 (未配置落地 IP)${PLAIN}"
    fi
    echo -e "----------------------------------------"
    echo -e "请输入落地代理地址 (支持 socks5 / http / https)，例如:"
    echo -e "  ${GREEN}socks5://user:pass@1.2.3.4:1080${PLAIN}"
    echo -e "  ${GREEN}socks5://1.2.3.4:1080${PLAIN} (无认证)"
    echo -e "  ${GREEN}http://user:pass@1.2.3.4:8080${PLAIN}"
    echo -e "提示: 用户名/密码直接填原始内容 (特殊字符自动 URL 编码)"
    echo -e "提示: 输入 ${YELLOW}clear${PLAIN} 或 ${YELLOW}0${PLAIN} 恢复默认直连，直接回车取消。"

    local input
    read -rp "落地地址: " input || return 0
    if [[ -z "$input" ]]; then
        echo -e "${YELLOW}已取消修改。${PLAIN}"
        return 0
    fi

    local new_outbound=""
    if [[ "$input" == "clear" || "$input" == "0" ]]; then
        new_outbound=""
    elif parse_outbound_proxy_url "$input"; then
        new_outbound="$PARSED_OUTBOUND_URL"
    else
        echo -e "${RED}格式无效！请按 socks5://[user:pass@]IP:端口 或 http(s)://[user:pass@]IP:端口 输入。${PLAIN}"
        return 1
    fi

    backup_config || {
        echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
        return 1
    }

    if ! write_config "$CURRENT_PORT" "$CURRENT_PASS" "$new_outbound"; then
        restore_config
        return 1
    fi

    if restart_service; then
        cleanup_backup
        if [[ -z "$new_outbound" ]]; then
            echo -e "${GREEN}已清除落地 IP，恢复默认直连并重启 Shadowsocks！${PLAIN}"
        else
            echo -e "${GREEN}落地出站已设置为 ${new_outbound} 并重启 Shadowsocks！${PLAIN}"
        fi
        show_config
    else
        echo -e "${YELLOW}正在回滚至原配置...${PLAIN}"
        restore_config
        systemctl restart "$SERVICE_NAME" 2>/dev/null || true
        return 1
    fi
}

# 卸载 Shadowsocks
uninstall_ss() {
    local confirm
    read -rp "确定要卸载 Shadowsocks 吗？此操作将删除服务、配置和快捷指令 [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo -e "${YELLOW}已取消卸载。${PLAIN}"
        return 1
    fi

    local old_port=""
    [[ -f "$CONFIG_FILE" ]] && old_port=$(get_config_port)

    echo -e "${YELLOW}正在卸载 Shadowsocks...${PLAIN}"
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    systemctl disable "$SERVICE_NAME" 2>/dev/null || true

    [[ -n "$old_port" ]] && close_firewall_port "$old_port"

    rm -f "$SERVICE_FILE"
    rm -rf "$CONFIG_DIR"
    rm -f "$SS_BIN" "$SHORTCUT_BIN"
    userdel "$RUN_USER" 2>/dev/null || true
    systemctl daemon-reload
    echo -e "${GREEN}卸载完成！${PLAIN}"
    return 0
}

# 获取状态摘要
get_status_banner() {
    if [[ ! -f "$SS_BIN" && ! -f "$CONFIG_FILE" ]]; then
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
        local cur_port="" cur_outbound=""
        if [[ -f "$CONFIG_FILE" ]]; then
            cur_port=$(get_config_port)
            cur_outbound=$(get_config_outbound_proxy)
        fi
        echo -e "#############################################"
        echo -e "#   Shadowsocks 一键管理脚本 (aes-128-gcm)  #"
        echo -e "#############################################"
        echo -e " 当前状态: $(get_status_banner)"
        if [[ -n "$cur_port" ]]; then
            echo -e " 监听端口: ${GREEN}${cur_port}${PLAIN} (TCP / ${SS_METHOD})"
        fi
        if [[ -n "$cur_outbound" ]]; then
            echo -e " 落地出站: ${GREEN}${cur_outbound}${PLAIN}"
        else
            echo -e " 落地出站: ${YELLOW}直连${PLAIN}"
        fi
        echo -e "---------------------------------------------"
        echo -e " 1. 安装 Shadowsocks"
        echo -e " 2. 查看当前配置 / 分享链接"
        echo -e " 3. 修改端口"
        echo -e " 4. 修改密码"
        echo -e " 5. 设置 / 清除落地 IP (SOCKS5 / HTTP)"
        echo -e " 6. 重启服务"
        echo -e " 7. 卸载 Shadowsocks"
        echo -e " 0. 退出"
        echo -e "#############################################"
        echo -e " 提示: 输入 ${GREEN}ssmgr${PLAIN} 可随时调出此菜单"
        echo -e "#############################################"

        read -rp "请选择 [0-7]: " choice || exit 0
        case "$choice" in
            1) install_ss ;;
            2) show_config ;;
            3) change_port ;;
            4) change_password ;;
            5) manage_landing_ip ;;
            6)
                if [[ ! -f "$CONFIG_FILE" ]]; then
                    echo -e "${RED}尚未安装 Shadowsocks！${PLAIN}"
                elif restart_service; then
                    echo -e "${GREEN}服务已重启。${PLAIN}"
                fi
                ;;
            7)
                if uninstall_ss; then
                    exit 0
                fi
                ;;
            0) exit 0 ;;
            *) echo -e "${RED}无效输入，请输入 0-7。${PLAIN}" ;;
        esac

        read -rp "按回车键返回主菜单..." _ || exit 0
    done
}

# 运行菜单
menu
