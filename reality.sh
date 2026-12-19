#!/bin/bash

# ==========================================
# Xray-core VLESS + Vision + REALITY 一键管理脚本
#   - 协议: VLESS + TCP + XTLS-Vision + REALITY
#   - 快捷指令: 输入 vless 即可呼出菜单
# ==========================================

# 脚本托管地址 (用于在线安装模式创建快捷指令)
SCRIPT_URL="https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/reality.sh"

# 字体颜色配置
RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
PLAIN="\033[0m"

# 路径与服务定义
XRAY_BIN="/usr/local/bin/xray"
SHARE_DIR="/usr/local/share/xray"
CONFIG_DIR="/usr/local/etc/xray-reality"
CONFIG_FILE="${CONFIG_DIR}/config.json"
META_FILE="${CONFIG_DIR}/meta.env"
SERVICE_NAME="xray-reality"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
SHORTCUT_BIN="/usr/local/bin/vless"
LEGACY_SHORTCUT_BIN="/usr/local/bin/reality"

# 内置冷门日本学校官网 SNI 池 (均已实测支持 TLS 1.3 + HTTP/2，非 Cloudflare)
SNI_POOL_JP=(
    "www.oki-hs.ed.jp"
    "www.nodai-nagano.ac.jp"
    "www.majc.ac.jp"
    "hakodate-otani.ac.jp"
    "www.oojc.ac.jp"
    "hakodate-jc.ac.jp"
    "www.toribi.ac.jp"
    "www.tcmn.ac.jp"
    "nib.ac.jp"
    "shimade.ac.jp"
    "trinity.ac.jp"
    "www.icmn.ac.jp"
    "www.rcs.ac.jp"
    "www.tiac.ac.jp"
    "rkccs.ac.jp"
    "core-akita.ac.jp"
    "www.akita-beauty.ac.jp"
    "kac.ac.jp"
    "www.ryokuseikan.ac.jp"
    "codo.ac.jp"
    "www.oac.ac.jp"
    "sci-tec.ac.jp"
    "obs.ac.jp"
    "laughandpeace.ac.jp"
)

# 内置冷门新加坡学校官网 SNI 池 (均已实测支持 TLS 1.3 + HTTP/2，非 Cloudflare/Sucuri/CloudFront)
SNI_POOL_SG=(
    "hanbridge.edu.sg"
    "sstc.edu.sg"
    "www.edulearn.edu.sg"
    "ega.edu.sg"
    "trinitycollege.edu.sg"
    "www.nycollege.edu.sg"
    "beacon.edu.sg"
    "www.stei.edu.sg"
    "www.sbc.edu.sg"
    "ttc.edu.sg"
    "www.etcasia.edu.sg"
    "www.bgst.edu.sg"
    "www.brmclittlelights.edu.sg"
    "almaarif.edu.sg"
    "mwti.edu.sg"
)

# 内置冷门香港学校官网 SNI 池 (均已实测支持 TLS 1.3 + HTTP/2，非 Cloudflare/Sucuri/CloudFront/Wix，IP 互不重复)
SNI_POOL_HK=(
    "st-johannes.edu.hk"
    "tpmk.edu.hk"
    "cyt.edu.hk"
    "ss.hoyu.edu.hk"
    "www.wcbss.edu.hk"
    "www.plkchc.edu.hk"
    "www.stgss.edu.hk"
    "lccs.edu.hk"
    "www.keiwan.edu.hk"
    "www.pohckwps.edu.hk"
    "www.aspcps.edu.hk"
    "www.skhtswlo.edu.hk"
    "www.tkocps.edu.hk"
    "www.stps.edu.hk"
)

SNI_POOL=("${SNI_POOL_JP[@]}" "${SNI_POOL_SG[@]}" "${SNI_POOL_HK[@]}")

# 检查是否为 Root 用户
if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}错误：${PLAIN}必须使用 root 用户运行此脚本！"
    exit 1
fi

