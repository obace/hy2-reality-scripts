#!/bin/bash

# ==========================================
# tsubasa (UDP 抗丢包隧道 / VPN) 一键管理脚本
#   - 协议: tsubasa Wire Protocol v2 (FEC + 多路径 + QUIC 伪装 + TCP Streams)
#   - 首次执行: 无交互自动部署 (默认伪装 www.naver.com:443，开启 UDP 15000-15999 端口跳跃)，直接输出 tsubasa:// 链接
#   - 快捷指令: 安装后输入 tsubasa 即可呼出管理菜单
#   - 特性: SHA256 校验 / 自动配置 iptables NAT 端口跳跃 / 自动放行 UDP 防火墙
# ==========================================

SCRIPT_URL="https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/tsubasa.sh"

# 颜色定义
RED="\033[31m"
GREEN="\033[32m"
YELLOW="\033[33m"
PLAIN="\033[0m"

# 路径与服务定义
BIN_DIR="/usr/local/bin"
TSUBASA_BIN="${BIN_DIR}/tsubasa-tun"
HOP_SCRIPT="${BIN_DIR}/tsubasa-hop.sh"
SHORTCUT_BIN="${BIN_DIR}/tsubasa"
CONFIG_DIR="/etc/tsubasa"
EXIT_TOML="${CONFIG_DIR}/exit.toml"
ENV_FILE="${CONFIG_DIR}/tun.env"
META_FILE="${CONFIG_DIR}/meta.env"
SERVICE_NAME="tsubasa-tun"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"

DEFAULT_LISTEN_PORT=15300
DEFAULT_HOP_START=15000
DEFAULT_HOP_END=15999
DEFAULT_LOOK_SITE="www.naver.com:443"
FALLBACK_TAG="v310.34"

if [[ $EUID -ne 0 ]]; then
    echo -e "${RED}错误：${PLAIN}必须使用 root 用户运行此脚本！"
    exit 1
fi

is_valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

