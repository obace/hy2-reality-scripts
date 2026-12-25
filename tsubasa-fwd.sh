#!/usr/bin/env bash
set -euo pipefail

SERVICE_NAME="tsubasa-fwd"
SERVICE_FILE="/etc/systemd/system/${SERVICE_NAME}.service"
FWD_SCRIPT="/usr/local/bin/tsubasa-fwd.sh"
CONF_FILE="/etc/tsubasa-fwd.conf"
SYSCTL_FILE="/etc/sysctl.d/99-tsubasa-fwd.conf"

if [[ "${EUID}" -ne 0 ]]; then
  echo "请使用 root 权限运行 (sudo bash $0)" >&2
  exit 1
fi

is_valid_ipv4() {
  local ip="$1"
  [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
  (( 10#${BASH_REMATCH[1]} <= 255 && 10#${BASH_REMATCH[2]} <= 255 && 10#${BASH_REMATCH[3]} <= 255 && 10#${BASH_REMATCH[4]} <= 255 ))
}

is_valid_port() {
  local p="$1"
  [[ "$p" =~ ^[0-9]+$ ]] && (( 10#$p >= 1 && 10#$p <= 65535 ))
}

if [[ "${1:-}" == "--uninstall" ]]; then
  systemctl disable --now "${SERVICE_NAME}" >/dev/null 2>&1 || true
  [[ -x "${FWD_SCRIPT}" ]] && "${FWD_SCRIPT}" stop >/dev/null 2>&1 || true
  rm -f "${SERVICE_FILE}" "${FWD_SCRIPT}" "${CONF_FILE}" "${SYSCTL_FILE}"
  systemctl daemon-reload
  echo "转发规则与服务已卸载清理完成。"
  exit 0
fi

echo "=========================================="
echo "  tsubasa UDP 端口转发配置 (AWS 中转专用)"
echo "=========================================="

while true; do
  read -rp "请输入 Wavelength EC2 的内网 IP (如 10.0.1.50): " TARGET_IP
  TARGET_IP="${TARGET_IP// /}"
  if is_valid_ipv4 "${TARGET_IP}"; then
    break
  fi
  echo "IP 格式无效，请重新输入！"
done

read -rp "请输入 Wavelength EC2 的监听端口 [默认 15300]: " TARGET_PORT
TARGET_PORT="${TARGET_PORT:-15300}"
if ! is_valid_port "${TARGET_PORT}"; then
  echo "端口号无效！" >&2
  exit 1
fi

read -rp "请输入本机入口 UDP 端口范围 [默认 15000:15999]: " SRC_RANGE
SRC_RANGE="${SRC_RANGE:-15000:15999}"
SRC_RANGE="${SRC_RANGE//-/:}"

# 若之前已运行过服务，先停掉旧规则再更新配置
systemctl stop "${SERVICE_NAME}" >/dev/null 2>&1 || true

# 开启内核转发并持久化
cat > "${SYSCTL_FILE}" <<SYSCTLEOF
net.ipv4.ip_forward = 1
SYSCTLEOF
sysctl -p "${SYSCTL_FILE}" >/dev/null

# 保存配置
cat > "${CONF_FILE}" <<CONFEOF
TARGET_IP=${TARGET_IP}
TARGET_PORT=${TARGET_PORT}
SRC_RANGE=${SRC_RANGE}
CONFEOF
chmod 600 "${CONF_FILE}"

# 写入转发管理脚本
cat > "${FWD_SCRIPT}" <<'FWDEOF'
#!/usr/bin/env bash
set -euo pipefail
source /etc/tsubasa-fwd.conf

ACTION="${1:-start}"

del_rules() {
  while iptables -t nat -C PREROUTING -p udp --dport "${SRC_RANGE}" -j DNAT --to-destination "${TARGET_IP}:${TARGET_PORT}" 2>/dev/null; do
    iptables -t nat -D PREROUTING -p udp --dport "${SRC_RANGE}" -j DNAT --to-destination "${TARGET_IP}:${TARGET_PORT}"
  done
  while iptables -t nat -C POSTROUTING -d "${TARGET_IP}" -p udp --dport "${TARGET_PORT}" -j MASQUERADE 2>/dev/null; do
    iptables -t nat -D POSTROUTING -d "${TARGET_IP}" -p udp --dport "${TARGET_PORT}" -j MASQUERADE
  done
  while iptables -C FORWARD -p udp -d "${TARGET_IP}" --dport "${TARGET_PORT}" -j ACCEPT 2>/dev/null; do
    iptables -D FORWARD -p udp -d "${TARGET_IP}" --dport "${TARGET_PORT}" -j ACCEPT
  done
  while iptables -C FORWARD -p udp -s "${TARGET_IP}" --sport "${TARGET_PORT}" -j ACCEPT 2>/dev/null; do
    iptables -D FORWARD -p udp -s "${TARGET_IP}" --sport "${TARGET_PORT}" -j ACCEPT
  done
}

case "${ACTION}" in
  start)
    del_rules
    iptables -t nat -A PREROUTING -p udp --dport "${SRC_RANGE}" -j DNAT --to-destination "${TARGET_IP}:${TARGET_PORT}"
    iptables -t nat -A POSTROUTING -d "${TARGET_IP}" -p udp --dport "${TARGET_PORT}" -j MASQUERADE
    iptables -I FORWARD -p udp -d "${TARGET_IP}" --dport "${TARGET_PORT}" -j ACCEPT
    iptables -I FORWARD -p udp -s "${TARGET_IP}" --sport "${TARGET_PORT}" -j ACCEPT
    ;;
  stop)
    del_rules
    ;;
esac
FWDEOF
chmod 0755 "${FWD_SCRIPT}"

cat > "${SERVICE_FILE}" <<UNITEOF
[Unit]
Description=tsubasa UDP Forward to Wavelength EC2
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=${FWD_SCRIPT} start
ExecStop=${FWD_SCRIPT} stop

[Install]
WantedBy=multi-user.target
UNITEOF

# 若存在 ufw / firewalld，顺便放行入口 UDP
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q "Status: active"; then
  ufw allow "${SRC_RANGE}/udp" >/dev/null 2>&1 || true
elif command -v firewall-cmd >/dev/null 2>&1 && systemctl is-active --quiet firewalld 2>/dev/null; then
  firewall-cmd --permanent --add-port="${SRC_RANGE/:/-}/udp" >/dev/null 2>&1 || true
  firewall-cmd --reload >/dev/null 2>&1 || true
fi

systemctl daemon-reload
systemctl enable --now "${SERVICE_NAME}"

PUBLIC_IP="$(curl -4fsSL --max-time 4 https://api.ipify.org 2>/dev/null || echo "<本机公网IP>")"

echo ""
echo "=========================================="
echo "转发已生效并已设置开机自启！"
echo "  入口: ${PUBLIC_IP} (UDP ${SRC_RANGE//:/-})"
echo "  目标: ${TARGET_IP}:${TARGET_PORT}"
echo "------------------------------------------"
echo "请确保："
echo "1. 普通 EC2 安全组已放行入站 UDP ${SRC_RANGE//:/-}"
echo "2. Wavelength EC2 安全组已放行来自本机的 UDP ${TARGET_PORT}"
echo "3. 客户端 tsubasa:// 链接中的 IP 填 ${PUBLIC_IP}"
echo "=========================================="