# 安装基础依赖
install_dependencies() {
    echo -e "${YELLOW}正在检查并安装依赖...${PLAIN}"
    if [[ -f /etc/redhat-release ]]; then
        if command -v dnf >/dev/null 2>&1; then
            dnf install -y curl wget unzip tar ca-certificates || return 1
        else
            yum install -y curl wget unzip tar ca-certificates || return 1
        fi
    elif grep -qiE "debian|ubuntu" /etc/os-release 2>/dev/null || [[ -f /etc/debian_version ]]; then
        apt-get update -y && apt-get install -y curl wget unzip tar ca-certificates || return 1
    else
        echo -e "${RED}不支持的操作系统，请使用 CentOS、Debian 或 Ubuntu。${PLAIN}"
        return 1
    fi
}

# 下载并安装 Xray-core
install_xray_core() {
    echo -e "${YELLOW}正在检测系统架构并下载 Xray-core...${PLAIN}"
    local arch download_url
    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)
            download_url="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-64.zip"
            ;;
        aarch64|arm64)
            download_url="https://github.com/XTLS/Xray-core/releases/latest/download/Xray-linux-arm64-v8a.zip"
            ;;
        *)
            echo -e "${RED}不支持的系统架构: $arch${PLAIN}"
            return 1
            ;;
    esac

    local tmp_dir
    tmp_dir=$(mktemp -d)
    if ! wget -q --show-progress -O "${tmp_dir}/xray.zip" "$download_url" 2>/dev/null; then
        if ! wget -O "${tmp_dir}/xray.zip" "$download_url"; then
            echo -e "${RED}Xray-core 下载失败，请检查网络连接！${PLAIN}"
            rm -rf "$tmp_dir"
            return 1
        fi
    fi

    if ! unzip -oq "${tmp_dir}/xray.zip" -d "$tmp_dir"; then
        echo -e "${RED}解压 Xray-core 失败！${PLAIN}"
        rm -rf "$tmp_dir"
        return 1
    fi

    mkdir -p /usr/local/bin "$SHARE_DIR" "$CONFIG_DIR"
    mv -f "${tmp_dir}/xray" "$XRAY_BIN"
    [[ -f "${tmp_dir}/geoip.dat" ]] && mv -f "${tmp_dir}/geoip.dat" "${SHARE_DIR}/"
    [[ -f "${tmp_dir}/geosite.dat" ]] && mv -f "${tmp_dir}/geosite.dat" "${SHARE_DIR}/"
    chmod +x "$XRAY_BIN"
    rm -rf "$tmp_dir"
}

# 生成随机端口 (10000-65000)
get_random_port() {
    shuf -i 10000-65000 -n 1
}

# 检查 TCP 端口是否被占用
is_port_in_use() {
    local port="$1"
    if command -v ss >/dev/null 2>&1; then
        ss -H -tuln 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"
        return $?
    elif command -v netstat >/dev/null 2>&1; then
        netstat -tuln 2>/dev/null | grep -qE "[:.]${port}[[:space:]]"
        return $?
    fi
    return 1
}

# 选择端口 (443 优先，支持随机与自定义)
choose_port() {
    local port_443_status default_mode choice custom_port
    if is_port_in_use 443; then
        port_443_status="${RED}已被占用${PLAIN}"
        default_mode="2"
    else
        port_443_status="${GREEN}可用，推荐${PLAIN}"
        default_mode="1"
    fi

    echo -e "\n请选择监听端口:" >&2
    echo -e " 1. 443 端口 (${port_443_status})" >&2
    echo -e " 2. 随机高位端口 (10000-65000)" >&2
    echo -e " 3. 自定义端口 (1-65535)" >&2
    read -rp "请选择 [默认 ${default_mode}]: " choice
    choice="${choice:-$default_mode}"

    case "$choice" in
        1)
            if is_port_in_use 443; then
                echo -e "${YELLOW}警告：443 端口当前已被占用，已自动切换为随机端口。${PLAIN}" >&2
                get_random_port
            else
                echo "443"
            fi
            ;;
        2)
            get_random_port
            ;;
        3)
            while true; do
                read -rp "请输入自定义端口 [1-65535]: " custom_port
                if [[ "$custom_port" =~ ^[0-9]+$ ]] && (( custom_port >= 1 && custom_port <= 65535 )); then
                    if is_port_in_use "$custom_port"; then
                        echo -e "${RED}端口 $custom_port 已被占用，请更换其他端口！${PLAIN}" >&2
                    else
                        echo "$custom_port"
                        break
                    fi
                else
                    echo -e "${RED}无效端口，请输入 1-65535 之间的数字！${PLAIN}" >&2
                fi
            done
            ;;
        *)
            echo -e "${YELLOW}输入无效，使用默认选择。${PLAIN}" >&2
            if [[ "$default_mode" == "1" ]]; then
                echo "443"
            else
                get_random_port
            fi
            ;;
    esac
}