is_valid_ipv4() {
    local ip="$1"
    [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    local o1="${BASH_REMATCH[1]}" o2="${BASH_REMATCH[2]}" o3="${BASH_REMATCH[3]}" o4="${BASH_REMATCH[4]}"
    (( 10#$o1 <= 255 && 10#$o2 <= 255 && 10#$o3 <= 255 && 10#$o4 <= 255 ))
}

is_valid_ipv6() {
    local ip="$1"
    [[ "$ip" == *:* && "$ip" =~ ^[0-9A-Fa-f:]+$ && "$ip" != *:::* ]]
}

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
    command -v openssl >/dev/null 2>&1 || missing+=(openssl)
    command -v iptables >/dev/null 2>&1 || missing+=(iptables)
    command -v sha256sum >/dev/null 2>&1 || missing+=(coreutils)
    if [[ ! -f /etc/ssl/certs/ca-certificates.crt && ! -f /etc/pki/tls/certs/ca-bundle.crt ]]; then
        missing+=(ca-certificates)
    fi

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

    echo -e "${YELLOW}正在安装缺失依赖 (${missing[*]})...${PLAIN}"
    if (( is_rhel == 1 )); then
        if command -v dnf >/dev/null 2>&1; then
            dnf install -y -q "${missing[@]}"
        else
            yum install -y -q "${missing[@]}"
        fi
    elif command -v apt-get >/dev/null 2>&1; then
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq "${missing[@]}"
    else
        echo -e "${RED}错误：不支持的包管理器，请手动安装: ${missing[*]}${PLAIN}"
        return 1
    fi
}

get_arch() {
    case "$(uname -m)" in
        x86_64|amd64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        *) return 1 ;;
    esac
}

get_ipv4() {
    local ip=""
    ip=$(curl -fs4 --max-time 5 https://api.ipify.org 2>/dev/null | tr -d '[:space:]')
    if ! is_valid_ipv4 "$ip"; then
        ip=$(curl -fs4 --max-time 5 https://ipv4.icanhazip.com 2>/dev/null | tr -d '[:space:]')
    fi
    if ! is_valid_ipv4 "$ip"; then
        ip=$(curl -fs4 --max-time 5 https://ifconfig.me 2>/dev/null | tr -d '[:space:]')
    fi
    if is_valid_ipv4 "$ip"; then
        echo "$ip"
    fi
}

get_ipv6() {
    local ip=""
    ip=$(curl -fs6 --max-time 4 https://api64.ipify.org 2>/dev/null | tr -d '[:space:]')
    if ! is_valid_ipv6 "$ip"; then
        ip=$(curl -fs6 --max-time 4 https://ipv6.icanhazip.com 2>/dev/null | tr -d '[:space:]')
    fi
    if is_valid_ipv6 "$ip"; then
        echo "$ip"
    fi
}

detect_firewall_backend() {
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
        echo "ufw"
    elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
        echo "firewalld"
    elif command -v iptables >/dev/null 2>&1; then
        echo "iptables"
    else
        echo "none"
    fi
}

open_firewall_udp() {
    local listen_port="$1" hop_start="$2" hop_end="$3"
    local fw
    fw=$(detect_firewall_backend)
    case "$fw" in
        ufw)
            ufw allow "${listen_port}/udp" >/dev/null 2>&1 || true
            ufw allow "${hop_start}:${hop_end}/udp" >/dev/null 2>&1 || true
            ;;
        firewalld)
            firewall-cmd --permanent --add-port="${listen_port}/udp" >/dev/null 2>&1 || true
            firewall-cmd --permanent --add-port="${hop_start}-${hop_end}/udp" >/dev/null 2>&1 || true
            firewall-cmd --reload >/dev/null 2>&1 || true
            ;;
        iptables)
            iptables -C INPUT -p udp --dport "${listen_port}" -j ACCEPT 2>/dev/null || \
                iptables -I INPUT -p udp --dport "${listen_port}" -j ACCEPT 2>/dev/null || true
            iptables -C INPUT -p udp --dport "${hop_start}:${hop_end}" -j ACCEPT 2>/dev/null || \
                iptables -I INPUT -p udp --dport "${hop_start}:${hop_end}" -j ACCEPT 2>/dev/null || true
            if command -v ip6tables >/dev/null 2>&1; then
                ip6tables -C INPUT -p udp --dport "${listen_port}" -j ACCEPT 2>/dev/null || \
                    ip6tables -I INPUT -p udp --dport "${listen_port}" -j ACCEPT 2>/dev/null || true
                ip6tables -C INPUT -p udp --dport "${hop_start}:${hop_end}" -j ACCEPT 2>/dev/null || \
                    ip6tables -I INPUT -p udp --dport "${hop_start}:${hop_end}" -j ACCEPT 2>/dev/null || true
            fi
            ;;
    esac
}

close_firewall_udp() {
    local listen_port="$1" hop_start="$2" hop_end="$3"
    local fw
    fw=$(detect_firewall_backend)
    case "$fw" in
        ufw)
            ufw delete allow "${listen_port}/udp" >/dev/null 2>&1 || true
            ufw delete allow "${hop_start}:${hop_end}/udp" >/dev/null 2>&1 || true
            ;;
        firewalld)
            firewall-cmd --permanent --remove-port="${listen_port}/udp" >/dev/null 2>&1 || true
            firewall-cmd --permanent --remove-port="${hop_start}-${hop_end}/udp" >/dev/null 2>&1 || true
            firewall-cmd --reload >/dev/null 2>&1 || true
            ;;
        iptables)
            while iptables -C INPUT -p udp --dport "${listen_port}" -j ACCEPT 2>/dev/null; do
                iptables -D INPUT -p udp --dport "${listen_port}" -j ACCEPT 2>/dev/null || break
            done
            while iptables -C INPUT -p udp --dport "${hop_start}:${hop_end}" -j ACCEPT 2>/dev/null; do
                iptables -D INPUT -p udp --dport "${hop_start}:${hop_end}" -j ACCEPT 2>/dev/null || break
            done
            if command -v ip6tables >/dev/null 2>&1; then
                while ip6tables -C INPUT -p udp --dport "${listen_port}" -j ACCEPT 2>/dev/null; do
                    ip6tables -D INPUT -p udp --dport "${listen_port}" -j ACCEPT 2>/dev/null || break
                done
                while ip6tables -C INPUT -p udp --dport "${hop_start}:${hop_end}" -j ACCEPT 2>/dev/null; do
                    ip6tables -D INPUT -p udp --dport "${hop_start}:${hop_end}" -j ACCEPT 2>/dev/null || break
                done
            fi
            ;;
    esac
}

