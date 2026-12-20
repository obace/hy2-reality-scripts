#!/bin/bash

# ==========================================
# Hysteria 2 一键管理脚本 (自签伪装版 + 快捷指令)
#   - 快捷指令: 输入 hy2 即可呼出菜单
#   - 特性: 自动放行 UDP 防火墙 / 分地区随机伪装域名 / 证书含 SAN / 最小权限 / 支持 SOCKS5 落地
# ==========================================

# 脚本托管地址 (用于生成快捷指令)
SCRIPT_URL="https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/hy.sh"

# 各地区冷门伪装域名池 (均已实测直出 HTTP 200 text/html，无跳转、无 Cloudflare/CloudFront/Sucuri/Wix)
MASQ_POOL_US=(
    "www.cornellcollege.edu"
    "www.bennington.edu"
    "www.smcvt.edu"
    "www.grinnell.edu"
)
MASQ_POOL_SG=(
    "trinitycollege.edu.sg"
    "www.stei.edu.sg"
    "beacon.edu.sg"
    "www.edulearn.edu.sg"
)
MASQ_POOL_HK=(
    "cyt.edu.hk"
    "tpmk.edu.hk"
    "lccs.edu.hk"
    "www.wcbss.edu.hk"
)
MASQ_POOL_JP=(
    "www.nodai-nagano.ac.jp"
    "www.toribi.ac.jp"
    "www.majc.ac.jp"
    "hakodate-jc.ac.jp"
)
MASQ_POOL_KR=(
    "www.yeonsung.ac.kr"
    "www.bau.ac.kr"
    "www.chu.ac.kr"
    "www.csj.ac.kr"
)
MASQ_POOL_DE=(
    "www.ub.uni-frankfurt.de"
    "www.schirn.de"
    "www.mfk-frankfurt.de"
    "frankfurter-goethe-haus.de"
)
MASQ_POOL_UK=(
    "www.gsmd.ac.uk"
    "www.icmp.ac.uk"
    "www.rcm.ac.uk"
    "www.lipa.ac.uk"
)
MASQ_POOL_ALL=(
    "${MASQ_POOL_US[@]}"
    "${MASQ_POOL_SG[@]}"
    "${MASQ_POOL_HK[@]}"
    "${MASQ_POOL_JP[@]}"
    "${MASQ_POOL_KR[@]}"
    "${MASQ_POOL_DE[@]}"
    "${MASQ_POOL_UK[@]}"
)

# 颜色定义
RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
PLAIN="\033[0m"

# 路径定义
HY2_BIN="/usr/local/bin/hysteria"
SHORTCUT_BIN="/usr/local/bin/hy2"
LEGACY_SHORTCUT_BIN="/usr/bin/hy2"
CONFIG_DIR="/etc/hysteria"
CONFIG_FILE="${CONFIG_DIR}/config.yaml"
LANDING_FILE="${CONFIG_DIR}/landing.env"
CERT_FILE="${CONFIG_DIR}/server.crt"
KEY_FILE="${CONFIG_DIR}/server.key"
SERVICE_NAME="hysteria-server"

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

# URL 编码 (用于分享链接中的密码等字段)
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

# 校验 IPv4 地址
is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