# 检测本机国家代码以推荐默认 SNI 地区 (JP -> 1, SG -> 2, HK -> 3, 其他/失败 -> 4)
detect_sni_region_default() {
    local cc=""
    if command -v curl >/dev/null 2>&1; then
        cc=$(curl -fsS --max-time 2 https://ipinfo.io/country 2>/dev/null | tr -d '[:space:]' | tr '[:lower:]' '[:upper:]')
    fi
    case "$cc" in
        JP) echo "1" ;;
        SG) echo "2" ;;
        HK) echo "3" ;;
        *)  echo "4" ;;
    esac
}

# 从指定域名池随机获取一个可用 SNI 域名
get_random_sni() {
    local -a pool=("$@")
    if (( ${#pool[@]} == 0 )); then
        pool=("${SNI_POOL[@]}")
    fi

    local -a candidates=()
    local candidate=""
    local fallback=""
    local checked=0

    if command -v shuf >/dev/null 2>&1; then
        mapfile -t candidates < <(shuf -e "${pool[@]}")
    else
        local -a pool_copy=("${pool[@]}")
        local idx
        while (( ${#pool_copy[@]} > 0 )); do
            idx=$((RANDOM % ${#pool_copy[@]}))
            candidates+=("${pool_copy[$idx]}")
            unset 'pool_copy[$idx]'
            pool_copy=("${pool_copy[@]}")
        done
    fi

    fallback="${candidates[0]}"

    if command -v curl >/dev/null 2>&1; then
        for candidate in "${candidates[@]}"; do
            if curl -fsSI --tlsv1.3 --http2 --max-time 3 "https://${candidate}/" >/dev/null 2>&1; then
                echo -e "${GREEN}已随机选取并验证伪装域名: ${candidate}${PLAIN}" >&2
                echo "$candidate"
                return 0
            fi
            ((checked++))
            if (( checked >= 3 )); then
                break
            fi
        done
    fi

    echo -e "${GREEN}已随机选取伪装域名: ${fallback}${PLAIN}" >&2
    echo "$fallback"
}

# 选择伪装 SNI 域名
choose_sni() {
    local default_choice choice custom_sni idx i tag default_label
    local jp_count=${#SNI_POOL_JP[@]}
    local jp_sg_count=$(( ${#SNI_POOL_JP[@]} + ${#SNI_POOL_SG[@]} ))
    default_choice=$(detect_sni_region_default)
    case "$default_choice" in
        1) default_label="日本随机" ;;
        2) default_label="新加坡随机" ;;
        3) default_label="香港随机" ;;
        *) default_label="日新港混合随机" ;;
    esac

    echo -e "\n请选择 REALITY 伪装目标域名 (SNI):" >&2
    echo -e " 1. 日本 (JP) 随机冷门域名 (${#SNI_POOL_JP[@]} 个已验证 TLS 1.3 + H2 学校官网)" >&2
    echo -e " 2. 新加坡 (SG) 随机冷门域名 (${#SNI_POOL_SG[@]} 个已验证 TLS 1.3 + H2 学校官网)" >&2
    echo -e " 3. 香港 (HK) 随机冷门域名 (${#SNI_POOL_HK[@]} 个已验证 TLS 1.3 + H2 学校官网)" >&2
    echo -e " 4. 日 / 新 / 港混合随机 (${#SNI_POOL[@]} 个)" >&2
    echo -e " 5. 从内置列表手动选择 (JP / SG / HK)" >&2
    echo -e " 6. 自定义域名" >&2
    read -rp "请选择 [默认 ${default_choice} - ${default_label}]: " choice
    choice="${choice:-$default_choice}"

    case "$choice" in
        1)
            get_random_sni "${SNI_POOL_JP[@]}"
            ;;
        2)
            get_random_sni "${SNI_POOL_SG[@]}"
            ;;
        3)
            get_random_sni "${SNI_POOL_HK[@]}"
            ;;
        4)
            get_random_sni "${SNI_POOL[@]}"
            ;;
        5)
            echo -e "\n内置冷门域名列表:" >&2
            for ((i = 0; i < ${#SNI_POOL[@]}; i++)); do
                if (( i < jp_count )); then
                    tag="JP"
                elif (( i < jp_sg_count )); then
                    tag="SG"
                else
                    tag="HK"
                fi
                printf " %2d. [%s] %s\n" $((i + 1)) "$tag" "${SNI_POOL[$i]}" >&2
            done
            read -rp "请输入编号 [1-${#SNI_POOL[@]}，直接回车则随机]: " idx
            if [[ "$idx" =~ ^[0-9]+$ ]] && (( idx >= 1 && idx <= ${#SNI_POOL[@]} )); then
                echo "${SNI_POOL[$((idx - 1))]}"
            else
                echo -e "${YELLOW}未选择有效编号，改为随机选取。${PLAIN}" >&2
                get_random_sni "${SNI_POOL[@]}"
            fi
            ;;
        6)
            while true; do
                read -rp "请输入支持 TLS 1.3 的域名 (无需 https://): " custom_sni
                custom_sni=$(echo "$custom_sni" | tr -d '[:space:]')
                if [[ "$custom_sni" =~ ^[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]; then
                    echo "$custom_sni"
                    break
                else
                    echo -e "${RED}域名格式无效，请重新输入！${PLAIN}" >&2
                fi
            done
            ;;
        *)
            echo -e "${YELLOW}输入无效，将随机选取伪装域名。${PLAIN}" >&2
            get_random_sni "${SNI_POOL[@]}"
            ;;
    esac
}

# 解析 SOCKS5 落地地址
parse_socks5_url() {
    local input="$1"
    input=$(echo "$input" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g; s|/+$||')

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
    else
        host_port="$rest"
    fi

    if [[ "$host_port" =~ ^\[([^\]]+)\]:([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    elif [[ "$host_port" =~ ^([^:]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        return 1
    fi

    if [[ -z "$host" ]] || (( port < 1 || port > 65535 )); then
        return 1
    fi
    if [[ "$user" =~ [\"\'\\[:space:]] ]] || [[ "$pass" =~ [\"\'\\[:space:]] ]] || [[ "$host" =~ [\"\'\\[:space:]] ]]; then
        return 1
    fi

    PARSED_SOCKS_URL="socks5://${rest}"
    PARSED_SOCKS_USER="$user"
    PARSED_SOCKS_PASS="$pass"
    PARSED_SOCKS_HOST="$host"
    PARSED_SOCKS_PORT="$port"
    return 0
}

# 生成 UUID
generate_uuid() {
    local uuid
    uuid=$("$XRAY_BIN" uuid 2>/dev/null | tr -d '[:space:]')
    if [[ -z "$uuid" && -r /proc/sys/kernel/random/uuid ]]; then
        uuid=$(cat /proc/sys/kernel/random/uuid)
    fi
    echo "$uuid"
}

# 生成 x25519 密钥对 (兼容新旧版本 Xray 输出格式)
generate_x25519_keys() {
    local raw_out priv_key pub_key
    raw_out=$("$XRAY_BIN" x25519 2>/dev/null)
    priv_key=$(echo "$raw_out" | awk -F: '/^[[:space:]]*Private[[:space:]]*[Kk]ey[^:]*:/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')
    pub_key=$(echo "$raw_out" | awk -F: '/^[[:space:]]*(Password|Public[[:space:]]*[Kk]ey)[^:]*:/ {gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2); print $2; exit}')

    if [[ -z "$priv_key" || -z "$pub_key" ]]; then
        return 1
    fi
    echo "${priv_key}|${pub_key}"
}

# 生成 ShortId (16位十六进制)
generate_short_id() {
    od -An -N8 -tx1 /dev/urandom | tr -d ' \n'
}

# 写入配置文件与元数据
write_config() {
    local port="$1"
    local uuid="$2"
    local sni="$3"
    local priv_key="$4"
    local pub_key="$5"
    local short_id="$6"
    local socks_url="${7:-}"
    local socks_user="${8:-}"
    local socks_pass="${9:-}"
    local socks_host="${10:-}"
    local socks_port="${11:-}"

    mkdir -p "$CONFIG_DIR"

    local outbounds_json
    if [[ -n "$socks_host" && -n "$socks_port" ]]; then
        local users_json=""
        if [[ -n "$socks_user" ]]; then
            users_json=$(cat <<EOF
,
              "users": [
                {
                  "user": "$socks_user",
                  "pass": "$socks_pass"
                }
              ]
EOF
)
        fi
        outbounds_json=$(cat <<EOF
  "outbounds": [
    {
      "tag": "socks-out",
      "protocol": "socks",
      "settings": {
        "servers": [
          {
            "address": "$socks_host",
            "port": $socks_port$users_json
          }
        ]
      }
    },
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {}
    }
  ]
EOF
)
    else
        outbounds_json=$(cat <<EOF
  "outbounds": [
    {
      "tag": "direct",
      "protocol": "freedom",
      "settings": {}
    }
  ]
EOF
)
    fi

    cat > "$CONFIG_FILE" <<EOF
{
  "log": {
    "loglevel": "warning"
  },
  "inbounds": [
    {
      "tag": "vless-reality",
      "port": $port,
      "protocol": "vless",
      "settings": {
        "clients": [
          {
            "id": "$uuid",
            "flow": "xtls-rprx-vision"
          }
        ],
        "decryption": "none"
      },
      "streamSettings": {
        "network": "tcp",
        "security": "reality",
        "realitySettings": {
          "show": false,
          "dest": "${sni}:443",
          "xver": 0,
          "serverNames": [
            "$sni"
          ],
          "privateKey": "$priv_key",
          "shortIds": [
            "$short_id"
          ]
        }
      },
      "sniffing": {
        "enabled": true,
        "destOverride": [
          "http",
          "tls",
          "quic"
        ],
        "routeOnly": true
      }
    }
  ],
$outbounds_json
}
EOF

    cat > "$META_FILE" <<EOF
PORT="$port"
UUID="$uuid"
SNI="$sni"
PRIVATE_KEY="$priv_key"
PUBLIC_KEY="$pub_key"
SHORT_ID="$short_id"
SOCKS_URL="$socks_url"
SOCKS_USER="$socks_user"
SOCKS_PASS="$socks_pass"
SOCKS_HOST="$socks_host"
SOCKS_PORT="$socks_port"
EOF
    chmod 600 "$CONFIG_FILE" "$META_FILE"
}

# 配置 Systemd 服务
setup_systemd() {
    cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Xray REALITY Service
Documentation=https://github.com/xtls
After=network.target nss-lookup.target

[Service]
User=root
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_BIND_SERVICE
NoNewPrivileges=true
ExecStart=${XRAY_BIN} run -config ${CONFIG_FILE}
Restart=on-failure
RestartPreventExitStatus=23

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
}

# 重启服务并校验
restart_service() {
    systemctl restart "$SERVICE_NAME"
    sleep 1
    if systemctl is-active --quiet "$SERVICE_NAME"; then
        return 0
    else
        echo -e "${RED}服务启动失败！请运行以下命令查看日志：${PLAIN}"
        echo -e "  journalctl -u ${SERVICE_NAME} --no-pager -n 30"
        return 1
    fi
}

# 放行防火墙 TCP 端口
open_firewall_port() {
    local port="$1"
    echo -e "${YELLOW}正在放行防火墙 TCP 端口 ($port)...${PLAIN}"

    if command -v ufw >/dev/null 2>&1; then
        ufw allow "$port/tcp" >/dev/null 2>&1
        if ufw status 2>/dev/null | grep -qi "Status: active"; then
            ufw reload >/dev/null 2>&1
        fi
    fi

    if command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld; then
        firewall-cmd --zone=public --add-port="$port/tcp" --permanent >/dev/null 2>&1
        firewall-cmd --reload >/dev/null 2>&1
    fi

    if command -v iptables >/dev/null 2>&1; then
        iptables -C INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null || \
            iptables -I INPUT -p tcp --dport "$port" -j ACCEPT 2>/dev/null
    fi
}

# 创建快捷指令 (vless)
create_shortcut() {
    if [[ -f "$0" && "$0" != /dev/fd/* && "$0" != /proc/self/fd/* ]]; then
        cp -f "$0" "$SHORTCUT_BIN" && chmod +x "$SHORTCUT_BIN"
        rm -f "$LEGACY_SHORTCUT_BIN"
        echo -e "${GREEN}快捷指令已创建，输入 vless 即可随时调出管理菜单。${PLAIN}"
    elif curl -fsSL --max-time 15 "$SCRIPT_URL" -o "$SHORTCUT_BIN" 2>/dev/null; then
        chmod +x "$SHORTCUT_BIN"
        rm -f "$LEGACY_SHORTCUT_BIN"
        echo -e "${GREEN}快捷指令已创建，输入 vless 即可随时调出管理菜单。${PLAIN}"
    fi
}

# 获取公网 IPv4
get_ip() {
    local ip
    ip=$(curl -s4 --max-time 5 ipv4.icanhazip.com | tr -d '[:space:]')
    if [[ -z "$ip" ]]; then
        ip=$(curl -s4 --max-time 5 ifconfig.me | tr -d '[:space:]')
    fi
    echo "$ip"
}

# 安装 VLESS + REALITY
install_reality() {
    install_dependencies || {
        echo -e "${RED}依赖安装失败，请检查软件源或网络连接！${PLAIN}"
        return 1
    }

    install_xray_core || return 1

    local port sni uuid key_pair priv_key pub_key short_id
    port=$(choose_port)
    sni=$(choose_sni)
    uuid=$(generate_uuid)
    key_pair=$(generate_x25519_keys)

    if [[ -z "$uuid" || -z "$key_pair" ]]; then
        echo -e "${RED}生成 UUID 或 x25519 密钥对失败！${PLAIN}"
        return 1
    fi

    priv_key="${key_pair%%|*}"
    pub_key="${key_pair#*|}"
    short_id=$(generate_short_id)

    write_config "$port" "$uuid" "$sni" "$priv_key" "$pub_key" "$short_id"
    setup_systemd
    open_firewall_port "$port"

    if ! restart_service; then
        return 1
    fi

    create_shortcut
    echo -e "${GREEN}VLESS + Vision + REALITY 部署成功！${PLAIN}"
    show_config
}

# 加载元数据 (兼容未配置落地字段的旧版 meta.env)
load_meta() {
    if [[ ! -f "$META_FILE" || ! -f "$CONFIG_FILE" ]]; then
        echo -e "${RED}未检测到配置文件，请先安装！${PLAIN}"
        return 1
    fi
    SOCKS_URL=""
    SOCKS_USER=""
    SOCKS_PASS=""
    SOCKS_HOST=""
    SOCKS_PORT=""
    # shellcheck disable=SC1090
    source "$META_FILE"
}

# 显示配置与分享链接
show_config() {
    load_meta || return 1

    local ip display_ip status_text landing_text vless_link
    ip=$(get_ip)
    display_ip="${ip:-<服务器IP>}"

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

    vless_link="vless://${UUID}@${display_ip}:${PORT}?encryption=none&flow=xtls-rprx-vision&security=reality&sni=${SNI}&fp=chrome&pbk=${PUBLIC_KEY}&sid=${SHORT_ID}&type=tcp&headerType=none#VLESS-REALITY"

    echo -e "\n================================================"
    echo -e "        VLESS + Vision + REALITY 配置信息"
    echo -e "================================================"
    echo -e "运行状态  : ${status_text}"
    echo -e "服务器 IP : ${GREEN}${display_ip}${PLAIN}"
    echo -e "端口      : ${GREEN}${PORT}${PLAIN} (TCP)"
    echo -e "UUID      : ${GREEN}${UUID}${PLAIN}"
    echo -e "流控 Flow : ${GREEN}xtls-rprx-vision${PLAIN}"
    echo -e "伪装域名  : ${GREEN}${SNI}${PLAIN}"
    echo -e "Fingerprint: ${GREEN}chrome${PLAIN}"
    echo -e "PublicKey : ${GREEN}${PUBLIC_KEY}${PLAIN}"
    echo -e "ShortId   : ${GREEN}${SHORT_ID}${PLAIN}"
    echo -e "落地出站  : ${landing_text}"
    echo -e "================================================"
    echo -e "分享链接 (导入 v2rayN / Shadowrocket / Clash 等):"
    echo -e "${YELLOW}${vless_link}${PLAIN}"
    echo -e "================================================\n"
}

# 修改端口
change_port() {
    load_meta || return 1
    local new_port
    new_port=$(choose_port)
    write_config "$new_port" "$UUID" "$SNI" "$PRIVATE_KEY" "$PUBLIC_KEY" "$SHORT_ID" \
        "$SOCKS_URL" "$SOCKS_USER" "$SOCKS_PASS" "$SOCKS_HOST" "$SOCKS_PORT"
    open_firewall_port "$new_port"

    if restart_service; then
        echo -e "${GREEN}端口已修改为: $new_port${PLAIN}"
        show_config
    fi
}

# 修改伪装 SNI
change_sni() {
    load_meta || return 1
    local new_sni
    new_sni=$(choose_sni)
    write_config "$PORT" "$UUID" "$new_sni" "$PRIVATE_KEY" "$PUBLIC_KEY" "$SHORT_ID" \
        "$SOCKS_URL" "$SOCKS_USER" "$SOCKS_PASS" "$SOCKS_HOST" "$SOCKS_PORT"

    if restart_service; then
        echo -e "${GREEN}伪装域名已修改为: $new_sni${PLAIN}"
        show_config
    fi
}

# 重置 UUID / 密钥 / ShortId
reset_credentials() {
    load_meta || return 1
    local new_uuid key_pair new_priv new_pub new_sid
    new_uuid=$(generate_uuid)
    key_pair=$(generate_x25519_keys)
    if [[ -z "$new_uuid" || -z "$key_pair" ]]; then
        echo -e "${RED}重置密钥失败！${PLAIN}"
        return 1
    fi
    new_priv="${key_pair%%|*}"
    new_pub="${key_pair#*|}"
    new_sid=$(generate_short_id)

    write_config "$PORT" "$new_uuid" "$SNI" "$new_priv" "$new_pub" "$new_sid" \
        "$SOCKS_URL" "$SOCKS_USER" "$SOCKS_PASS" "$SOCKS_HOST" "$SOCKS_PORT"
    if restart_service; then
        echo -e "${GREEN}UUID 与 REALITY 密钥已重置！${PLAIN}"
        show_config
    fi
}

# 设置或清除落地 IP (SOCKS5)
manage_landing_ip() {
    load_meta || return 1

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

    if [[ "$input" == "clear" || "$input" == "0" ]]; then
        write_config "$PORT" "$UUID" "$SNI" "$PRIVATE_KEY" "$PUBLIC_KEY" "$SHORT_ID"
        if restart_service; then
            echo -e "${GREEN}已清除落地 IP，恢复默认直连并重启 VLESS REALITY！${PLAIN}"
            show_config
        fi
        return 0
    fi

    if ! parse_socks5_url "$input"; then
        echo -e "${RED}格式无效！请按 socks5://用户名:密码@IP:端口 或 socks5://IP:端口 格式输入。${PLAIN}"
        return 1
    fi

    write_config "$PORT" "$UUID" "$SNI" "$PRIVATE_KEY" "$PUBLIC_KEY" "$SHORT_ID" \
        "$PARSED_SOCKS_URL" "$PARSED_SOCKS_USER" "$PARSED_SOCKS_PASS" "$PARSED_SOCKS_HOST" "$PARSED_SOCKS_PORT"

    if restart_service; then
        echo -e "${GREEN}落地 IP 已设置为 ${PARSED_SOCKS_URL} 并自动重启 VLESS REALITY！${PLAIN}"
        show_config
    fi
}

# 卸载 (保留 xray 二进制以免影响其他如 xray.service 服务)
uninstall_reality() {
    echo -e "${YELLOW}正在卸载 Xray REALITY 服务...${PLAIN}"
    systemctl stop "$SERVICE_NAME" 2>/dev/null
    systemctl disable "$SERVICE_NAME" 2>/dev/null
    rm -f "$SERVICE_FILE" "$SHORTCUT_BIN" "$LEGACY_SHORTCUT_BIN"
    rm -rf "$CONFIG_DIR"
    systemctl daemon-reload

    if [[ ! -f /etc/systemd/system/xray.service ]]; then
        read -rp "未检测到其他 Xray 服务，是否一并删除 ${XRAY_BIN}？[y/N]: " del_bin
        if [[ "$del_bin" =~ ^[Yy]$ ]]; then
            rm -f "$XRAY_BIN"
            rm -rf "$SHARE_DIR"
        fi
    fi

    echo -e "${GREEN}卸载完成！${PLAIN}"
}

# 状态摘要
get_status_banner() {
    if [[ ! -f "$CONFIG_FILE" ]]; then
        echo -e "${YELLOW}未安装${PLAIN}"
    elif systemctl is-active --quiet "$SERVICE_NAME"; then
        echo -e "${GREEN}已安装 (运行中)${PLAIN}"
    else
        echo -e "${RED}已安装 (未运行)${PLAIN}"
    fi
}

# 读取当前落地状态用于菜单展示
get_landing_banner() {
    if [[ -f "$META_FILE" ]]; then
        local SOCKS_URL=""
        # shellcheck disable=SC1090
        source "$META_FILE"
        if [[ -n "$SOCKS_URL" ]]; then
            echo -e "${GREEN}${SOCKS_URL}${PLAIN}"
            return
        fi
    fi
    echo -e "${YELLOW}直连${PLAIN}"
}

# 主菜单
menu() {
    while true; do
        clear
        echo -e "#############################################"
        echo -e "#   Xray VLESS + Vision + REALITY 管理脚本  #"
        echo -e "#############################################"
        echo -e " 当前状态: $(get_status_banner)"
        echo -e " 落地出站: $(get_landing_banner)"
        echo -e "---------------------------------------------"
        echo -e " 1. 安装 / 重装 REALITY"
        echo -e " 2. 查看当前配置 / 分享链接"
        echo -e " 3. 修改端口 (支持 443 / 随机 / 自定义)"
        echo -e " 4. 修改伪装域名 (SNI)"
        echo -e " 5. 重置 UUID 与 REALITY 密钥"
        echo -e " 6. 设置 / 清除落地 IP (SOCKS5)"
        echo -e " 7. 重启服务"
        echo -e " 8. 卸载 REALITY"
        echo -e " 0. 退出"
        echo -e "#############################################"
        echo -e " 提示: 输入 ${GREEN}vless${PLAIN} 可随时调出此菜单"
        echo -e "#############################################"

        read -rp "请选择 [0-8]: " choice
        case "$choice" in
            1) install_reality ;;
            2) show_config ;;
            3) change_port ;;
            4) change_sni ;;
            5) reset_credentials ;;
            6) manage_landing_ip ;;
            7)
                if [[ ! -f "$CONFIG_FILE" ]]; then
                    echo -e "${RED}尚未安装 REALITY 服务！${PLAIN}"
                elif restart_service; then
                    echo -e "${GREEN}服务已重启。${PLAIN}"
                fi
                ;;
            8)
                uninstall_reality
                exit 0
                ;;
            0) exit 0 ;;
            *) echo -e "${RED}无效输入，请输入 0-8。${PLAIN}" ;;
        esac

        read -rp "按回车键返回主菜单..." _
    done
}

menu