install_tsubasa_binaries() {
    local arch
    arch=$(get_arch) || {
        echo -e "${RED}错误：不支持的 CPU 架构 ($(uname -m))！${PLAIN}"
        return 1
    }

    local tag="" ver=""
    tag=$(curl -fsSL --max-time 10 https://api.github.com/repos/AFK-in-RL/tsubasa/releases/latest 2>/dev/null \
        | grep -m1 '"tag_name"' | sed -E 's/.*"([^"]+)".*/\1/' || true)
    tag="${tag:-$FALLBACK_TAG}"
    ver="${tag#v}"

    local tmp_dir
    tmp_dir=$(mktemp -d) || return 1

    local pkg_name="tsubasa-${ver}-linux-${arch}.tar.gz"
    local url="https://github.com/AFK-in-RL/tsubasa/releases/download/${tag}/${pkg_name}"
    local sums_url="https://github.com/AFK-in-RL/tsubasa/releases/download/${tag}/SHA256SUMS-${ver}"

    echo -e "${YELLOW}正在下载 tsubasa ${tag} (linux-${arch})...${PLAIN}"
    if ! curl -fsSL --max-time 60 -o "${tmp_dir}/${pkg_name}" "$url"; then
        rm -rf "$tmp_dir"
        echo -e "${RED}错误：下载 tsubasa 失败 (${url})${PLAIN}"
        return 1
    fi

    if curl -fsSL --max-time 15 -o "${tmp_dir}/SHA256SUMS" "$sums_url" 2>/dev/null; then
        local expected actual
        expected=$(grep -E "[[:space:]]${pkg_name}$" "${tmp_dir}/SHA256SUMS" | awk '{print $1}' | head -n 1)
        if [[ -n "$expected" ]]; then
            actual=$(sha256sum "${tmp_dir}/${pkg_name}" | awk '{print $1}')
            if [[ "$expected" != "$actual" ]]; then
                rm -rf "$tmp_dir"
                echo -e "${RED}错误：SHA256 校验失败！期望 ${expected}，实际 ${actual}${PLAIN}"
                return 1
            fi
            echo -e "${GREEN}SHA256 校验通过。${PLAIN}"
        fi
    fi

    if ! tar -xzf "${tmp_dir}/${pkg_name}" -C "$tmp_dir"; then
        rm -rf "$tmp_dir"
        echo -e "${RED}错误：解压失败！${PLAIN}"
        return 1
    fi

    local src_dir="${tmp_dir}/tsubasa-${ver}-linux-${arch}"
    install -m 0755 "${src_dir}/tsubasa-tun" "${src_dir}/tsubasa-client" "${src_dir}/tsubasa-server" "${src_dir}/tsubasa-middle" "${BIN_DIR}/"
    mkdir -p "$CONFIG_DIR"
    cp -f "${src_dir}/deploy/systemd/tsubasa-tun.service" "$SERVICE_FILE"
    sed -i "/^ExecStart=/i ExecStartPre=${HOP_SCRIPT} start" "$SERVICE_FILE"
    sed -i "/^ExecStart=/a ExecStopPost=${HOP_SCRIPT} stop" "$SERVICE_FILE"

    rm -rf "$tmp_dir"
    return 0
}