# 安装依赖 (仅安装缺失项)
install_dependencies() {
    local missing=()
    command -v curl >/dev/null 2>&1 || missing+=(curl)
    command -v openssl >/dev/null 2>&1 || missing+=(openssl)
    command -v shuf >/dev/null 2>&1 || missing+=(coreutils)
    if [[ ! -f /etc/ssl/certs/ca-certificates.crt && ! -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
        missing+=(ca-certificates)
    fi

    if (( ${#missing[@]} == 0 )); then
        return 0
    fi

    echo -e "${YELLOW}正在检查并安装缺失依赖: ${missing[*]}...${PLAIN}"
    local os_info=""
    [[ -f /etc/os-release ]] && os_info=$(cat /etc/os-release)

    if [[ -f /etc/redhat-release ]] || echo "$os_info" | grep -qiE '^(ID|ID_LIKE)=.*(rhel|centos|fedora|rocky|almalinux)'; then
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

# 检查 UDP 端口是否已被占用
is_udp_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -Huln 2>/dev/null | awk '{print $5}' | grep -qE "[:.]${port}$"
    elif command -v netstat >/dev/null 2>&1; then
        netstat -uln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${port}$"
    else
        return 1
    fi
}

# 生成随机未占用 UDP 端口 (10000-65000)
get_random_port() {
    local port attempt
    for (( attempt = 0; attempt < 20; attempt++ )); do
        port=$(shuf -i 10000-65000 -n 1)
        if ! is_udp_port_in_use "$port"; then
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

# 解析 SOCKS5 落地地址
parse_socks5_url() {
    local input="$1"
    input=$(printf '%s' "$input" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s|/+$||')

    if [[ ! "$input" =~ ^socks5h?://(.+)$ ]]; then
        return 1
    fi

    local rest="${BASH_REMATCH[1]}"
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
    # 拒绝前导零导致的歧义，规范化为十进制端口
    port="$((10#$port))"

    # 拒绝控制字符、引号、反斜杠、空白，以及 host 中非法的路径/查询/锚点字符
    if [[ "$user" =~ [\"\'\\[:space:][:cntrl:]] ]] || \
       [[ "$pass" =~ [\"\'\\[:space:][:cntrl:]] ]] || \
       [[ "$host" =~ [\"\'\\[:space:][:cntrl:]/?#] ]]; then
        return 1
    fi
    if (( is_ipv6 )) && [[ "$host" != *:* ]]; then
        return 1
    fi

    local display_host="$host"
    if (( is_ipv6 )); then
        display_host="[${host}]"
    fi

    if [[ -n "$user" ]]; then
        PARSED_SOCKS_URL="socks5://${user}:${pass}@${display_host}:${port}"
    else
        PARSED_SOCKS_URL="socks5://${display_host}:${port}"
    fi
    PARSED_SOCKS_USER="$user"
    PARSED_SOCKS_PASS="$pass"
    PARSED_SOCKS_HOST="$host"
    PARSED_SOCKS_PORT="$port"
    return 0
}

# 安全加载落地 IP 配置 (不使用 source，避免 $ 展开与命令注入)
load_landing() {
    SOCKS_URL=""
    SOCKS_USER=""
    SOCKS_PASS=""
    SOCKS_HOST=""
    SOCKS_PORT=""
    [[ -f "$LANDING_FILE" ]] || return 0

    local line key val
    while IFS= read -r line || [[ -n "$line" ]]; do
        [[ "$line" == *=* ]] || continue
        key="${line%%=*}"
        val="${line#*=}"
        # 兼容旧版本带外层双引号/单引号的 landing.env
        if (( ${#val} >= 2 )); then
            if [[ "${val:0:1}" == '"' && "${val: -1}" == '"' ]] || \
               [[ "${val:0:1}" == "'" && "${val: -1}" == "'" ]]; then
                val="${val:1:${#val}-2}"
            fi
        fi
        case "$key" in
            SOCKS_URL)  SOCKS_URL="$val" ;;
            SOCKS_USER) SOCKS_USER="$val" ;;
            SOCKS_PASS) SOCKS_PASS="$val" ;;
            SOCKS_HOST) SOCKS_HOST="$val" ;;
            SOCKS_PORT) SOCKS_PORT="$val" ;;
        esac
    done < "$LANDING_FILE"
}

# 安全保存落地 IP 配置 (原子写入，避免 $ 展开与权限窗口)
save_landing() {
    mkdir -p "$CONFIG_DIR"
    local tmp_file
    tmp_file=$(mktemp "${CONFIG_DIR}/.landing.env.XXXXXX") || return 1
    (
        umask 077
        printf 'SOCKS_URL=%s\n' "$1"
        printf 'SOCKS_USER=%s\n' "$2"
        printf 'SOCKS_PASS=%s\n' "$3"
        printf 'SOCKS_HOST=%s\n' "$4"
        printf 'SOCKS_PORT=%s\n' "$5"
    ) > "$tmp_file" || { rm -f "$tmp_file"; return 1; }
    chmod 600 "$tmp_file"
    chown root:root "$tmp_file" 2>/dev/null || true
    mv -f "$tmp_file" "$LANDING_FILE"
}

# 校验域名格式
is_valid_domain() {
    local d="$1"
    [[ "$d" =~ ^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$ ]] && (( ${#d} <= 253 ))
}

# 从指定候选列表中随机抽取一个域名
pick_random_domain() {
    local -a pool=("$@")
    local count=${#pool[@]}
    (( count > 0 )) || return 1
    if command -v shuf >/dev/null 2>&1; then
        printf '%s\n' "${pool[@]}" | shuf -n 1
    else
        printf '%s\n' "${pool[RANDOM % count]}"
    fi
}

# 交互式选择国家/地区并随机匹配伪装域名 (结果写入 SELECTED_DOMAIN)
select_masq_domain() {
    SELECTED_DOMAIN=""
    local choice region_name="" custom=""
    while true; do
        echo -e "\n----------------------------------------"
        echo -e "请选择伪装域名地区 (将随机匹配该地区域名):"
        echo -e "  ${GREEN}1.${PLAIN} 美国 (US)"
        echo -e "  ${GREEN}2.${PLAIN} 新加坡 (SG)"
        echo -e "  ${GREEN}3.${PLAIN} 香港 (HK)"
        echo -e "  ${GREEN}4.${PLAIN} 日本 (JP)"
        echo -e "  ${GREEN}5.${PLAIN} 韩国 (KR)"
        echo -e "  ${GREEN}6.${PLAIN} 法兰克福 / 德国 (DE)"
        echo -e "  ${GREEN}7.${PLAIN} 英国 (UK)"
        echo -e "  ${GREEN}8.${PLAIN} 随机所有地区 (默认，直接回车)"
        echo -e "  ${GREEN}9.${PLAIN} 手动输入自定义域名"
        echo -e "----------------------------------------"
        read -rp "请选择 [1-9] (默认 8): " choice || return 1
        choice="${choice:-8}"
        case "$choice" in
            1) region_name="美国 (US)"; SELECTED_DOMAIN=$(pick_random_domain "${MASQ_POOL_US[@]}") ;;
            2) region_name="新加坡 (SG)"; SELECTED_DOMAIN=$(pick_random_domain "${MASQ_POOL_SG[@]}") ;;
            3) region_name="香港 (HK)"; SELECTED_DOMAIN=$(pick_random_domain "${MASQ_POOL_HK[@]}") ;;
            4) region_name="日本 (JP)"; SELECTED_DOMAIN=$(pick_random_domain "${MASQ_POOL_JP[@]}") ;;
            5) region_name="韩国 (KR)"; SELECTED_DOMAIN=$(pick_random_domain "${MASQ_POOL_KR[@]}") ;;
            6) region_name="法兰克福 / 德国 (DE)"; SELECTED_DOMAIN=$(pick_random_domain "${MASQ_POOL_DE[@]}") ;;
            7) region_name="英国 (UK)"; SELECTED_DOMAIN=$(pick_random_domain "${MASQ_POOL_UK[@]}") ;;
            8) region_name="所有地区随机"; SELECTED_DOMAIN=$(pick_random_domain "${MASQ_POOL_ALL[@]}") ;;
            9)
                read -rp "请输入伪装域名 (例如 www.example.com): " custom || return 1
                custom=$(printf '%s' "$custom" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s|^https?://||; s|/.*$||')
                if ! is_valid_domain "$custom"; then
                    echo -e "${RED}域名格式无效，请重新选择！${PLAIN}"
                    continue
                fi
                region_name="自定义"
                SELECTED_DOMAIN="$custom"
                ;;
            *)
                echo -e "${RED}无效输入，请输入 1-9。${PLAIN}"
                continue
                ;;
        esac
        if [[ -z "$SELECTED_DOMAIN" ]]; then
            echo -e "${RED}域名抽取失败，请重试。${PLAIN}"
            continue
        fi
        echo -e "${GREEN}已选地区: ${region_name} -> 伪装域名: ${SELECTED_DOMAIN}${PLAIN}"
        return 0
    done
}

# 生成自签名证书 (CN + SAN=伪装域名)
generate_cert() {
    local domain="$1"
    if ! is_valid_domain "$domain"; then
        echo -e "${RED}无效的证书域名: ${domain}${PLAIN}"
        return 1
    fi
    echo -e "${YELLOW}正在生成自签名证书 (域名: ${domain})...${PLAIN}"
    mkdir -p "$CONFIG_DIR"

    local openssl_conf err_out rc
    openssl_conf=$(mktemp) || {
        echo -e "${RED}创建临时文件失败！${PLAIN}"
        return 1
    }

    cat > "$openssl_conf" <<EOF
[req]
default_bits = 2048
prompt = no
default_md = sha256
distinguished_name = dn
x509_extensions = v3_req

[dn]
CN = ${domain}

[v3_req]
basicConstraints = CA:FALSE
keyUsage = digitalSignature, keyEncipherment
extendedKeyUsage = serverAuth
subjectAltName = @alt_names

[alt_names]
DNS.1 = ${domain}
EOF

    # 使用 umask 077 避免私钥刚创建时短暂全局可读
    err_out=$( (
        umask 077
        openssl req -x509 -nodes -days 3650 -newkey rsa:2048 \
            -keyout "$KEY_FILE" -out "$CERT_FILE" \
            -config "$openssl_conf" -extensions v3_req
    ) 2>&1 >/dev/null )
    rc=$?
    rm -f "$openssl_conf"

    if [[ $rc -ne 0 || ! -s "$CERT_FILE" || ! -s "$KEY_FILE" ]]; then
        echo -e "${RED}自签名证书生成失败！${PLAIN}"
        [[ -n "$err_out" ]] && echo -e "${RED}${err_out}${PLAIN}"
        return 1
    fi

    chmod 644 "$CERT_FILE"
    chmod 600 "$KEY_FILE"
}

# 设置配置目录及证书权限 (优先使用 hysteria 用户最小权限)
apply_permissions() {
    if id hysteria >/dev/null 2>&1; then
        chown hysteria:hysteria "$CONFIG_DIR"
        chmod 750 "$CONFIG_DIR"
        if [[ -f "$CERT_FILE" ]]; then
            chown hysteria:hysteria "$CERT_FILE"
            chmod 644 "$CERT_FILE"
        fi
        if [[ -f "$KEY_FILE" ]]; then
            chown hysteria:hysteria "$KEY_FILE"
            chmod 600 "$KEY_FILE"
        fi
        if [[ -f "$CONFIG_FILE" ]]; then
            chown hysteria:hysteria "$CONFIG_FILE"
            chmod 600 "$CONFIG_FILE"
        fi
    else
        chmod 755 "$CONFIG_DIR"
        [[ -f "$CERT_FILE" ]] && chmod 644 "$CERT_FILE"
        [[ -f "$KEY_FILE" ]] && chmod 600 "$KEY_FILE"
        [[ -f "$CONFIG_FILE" ]] && chmod 600 "$CONFIG_FILE"
    fi

    # landing.env 仅由 root 脚本读取
    if [[ -f "$LANDING_FILE" ]]; then
        chown root:root "$LANDING_FILE" 2>/dev/null || true
        chmod 600 "$LANDING_FILE"
    fi
}

# 原子写入配置文件
write_config() {
    local port="$1"
    local password="$2"
    local domain="${3:-}"
    if [[ -z "$domain" ]]; then
        domain=$(get_config_sni)
    fi
    if ! is_valid_domain "$domain"; then
        echo -e "${RED}无效的伪装域名: ${domain}${PLAIN}"
        return 1
    fi
    mkdir -p "$CONFIG_DIR"
    load_landing

    local tmp_file
    tmp_file=$(mktemp "${CONFIG_DIR}/.config.yaml.XXXXXX") || {
        echo -e "${RED}创建临时配置文件失败！${PLAIN}"
        return 1
    }

    (
        umask 077
        cat > "$tmp_file" <<EOF
listen: :$port

tls:
  cert: $CERT_FILE
  key: $KEY_FILE

auth:
  type: password
  password: "$password"

masquerade:
  type: proxy
  proxy:
    url: https://${domain}
    rewriteHost: true
EOF

        if [[ -n "$SOCKS_HOST" && -n "$SOCKS_PORT" ]]; then
            local addr
            if [[ "$SOCKS_HOST" == *:* ]]; then
                addr="[${SOCKS_HOST}]:${SOCKS_PORT}"
            else
                addr="${SOCKS_HOST}:${SOCKS_PORT}"
            fi
            cat >> "$tmp_file" <<EOF

outbounds:
  - name: socks_landing
    type: socks5
    socks5:
      addr: "$addr"
EOF
            if [[ -n "$SOCKS_USER" && -n "$SOCKS_PASS" ]]; then
                cat >> "$tmp_file" <<EOF
      username: "$SOCKS_USER"
      password: "$SOCKS_PASS"
EOF
            fi
        fi
    ) || {
        rm -f "$tmp_file"
        echo -e "${RED}写入配置文件失败！${PLAIN}"
        return 1
    }

    mv -f "$tmp_file" "$CONFIG_FILE"
    apply_permissions
}

# 放行防火墙 UDP 端口 (互斥检测防火墙后端，避免重复污染规则)
open_firewall_port() {
    local port="$1"
    is_valid_port "$port" || return 1
    echo -e "${YELLOW}正在放行防火墙 UDP 端口 ($port)...${PLAIN}"

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        if ! ufw allow "$port/udp" >/dev/null 2>&1; then
            echo -e "${YELLOW}警告：ufw 放行 UDP $port 失败，请手动检查。${PLAIN}"
        fi
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        if ! firewall-cmd --add-port="$port/udp" --permanent >/dev/null 2>&1 || \
           ! firewall-cmd --reload >/dev/null 2>&1; then
            echo -e "${YELLOW}警告：firewalld 放行 UDP $port 失败，请手动检查。${PLAIN}"
        fi
    elif command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || \
            iptables -I INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || \
            echo -e "${YELLOW}警告：iptables 放行 UDP $port 失败，请手动检查。${PLAIN}"
        if command -v ip6tables >/dev/null 2>&1; then
            ip6tables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || \
                ip6tables -I INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || true
        fi
        if command -v netfilter-persistent >/dev/null 2>&1; then
            netfilter-persistent save >/dev/null 2>&1 || true
        else
            echo -e "${YELLOW}提示：如需重启后保留 iptables 规则，请安装 netfilter-persistent 或手动保存规则。${PLAIN}"
        fi
    elif command -v nft >/dev/null 2>&1; then
        echo -e "${YELLOW}提示：检测到 nftables，未自动修改规则表，请确认已放行 UDP $port。${PLAIN}"
    fi
}

# 关闭旧的防火墙 UDP 端口
close_firewall_port() {
    local port="$1"
    is_valid_port "$port" || return 0
    echo -e "${YELLOW}正在清理旧防火墙 UDP 端口 ($port)...${PLAIN}"

    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi "Status: active"; then
        ufw delete allow "$port/udp" >/dev/null 2>&1 || true
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        if firewall-cmd --query-port="$port/udp" --permanent >/dev/null 2>&1; then
            firewall-cmd --remove-port="$port/udp" --permanent >/dev/null 2>&1 || true
            firewall-cmd --reload >/dev/null 2>&1 || true
        fi
    elif command -v iptables >/dev/null 2>&1; then
        while iptables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null; do
            iptables -D INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || break
        done
        if command -v ip6tables >/dev/null 2>&1; then
            while ip6tables -C INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null; do
                ip6tables -D INPUT -p udp --dport "$port" -j ACCEPT 2>/dev/null || break
            done
        fi
        if command -v netfilter-persistent >/dev/null 2>&1; then
            netfilter-persistent save >/dev/null 2>&1 || true
        fi
    fi
}

# 创建快捷指令 (hy2)
create_shortcut() {
    echo -e "${YELLOW}正在创建快捷指令 'hy2'...${PLAIN}"

    if [[ -f "$0" && -s "$0" && "$0" != "bash" && "$0" != "-bash" && "$0" != /dev/fd/* && "$0" != /proc/self/fd/* ]]; then
        if [[ -e "$SHORTCUT_BIN" && "$0" -ef "$SHORTCUT_BIN" ]]; then
            chmod +x "$SHORTCUT_BIN" 2>/dev/null || true
            rm -f "$LEGACY_SHORTCUT_BIN"
            echo -e "${GREEN}快捷指令 'hy2' 已是当前脚本，无需重复创建。${PLAIN}"
            return 0
        fi
        if cp -f "$0" "$SHORTCUT_BIN" && chmod +x "$SHORTCUT_BIN"; then
            rm -f "$LEGACY_SHORTCUT_BIN"
            echo -e "${GREEN}快捷指令创建成功！以后输入 hy2 即可管理。${PLAIN}"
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
        echo -e "${GREEN}快捷指令创建成功！以后输入 hy2 即可管理。${PLAIN}"
        return 0
    fi

    rm -f "$tmp_file"
    echo -e "${YELLOW}警告：快捷指令下载失败，不影响当前服务使用。${PLAIN}"
    return 1
}

# 下载并执行官方安装脚本 (避免 bash <(curl ...) 吞掉下载失败)
run_official_installer() {
    local tmp_script rc
    tmp_script=$(mktemp) || return 1
    if ! curl -fsSL --max-time 30 https://get.hy2.sh/ -o "$tmp_script" || [[ ! -s "$tmp_script" ]]; then
        rm -f "$tmp_script"
        return 1
    fi
    bash "$tmp_script" "$@"
    rc=$?
    rm -f "$tmp_script"
    return $rc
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

# 从配置文件读取端口 (兼容引号、IPv6 及行内注释)
get_config_port() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    local port
    port=$(awk '
        /^[[:space:]]*listen:[[:space:]]*/ {
            line = $0
            sub(/^[[:space:]]*listen:[[:space:]]*/, "", line)
            sub(/[[:space:]]+#.*$/, "", line)
            sub(/[[:space:]]*$/, "", line)
            if (length(line) >= 2) {
                fc = substr(line, 1, 1)
                lc = substr(line, length(line), 1)
                if ((fc == "\"" && lc == "\"") || (fc == sprintf("%c", 39) && lc == sprintf("%c", 39))) {
                    line = substr(line, 2, length(line) - 2)
                }
            }
            if (match(line, /:[0-9]+$/)) {
                print substr(line, RSTART + 1, RLENGTH - 1)
                exit
            }
        }
    ' "$CONFIG_FILE")
    if is_valid_port "$port"; then
        echo "$((10#$port))"
    fi
}

# 从配置文件读取 auth 下的密码 (兼容引号内 # 及行内注释)
get_config_password() {
    [[ -f "$CONFIG_FILE" ]] || return 1
    awk '
        /^[[:alpha:]_]+:[[:space:]]*(#.*)?$/ {
            in_auth = ($0 ~ /^auth:[[:space:]]*(#.*)?$/)
            next
        }
        in_auth && /^[[:space:]]+password:[[:space:]]*/ {
            val = $0
            sub(/^[[:space:]]+password:[[:space:]]*/, "", val)
            sub(/[[:space:]]*$/, "", val)
            fc = substr(val, 1, 1)
            sq = sprintf("%c", 39)
            if (fc == "\"" || fc == sq) {
                end = 0
                for (i = 2; i <= length(val); i++) {
                    c = substr(val, i, 1)
                    if (fc == "\"" && c == "\\") { i++; continue }
                    if (c == fc) { end = i; break }
                }
                if (end > 1) {
                    print substr(val, 2, end - 2)
                    exit
                }
            }
            sub(/[[:space:]]+#.*$/, "", val)
            sub(/[[:space:]]*$/, "", val)
            print val
            exit
        }
    ' "$CONFIG_FILE"
}

# 从配置文件读取 masquerade.proxy.url 中的伪装域名 (失败则回退到证书 CN)
get_config_sni() {
    local domain=""
    if [[ -f "$CONFIG_FILE" ]]; then
        domain=$(awk '
            /^[[:alpha:]_]+:[[:space:]]*(#.*)?$/ {
                in_masq = ($0 ~ /^masquerade:[[:space:]]*(#.*)?$/)
                next
            }
            in_masq && /^[[:space:]]+url:[[:space:]]*/ {
                val = $0
                sub(/^[[:space:]]+url:[[:space:]]*/, "", val)
                sub(/[[:space:]]+#.*$/, "", val)
                sub(/[[:space:]]*$/, "", val)
                if (length(val) >= 2) {
                    fc = substr(val, 1, 1)
                    lc = substr(val, length(val), 1)
                    if ((fc == "\"" && lc == "\"") || (fc == sprintf("%c", 39) && lc == sprintf("%c", 39))) {
                        val = substr(val, 2, length(val) - 2)
                    }
                }
                sub(/^https?:\/\//, "", val)
                sub(/\/.*$/, "", val)
                sub(/:[0-9]+$/, "", val)
                print val
                exit
            }
        ' "$CONFIG_FILE")
    fi
    if ! is_valid_domain "$domain" && [[ -f "$CERT_FILE" ]] && command -v openssl >/dev/null 2>&1; then
        domain=$(openssl x509 -in "$CERT_FILE" -noout -subject 2>/dev/null | sed -nE 's/.*CN[[:space:]]*=[[:space:]]*([^,\/]+).*/\1/p' | tr -d '[:space:]')
    fi
    if is_valid_domain "$domain"; then
        echo "$domain"
    fi
}

# 备份当前配置以便失败回滚
backup_configs() {
    BACKUP_CONFIG=""
    BACKUP_LANDING=""
    BACKUP_HAD_LANDING=0
    if [[ -f "$CONFIG_FILE" ]]; then
        BACKUP_CONFIG=$(mktemp) || return 1
        cp -p "$CONFIG_FILE" "$BACKUP_CONFIG" || { rm -f "$BACKUP_CONFIG"; return 1; }
    fi
    if [[ -f "$LANDING_FILE" ]]; then
        BACKUP_HAD_LANDING=1
        BACKUP_LANDING=$(mktemp) || { rm -f "$BACKUP_CONFIG"; return 1; }
        cp -p "$LANDING_FILE" "$BACKUP_LANDING" || { rm -f "$BACKUP_CONFIG" "$BACKUP_LANDING"; return 1; }
    fi
    return 0
}

restore_configs() {
    if [[ -n "$BACKUP_CONFIG" && -f "$BACKUP_CONFIG" ]]; then
        mv -f "$BACKUP_CONFIG" "$CONFIG_FILE"
    fi
    if (( BACKUP_HAD_LANDING )) && [[ -n "$BACKUP_LANDING" && -f "$BACKUP_LANDING" ]]; then
        mv -f "$BACKUP_LANDING" "$LANDING_FILE"
    else
        rm -f "$LANDING_FILE"
    fi
    apply_permissions
}

cleanup_backups() {
    [[ -n "$BACKUP_CONFIG" ]] && rm -f "$BACKUP_CONFIG"
    [[ -n "$BACKUP_LANDING" ]] && rm -f "$BACKUP_LANDING"
    BACKUP_CONFIG=""
    BACKUP_LANDING=""
    BACKUP_HAD_LANDING=0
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

# 安装 Hysteria 2
install_hy2() {
    local old_port=""
    if [[ -f "$CONFIG_FILE" || -f "$HY2_BIN" ]]; then
        local confirm
        read -rp "检测到已安装 Hysteria 2，重装将覆盖现有端口、密码和证书，是否继续？[y/N]: " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo -e "${YELLOW}已取消重新安装。${PLAIN}"
            return 0
        fi
        old_port=$(get_config_port)
        load_landing
        if [[ -n "$SOCKS_URL" ]]; then
            echo -e "${YELLOW}提示：将保留现有落地配置 (${SOCKS_URL})，如需清除请在菜单选 5。${PLAIN}"
        fi
    fi

    install_dependencies || {
        echo -e "${RED}依赖安装失败，请检查软件源或网络连接！${PLAIN}"
        return 1
    }

    echo -e "${YELLOW}正在下载并安装 Hysteria 2 核心...${PLAIN}"
    if ! run_official_installer; then
        echo -e "${RED}Hysteria 2 官方脚本安装失败，请检查网络连接！${PLAIN}"
        return 1
    fi

    systemctl stop "$SERVICE_NAME" 2>/dev/null

    local port password sni
    select_masq_domain || {
        echo -e "${YELLOW}已取消安装。${PLAIN}"
        return 1
    }
    sni="$SELECTED_DOMAIN"
    port=$(get_random_port)
    password=$(get_random_pass)

    generate_cert "$sni" || return 1
    write_config "$port" "$password" "$sni" || return 1
    open_firewall_port "$port"

    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
    if ! restart_service; then
        return 1
    fi

    if [[ -n "$old_port" && "$old_port" != "$port" ]]; then
        close_firewall_port "$old_port"
    fi

    create_shortcut
    echo -e "${GREEN}Hysteria 2 安装并启动成功！${PLAIN}"
    show_config
}

# 显示配置
show_config() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    load_landing
    local port password encoded_pass sni ip display_ip link_host hy2_link status_text landing_text
    port=$(get_config_port)
    password=$(get_config_password)
    encoded_pass=$(url_encode "$password")
    sni=$(get_config_sni)
    sni="${sni:-<伪装域名>}"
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

    if [[ -n "$SOCKS_URL" ]]; then
        landing_text="${GREEN}${SOCKS_URL}${PLAIN}"
    else
        landing_text="${YELLOW}直连 (未配置落地 IP)${PLAIN}"
    fi

    echo -e "\n========================================"
    echo -e "       Hysteria 2 配置信息"
    echo -e "========================================"
    echo -e "运行状态: ${status_text}"
    echo -e "IP 地址 : ${GREEN}${display_ip}${PLAIN}"
    echo -e "端口    : ${GREEN}${port}${PLAIN} (UDP)"
    echo -e "密码    : ${GREEN}${password}${PLAIN}"
    echo -e "伪装/SNI: ${GREEN}${sni}${PLAIN}"
    echo -e "落地出站: ${landing_text}"
    echo -e "========================================"

    hy2_link="hy2://${encoded_pass}@${link_host}:${port}/?insecure=1&sni=${sni}#Hysteria2-${sni}"
    echo -e "分享链接 (复制导入客户端):"
    echo -e "${YELLOW}${hy2_link}${PLAIN}"
    echo -e "========================================"
    echo -e "${YELLOW}注意：自签名证书需在客户端开启【允许不安全连接 / 跳过证书验证】。${PLAIN}\n"
}

# 读取并校验当前端口、密码和伪装域名
load_current_creds() {
    CURRENT_PORT=$(get_config_port)
    CURRENT_PASS=$(get_config_password)
    CURRENT_SNI=$(get_config_sni)
    if ! is_valid_port "$CURRENT_PORT" || [[ -z "$CURRENT_PASS" ]] || ! is_valid_domain "$CURRENT_SNI"; then
        echo -e "${RED}错误：无法从 ${CONFIG_FILE} 正确解析当前端口、密码或伪装域名，已中止修改以避免损坏配置！${PLAIN}"
        return 1
    fi
    return 0
}

# 修改端口
change_port() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    load_current_creds || return 1

    local new_port
    read -rp "请输入新端口 [1-65535] (留空则随机): " new_port
    if [[ -z "$new_port" ]]; then
        new_port=$(get_random_port)
    elif ! is_valid_port "$new_port"; then
        echo -e "${RED}无效端口，请输入 1 到 65535 之间的数字！${PLAIN}"
        return 1
    else
        new_port="$((10#$new_port))"
    fi

    backup_configs || {
        echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
        return 1
    }

    if ! write_config "$new_port" "$CURRENT_PASS" "$CURRENT_SNI"; then
        restore_configs
        return 1
    fi
    open_firewall_port "$new_port"

    if restart_service; then
        cleanup_backups
        if [[ "$CURRENT_PORT" != "$new_port" ]]; then
            close_firewall_port "$CURRENT_PORT"
        fi
        echo -e "${GREEN}端口已修改为: $new_port${PLAIN}"
        show_config
    else
        echo -e "${YELLOW}正在回滚至原配置 (端口: $CURRENT_PORT)...${PLAIN}"
        restore_configs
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
    elif [[ "$new_pass" =~ [[:space:][:cntrl:]\"\'\\] ]]; then
        echo -e "${RED}密码不能包含空格、控制字符、引号或反斜杠！${PLAIN}"
        return 1
    fi

    backup_configs || {
        echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
        return 1
    }

    if ! write_config "$CURRENT_PORT" "$new_pass" "$CURRENT_SNI"; then
        restore_configs
        return 1
    fi

    if restart_service; then
        cleanup_backups
        echo -e "${GREEN}密码已修改为: $new_pass${PLAIN}"
        show_config
    else
        echo -e "${YELLOW}正在回滚至原配置...${PLAIN}"
        restore_configs
        systemctl restart "$SERVICE_NAME" 2>/dev/null || true
        return 1
    fi
}

# 设置或清除落地 IP (SOCKS5)
manage_landing_ip() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}配置文件不存在，请先安装！${PLAIN}"
        return 1
    fi

    load_landing
    echo -e "\n----------------------------------------"
    if [[ -n "$SOCKS_URL" ]]; then
        echo -e "当前落地出站: ${GREEN}${SOCKS_URL}${PLAIN}"
    else
        echo -e "当前落地出站: ${YELLOW}直连 (未配置落地 IP)${PLAIN}"
    fi
    echo -e "----------------------------------------"
    echo -e "请输入落地 SOCKS5 地址，例如:"
    echo -e "  ${GREEN}socks5://user:pass@1.2.3.4:1080${PLAIN}"
    echo -e "  ${GREEN}socks5://1.2.3.4:1080${PLAIN} (无认证)"
    echo -e "提示: 输入 ${YELLOW}clear${PLAIN} 或 ${YELLOW}0${PLAIN} 恢复默认直连，直接回车取消。"

    local input
    read -rp "落地地址: " input
    if [[ -z "$input" ]]; then
        echo -e "${YELLOW}已取消修改。${PLAIN}"
        return 0
    fi

    load_current_creds || return 1

    if [[ "$input" == "clear" || "$input" == "0" ]]; then
        backup_configs || {
            echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
            return 1
        }
        rm -f "$LANDING_FILE"
        if ! write_config "$CURRENT_PORT" "$CURRENT_PASS" "$CURRENT_SNI"; then
            restore_configs
            return 1
        fi
        if restart_service; then
            cleanup_backups
            echo -e "${GREEN}已清除落地 IP，恢复默认直连并重启 Hysteria 2！${PLAIN}"
            show_config
        else
            echo -e "${YELLOW}正在回滚至原配置...${PLAIN}"
            restore_configs
            systemctl restart "$SERVICE_NAME" 2>/dev/null || true
            return 1
        fi
        return 0
    fi

    if ! parse_socks5_url "$input"; then
        echo -e "${RED}格式无效！请按 socks5://用户名:密码@IP:端口 或 socks5://IP:端口 格式输入。${PLAIN}"
        return 1
    fi

    backup_configs || {
        echo -e "${RED}备份现有配置失败，已中止修改！${PLAIN}"
        return 1
    }

    if ! save_landing "$PARSED_SOCKS_URL" "$PARSED_SOCKS_USER" "$PARSED_SOCKS_PASS" "$PARSED_SOCKS_HOST" "$PARSED_SOCKS_PORT" || \
       ! write_config "$CURRENT_PORT" "$CURRENT_PASS" "$CURRENT_SNI"; then
        restore_configs
        return 1
    fi

    if restart_service; then
        cleanup_backups
        echo -e "${GREEN}落地 IP 已设置为 ${PARSED_SOCKS_URL} 并自动重启 Hysteria 2！${PLAIN}"
        show_config
    else
        echo -e "${YELLOW}正在回滚至原配置...${PLAIN}"
        restore_configs
        systemctl restart "$SERVICE_NAME" 2>/dev/null || true
        return 1
    fi
}

# 卸载
uninstall_hy2() {
    local confirm
    read -rp "确定要卸载 Hysteria 2 吗？此操作将删除服务、配置和快捷指令 [y/N]: " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo -e "${YELLOW}已取消卸载。${PLAIN}"
        return 1
    fi

    local old_port=""
    [[ -f "$CONFIG_FILE" ]] && old_port=$(get_config_port)

    echo -e "${YELLOW}正在卸载 Hysteria 2...${PLAIN}"
    systemctl stop "$SERVICE_NAME" 2>/dev/null
    systemctl disable "$SERVICE_NAME" 2>/dev/null

    # 优先使用官方卸载参数，失败时兜底手动清理
    run_official_installer --remove 2>/dev/null || true

    [[ -n "$old_port" ]] && close_firewall_port "$old_port"

    rm -f "/etc/systemd/system/${SERVICE_NAME}.service"
    rm -f "/etc/systemd/system/${SERVICE_NAME}@.service"
    rm -rf "/etc/systemd/system/${SERVICE_NAME}.service.d"
    rm -rf "$CONFIG_DIR"
    rm -f "$HY2_BIN" "$SHORTCUT_BIN" "$LEGACY_SHORTCUT_BIN"
    userdel hysteria 2>/dev/null
    systemctl daemon-reload
    echo -e "${GREEN}卸载完成！${PLAIN}"
    return 0
}

# 获取当前状态摘要
get_status_banner() {
    if [[ ! -f "$HY2_BIN" && ! -f "$CONFIG_FILE" ]]; then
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
        load_landing
        local cur_sni=""
        [[ -f "$CONFIG_FILE" ]] && cur_sni=$(get_config_sni)
        echo -e "#############################################"
        echo -e "#    Hysteria 2 一键管理脚本 (自签伪装版)   #"
        echo -e "#############################################"
        echo -e " 当前状态: $(get_status_banner)"
        if [[ -n "$cur_sni" ]]; then
            echo -e " 伪装域名: ${GREEN}${cur_sni}${PLAIN}"
        fi
        if [[ -n "$SOCKS_URL" ]]; then
            echo -e " 落地出站: ${GREEN}${SOCKS_URL}${PLAIN}"
        else
            echo -e " 落地出站: ${YELLOW}直连${PLAIN}"
        fi
        echo -e "---------------------------------------------"
        echo -e " 1. 安装 Hysteria 2"
        echo -e " 2. 查看当前配置 / 分享链接"
        echo -e " 3. 修改端口"
        echo -e " 4. 修改密码"
        echo -e " 5. 设置 / 清除落地 IP (SOCKS5)"
        echo -e " 6. 重启服务"
        echo -e " 7. 卸载 Hysteria 2"
        echo -e " 0. 退出"
        echo -e "#############################################"
        echo -e " 提示: 输入 ${GREEN}hy2${PLAIN} 可随时调出此菜单"
        echo -e "#############################################"

        read -rp "请选择 [0-7]: " choice || exit 0
        case "$choice" in
            1) install_hy2 ;;
            2) show_config ;;
            3) change_port ;;
            4) change_password ;;
            5) manage_landing_ip ;;
            6)
                if [[ ! -f "$CONFIG_FILE" ]]; then
                    echo -e "${RED}尚未安装 Hysteria 2！${PLAIN}"
                elif restart_service; then
                    echo -e "${GREEN}服务已重启。${PLAIN}"
                fi
                ;;
            7)
                if uninstall_hy2; then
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