write_hop_script() {
    local listen_port="$1" hop_start="$2" hop_end="$3"
    cat > "$HOP_SCRIPT" <<EOF
#!/usr/bin/env bash
set -euo pipefail
ACTION="\${1:-start}"
HOP_RANGE="${hop_start}:${hop_end}"
LISTEN_PORT="${listen_port}"

delete_rule() {
    while iptables -t nat -C PREROUTING -p udp --dport "\${HOP_RANGE}" -j REDIRECT --to-ports "\${LISTEN_PORT}" 2>/dev/null; do
        iptables -t nat -D PREROUTING -p udp --dport "\${HOP_RANGE}" -j REDIRECT --to-ports "\${LISTEN_PORT}"
    done
    if command -v ip6tables >/dev/null 2>&1; then
        while ip6tables -t nat -C PREROUTING -p udp --dport "\${HOP_RANGE}" -j REDIRECT --to-ports "\${LISTEN_PORT}" 2>/dev/null; do
            ip6tables -t nat -D PREROUTING -p udp --dport "\${HOP_RANGE}" -j REDIRECT --to-ports "\${LISTEN_PORT}" 2>/dev/null || break
        done
    fi
}

case "\${ACTION}" in
    start)
        delete_rule
        iptables -t nat -A PREROUTING -p udp --dport "\${HOP_RANGE}" -j REDIRECT --to-ports "\${LISTEN_PORT}"
        if command -v ip6tables >/dev/null 2>&1; then
            ip6tables -t nat -A PREROUTING -p udp --dport "\${HOP_RANGE}" -j REDIRECT --to-ports "\${LISTEN_PORT}" 2>/dev/null || true
        fi
        ;;
    stop)
        delete_rule
        ;;
esac
EOF
    chmod 0755 "$HOP_SCRIPT"
}

write_configs() {
    local pass="$1" listen_port="$2" hop_start="$3" hop_end="$4" look_site="$5"
    mkdir -p "$CONFIG_DIR"

    cat > "$ENV_FILE" <<EOF
TSUBASA_PASSWORD=${pass}
TSUBASA_FLAGS=-config ${EXIT_TOML}
EOF
    chmod 600 "$ENV_FILE"

    cat > "$EXIT_TOML" <<EOF
mode      = "server"
listen    = ":${listen_port}"
tun-addr  = "10.9.0.1/24"
gateway   = true
streams   = true
fec       = true
look      = "quic"
look-site = "${look_site}"
EOF
    chmod 600 "$EXIT_TOML"

    cat > "$META_FILE" <<EOF
LISTEN_PORT=${listen_port}
HOP_START=${hop_start}
HOP_END=${hop_end}
LOOK_SITE=${look_site}
EOF
    chmod 600 "$META_FILE"
}

load_meta() {
    LISTEN_PORT="$DEFAULT_LISTEN_PORT"
    HOP_START="$DEFAULT_HOP_START"
    HOP_END="$DEFAULT_HOP_END"
    LOOK_SITE="$DEFAULT_LOOK_SITE"
    if [[ -f "$META_FILE" ]]; then
        # shellcheck disable=SC1090
        source "$META_FILE"
    fi
    PASSWORD=""
    if [[ -f "$ENV_FILE" ]]; then
        PASSWORD=$(grep '^TSUBASA_PASSWORD=' "$ENV_FILE" | cut -d= -f2-)
    fi
}

create_shortcut() {
    if [[ -f "$0" && "$0" != "bash" && "$0" != "-bash" ]]; then
        local self_real="" target_real=""
        self_real=$(readlink -f "$0" 2>/dev/null || echo "$0")
        target_real=$(readlink -f "$SHORTCUT_BIN" 2>/dev/null || echo "$SHORTCUT_BIN")
        if [[ "$self_real" == "$target_real" ]]; then
            return 0
        fi
        if cp -f "$0" "$SHORTCUT_BIN" && chmod +x "$SHORTCUT_BIN"; then
            echo -e "${GREEN}快捷指令创建成功！以后输入 tsubasa 即可管理。${PLAIN}"
            return 0
        fi
    fi

    local tmp_file
    tmp_file=$(mktemp) || return 1
    if curl -fsSL --max-time 15 "$SCRIPT_URL" -o "$tmp_file" && [[ -s "$tmp_file" ]]; then
        chmod +x "$tmp_file"
        mv -f "$tmp_file" "$SHORTCUT_BIN"
        echo -e "${GREEN}快捷指令创建成功！以后输入 tsubasa 即可管理。${PLAIN}"
        return 0
    fi
    rm -f "$tmp_file"
    echo -e "${YELLOW}警告：快捷指令创建失败，不影响当前服务使用。${PLAIN}"
    return 1
}

restart_service() {
    systemctl daemon-reload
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

show_link() {
    load_meta
    if [[ ! -f "$EXIT_TOML" || -z "$PASSWORD" ]]; then
        echo -e "${RED}尚未安装 tsubasa 或配置文件损坏！${PLAIN}"
        return 1
    fi

    local ip4 ip6
    ip4=$(get_ipv4)
    ip6=$(get_ipv6)

    echo ""
    echo -e "${GREEN}============================================================${PLAIN}"
    echo -e " ${GREEN}tsubasa 部署信息${PLAIN}"
    echo -e "${GREEN}============================================================${PLAIN}"
    echo -e " 公网 IPv4  : ${GREEN}${ip4:-未检测到}${PLAIN}"
    echo -e " 公网 IPv6  : ${GREEN}${ip6:-未检测到}${PLAIN}"
    echo -e " 监听端口   : ${GREEN}${LISTEN_PORT}${PLAIN} (UDP)"
    echo -e " 端口跳跃   : ${GREEN}UDP ${HOP_START}-${HOP_END} -> ${LISTEN_PORT}${PLAIN}"
    echo -e " QUIC 伪装  : ${GREEN}${LOOK_SITE}${PLAIN}"
    echo -e " 节点密码   : ${GREEN}${PASSWORD}${PLAIN}"
    echo -e "------------------------------------------------------------"
    if [[ -n "$ip4" ]]; then
        local link4
        link4=$(TSUBASA_PASSWORD="$PASSWORD" "$TSUBASA_BIN" -config "$EXIT_TOML" -link "$ip4" 2>/dev/null)
        echo -e " ${YELLOW}IPv4 tsubasa:// 链接:${PLAIN}"
        echo -e " ${GREEN}${link4}${PLAIN}"
    fi
    if [[ -n "$ip6" ]]; then
        local link6
        link6=$(TSUBASA_PASSWORD="$PASSWORD" "$TSUBASA_BIN" -config "$EXIT_TOML" -link "$ip6" 2>/dev/null)
        echo -e " ${YELLOW}IPv6 tsubasa:// 链接:${PLAIN}"
        echo -e " ${GREEN}${link6}${PLAIN}"
    fi
    if [[ -z "$ip4" && -z "$ip6" ]]; then
        local link_fallback
        link_fallback=$(TSUBASA_PASSWORD="$PASSWORD" "$TSUBASA_BIN" -config "$EXIT_TOML" -link "<你的VPS公网IP>" 2>/dev/null)
        echo -e " ${YELLOW}tsubasa:// 链接:${PLAIN}"
        echo -e " ${GREEN}${link_fallback}${PLAIN}"
    fi
    echo -e "------------------------------------------------------------"
    echo -e " ${YELLOW}提示：请确保云厂商安全组已放行入站 UDP ${HOP_START}-${HOP_END}！${PLAIN}"
    echo -e " ${YELLOW}快捷管理命令：tsubasa${PLAIN}"
    echo -e "${GREEN}============================================================${PLAIN}"
}

install_tsubasa() {
    local old_listen="" old_hop_s="" old_hop_e=""
    if [[ -f "$EXIT_TOML" ]]; then
        local confirm
        read -rp "检测到已安装 tsubasa，重装将生成新密码并覆盖现有配置，是否继续？[y/N]: " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo -e "${YELLOW}已取消重新安装。${PLAIN}"
            return 0
        fi
        load_meta
        old_listen="$LISTEN_PORT"
        old_hop_s="$HOP_START"
        old_hop_e="$HOP_END"
    fi

    install_dependencies || return 1
    systemctl stop "$SERVICE_NAME" 2>/dev/null || true

    local pass listen_port="$DEFAULT_LISTEN_PORT" hop_start="$DEFAULT_HOP_START" hop_end="$DEFAULT_HOP_END"
    local look_site="${LOOK_SITE:-$DEFAULT_LOOK_SITE}"
    pass=$(openssl rand -hex 16)

    write_hop_script "$listen_port" "$hop_start" "$hop_end"
    install_tsubasa_binaries || return 1
    write_configs "$pass" "$listen_port" "$hop_start" "$hop_end" "$look_site"

    if [[ -n "$old_listen" ]]; then
        close_firewall_udp "$old_listen" "$old_hop_s" "$old_hop_e"
    fi
    open_firewall_udp "$listen_port" "$hop_start" "$hop_end"

    systemctl daemon-reload
    systemctl enable "$SERVICE_NAME" >/dev/null 2>&1
    restart_service || return 1

    create_shortcut
    show_link
}

change_look_site() {
    load_meta
    echo -e "当前伪装站点: ${GREEN}${LOOK_SITE}${PLAIN}"
    read -rp "请输入新的伪装站点 (格式 host:port，如 www.cloudflare.com:443): " new_site
    [[ -z "$new_site" ]] && { echo -e "${YELLOW}未修改。${PLAIN}"; return 0; }
    if [[ "$new_site" != *:* ]]; then
        new_site="${new_site}:443"
    fi
    write_configs "$PASSWORD" "$LISTEN_PORT" "$HOP_START" "$HOP_END" "$new_site"
    restart_service && show_link
}

change_ports() {
    load_meta
    local old_listen="$LISTEN_PORT" old_hop_s="$HOP_START" old_hop_e="$HOP_END"
    echo -e "当前监听端口: ${GREEN}${LISTEN_PORT}${PLAIN} | 当前跳跃范围: ${GREEN}${HOP_START}-${HOP_END}${PLAIN}"
    read -rp "请输入新的监听端口 [${LISTEN_PORT}]: " new_listen
    new_listen="${new_listen:-$LISTEN_PORT}"
    is_valid_port "$new_listen" || { echo -e "${RED}无效端口号！${PLAIN}"; return 1; }

    read -rp "请输入新的跳跃起始端口 [${HOP_START}]: " new_hop_s
    new_hop_s="${new_hop_s:-$HOP_START}"
    read -rp "请输入新的跳跃结束端口 [${HOP_END}]: " new_hop_e
    new_hop_e="${new_hop_e:-$HOP_END}"
    if ! is_valid_port "$new_hop_s" || ! is_valid_port "$new_hop_e" || (( 10#$new_hop_s > 10#$new_hop_e )); then
        echo -e "${RED}无效端口范围！${PLAIN}"
        return 1
    fi

    systemctl stop "$SERVICE_NAME" 2>/dev/null || true
    "$HOP_SCRIPT" stop 2>/dev/null || true
    close_firewall_udp "$old_listen" "$old_hop_s" "$old_hop_e"

    write_hop_script "$new_listen" "$new_hop_s" "$new_hop_e"
    write_configs "$PASSWORD" "$new_listen" "$new_hop_s" "$new_hop_e" "$LOOK_SITE"
    open_firewall_udp "$new_listen" "$new_hop_s" "$new_hop_e"

    restart_service && show_link
}

reset_password() {
    load_meta
    local new_pass
    new_pass=$(openssl rand -hex 16)
    write_configs "$new_pass" "$LISTEN_PORT" "$HOP_START" "$HOP_END" "$LOOK_SITE"
    restart_service && show_link
}

uninstall_tsubasa() {
    local confirm
    read -rp "确认卸载 tsubasa 并删除所有配置？[y/N]: " confirm
    [[ "$confirm" =~ ^[Yy]$ ]] || { echo -e "${YELLOW}已取消卸载。${PLAIN}"; return 1; }

    load_meta
    systemctl disable --now "$SERVICE_NAME" >/dev/null 2>&1 || true
    "$HOP_SCRIPT" stop 2>/dev/null || true
    close_firewall_udp "$LISTEN_PORT" "$HOP_START" "$HOP_END"

    rm -f "$SERVICE_FILE" "$HOP_SCRIPT" "$SHORTCUT_BIN"
    rm -f "${BIN_DIR}/tsubasa-tun" "${BIN_DIR}/tsubasa-client" "${BIN_DIR}/tsubasa-server" "${BIN_DIR}/tsubasa-middle"
    rm -rf "$CONFIG_DIR"
    systemctl daemon-reload
    echo -e "${GREEN}tsubasa 已彻底卸载！${PLAIN}"
    return 0
}

get_status_banner() {
    if [[ ! -f "$EXIT_TOML" ]]; then
        echo -e "${YELLOW}未安装${PLAIN}"
    elif systemctl is-active --quiet "$SERVICE_NAME"; then
        echo -e "${GREEN}已安装 (运行中)${PLAIN}"
    else
        echo -e "${RED}已安装 (未运行)${PLAIN}"
    fi
}

menu() {
    while true; do
        clear
        load_meta
        echo -e "#############################################"
        echo -e "#         tsubasa 一键管理脚本              #"
        echo -e "#############################################"
        echo -e " 当前状态: $(get_status_banner)"
        if [[ -f "$EXIT_TOML" ]]; then
            echo -e " 监听端口: ${GREEN}${LISTEN_PORT}${PLAIN} (跳跃 ${HOP_START}-${HOP_END}/udp)"
            echo -e " QUIC伪装: ${GREEN}${LOOK_SITE}${PLAIN}"
        fi
        echo -e "---------------------------------------------"
        echo -e " 1. 重新安装 / 更新 tsubasa"
        echo -e " 2. 查看当前配置 / tsubasa:// 链接"
        echo -e " 3. 修改伪装域名 (look-site)"
        echo -e " 4. 修改监听端口 / 端口跳跃范围"
        echo -e " 5. 重置节点密码"
        echo -e " 6. 重启服务"
        echo -e " 7. 查看最近运行日志"
        echo -e " 8. 卸载 tsubasa"
        echo -e " 0. 退出"
        echo -e "#############################################"
        echo -e " 提示: 输入 ${GREEN}tsubasa${PLAIN} 可随时调出此菜单"
        echo -e "#############################################"

        read -rp "请选择 [0-8]: " choice || exit 0
        case "$choice" in
            1) install_tsubasa ;;
            2) show_link ;;
            3) change_look_site ;;
            4) change_ports ;;
            5) reset_password ;;
            6) restart_service && echo -e "${GREEN}服务已重启。${PLAIN}" ;;
            7) journalctl -u "$SERVICE_NAME" --no-pager -n 30 ;;
            8) uninstall_tsubasa && exit 0 ;;
            0) exit 0 ;;
            *) echo -e "${RED}无效输入，请输入 0-8。${PLAIN}" ;;
        esac

        read -rp "按回车键返回主菜单..." _ || exit 0
    done
}

main() {
    if [[ ! -f "$EXIT_TOML" ]]; then
        echo -e "${YELLOW}检测到尚未安装 tsubasa，开始无交互自动部署...${PLAIN}"
        install_tsubasa
        exit $?
    fi
    menu
}

main
