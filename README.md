# 🚀 Hysteria 2 / VLESS-REALITY / Shadowsocks / VLESS-TCP / tsubasa 一键部署脚本合集

本仓库包含五个免域名的轻量级代理一键安装与管理脚本（均支持 CentOS、Debian、Ubuntu，互不冲突，可同机共存）：

1. **`hy.sh`**：**Hysteria 2**（分地区随机伪装域名 + 自签名证书版，走 **UDP**，快捷指令：`hy2`）
2. **`reality.sh`**：**VLESS + TCP + XTLS-Vision + REALITY**（无需自签证书，走 **TCP**，快捷指令：`vless`）
3. **`ss.sh`**：**Shadowsocks**（`shadowsocks-rust`，`aes-128-gcm` + 纯 **TCP**，快捷指令：`ssmgr`）
4. **`vless-tcp.sh`**：**VLESS (纯 TCP 无 TLS)**（`Xray-core`，`security=none` + 纯 **TCP**，首次运行无交互自动部署，快捷指令：`vless`）
5. **`tsubasa.sh`**：**tsubasa**（UDP 抗丢包隧道 / VPN，`FEC` + `QUIC 伪装` + `UDP 15000-15999` 端口跳跃，首次运行无交互自动部署，快捷指令：`tsubasa`）

---

## 1. Hysteria 2 (`hy.sh`)

### ✨ 脚本特点
- **零门槛**：无需购买域名，安装时可按国家/地区（美/新/港/日/韩/德/英）随机匹配小众伪装域名或自定义域名，并自动生成对应 CN/SAN 的自签名证书。
- **高安全性**：默认生成随机 5 位端口 (`10000-65000`) 和 16 位强密码，并遵循最小权限原则赋权给 `hysteria` 用户运行。
- **支持落地 IP (SOCKS5)**：在管理菜单中可随时设置或清除 SOCKS5 落地出站（格式如 `socks5://user:pass@ip:port`），修改后自动重启生效。
- **自动放行防火墙**：自动放行 **UDP** 端口（支持 `ufw`、`firewalld`、`iptables`）。
- **快捷管理**：安装后输入 `hy2` 即可随时呼出管理菜单。

### 🚀 一键安装
```bash
bash <(curl -Ls https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/hy.sh)
```

---

## 2. VLESS + Vision + REALITY (`reality.sh`)

### ✨ 脚本特点
- **端口智能选择**：自动检测 `443` 端口是否被占用——空闲时默认推荐 `443`，已被占用时自动回退至随机高位端口 (`10000-65000`)，也支持自定义端口。
- **兼容性强**：自动适配新旧版本 `xray x25519` 密钥输出格式。
- **支持落地 IP (SOCKS5)**：在管理菜单中可随时设置或清除 SOCKS5 落地出站（格式如 `socks5://user:pass@ip:port`），修改后自动重启生效。
- **服务隔离**：使用独立服务名 `xray-reality` 与配置目录 `/usr/local/etc/xray-reality`，不与已有 `xray` 服务冲突。
- **自动放行防火墙**：自动放行 **TCP** 端口（支持 `ufw`、`firewalld`、`iptables`）。
- **快捷管理**：安装后输入 `vless` 即可随时呼出管理菜单。

### 🚀 一键安装
```bash
bash <(curl -Ls https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/reality.sh)
```

---

## 3. Shadowsocks (`ss.sh`)

### ✨ 脚本特点
- **轻量简洁**：基于官方 `shadowsocks-rust` 静态 `musl` 二进制，安装时自动进行 **SHA256 校验**。
- **固定精简配置**：默认采用 **`aes-128-gcm`** + **纯 TCP (`tcp_only`)**，随机生成高位端口 (`10000-65000`) 与 16 位强密码。
- **自动双栈适配**：根据系统 IPv6 状态自动监听 `::` 或 `0.0.0.0`。
- **支持落地 IP (`outbound_proxy`)**：基于 `shadowsocks-rust` 原生链式出站，菜单可随时设置/清除 `socks5://`、`http://`、`https://` 落地（用户名/密码特殊字符自动 URL 编码）。
- **最小权限隔离**：使用独立服务名 `shadowsocks-rust` 与专用无登录用户 `ssrust` 运行。
- **自动放行防火墙**：自动放行 **TCP** 端口（互斥支持 `ufw`、`firewalld`、`iptables`/`ip6tables`），改端口或卸载时自动清理旧规则。
- **快捷管理**：安装后输入 `ssmgr` 即可随时呼出管理菜单（避免与系统 `ss` 命令冲突）。

### 🚀 一键安装
```bash
bash <(curl -Ls https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/ss.sh)
```

---

## 4. VLESS (纯 TCP 无 TLS) (`vless-tcp.sh`)

### ✨ 脚本特点
- **轻量简洁**：采用 `VLESS + TCP`（`security=none` / `encryption=none`），随机高位端口 (`10000-65000`) 与随机 UUID，适合中转、落地或内网场景。
- **与 `reality.sh` 共存**：自动复用已有 `/usr/local/bin/xray`（卸载时如检测到 `xray-reality` 等其他服务则保留核心），使用独立服务名 `xray-vless-tcp`、配置目录 `/usr/local/etc/xray-vless-tcp` 和专用无登录用户 `xraytcp`。
- **双栈友好**：正确读取 `/proc/net/if_inet6` 内容自动监听 `::` 或 `0.0.0.0`，并自动输出 IPv4 与 IPv6（如存在）分享链接。
- **支持落地 IP**：基于 Xray 原生 `socks` / `http` 出站，菜单可随时设置或清除落地代理，修改后自动校验配置并支持失败回滚。
- **自动校验与防火墙**：下载 Xray-core 自动校验 `SHA2-256`；写入配置前执行 `xray run -test`；自动放行并清理 **TCP** 端口。
- **无交互一键部署**：首次执行脚本无需任何交互，自动选择随机高位端口 (`10000-65000`) 与随机 UUID 并直接输出分享链接。
- **快捷管理**：安装后输入 `vless` 即可呼出管理菜单（菜单 `5` 可添加/清除落地 IP；注意会覆盖同机旧的 `reality.sh` `vless` 快捷指令）。

### 🚀 一键安装
```bash
bash <(curl -Ls https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/vless-tcp.sh)
```

---

## 5. tsubasa (UDP 抗丢包隧道 / VPN) (`tsubasa.sh`)

### ✨ 脚本特点
- **无交互一键部署**：首次执行自动下载官方 `AFK-in-RL/tsubasa` 最新预编译包（支持 **SHA256 校验**），默认开启 `FEC`、`TCP Streams` 与 `QUIC` 伪装（默认伪装站点 `www.naver.com:443`），部署完成后直接输出 `tsubasa://` 分享链接。
- **开箱即用端口跳跃**：服务端默认监听 `UDP 15300`，并自动通过 `iptables` NAT 将 `UDP 15000-15999` 端口跳跃流量转发至 `15300`（随 `systemd` 服务启停自动管理规则），完美兼容 `yamabiko` / `yamabiko-slugger` 客户端。
- **自动放行防火墙**：自动放行 **UDP** 端口及端口跳跃范围（支持 `ufw`、`firewalld`、`iptables`）。
- **快捷管理**：安装后输入 `tsubasa` 即可呼出管理菜单（支持修改伪装站点、端口跳跃范围、重置密码、查看日志、卸载）。

### 🚀 一键安装
```bash
bash <(curl -Ls https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/tsubasa.sh)
```

> **AWS Wavelength 中转转发脚本 (`tsubasa-fwd.sh`)**：用于在同区域普通 EC2 上将公网 `UDP 15000-15999` 转发至 Wavelength EC2 内网端口（默认 `15300`）：
> ```bash
> bash <(curl -Ls https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/tsubasa-fwd.sh)
> ```

---

## 💡 常用管理指令

| 协议 | 快捷指令 | 配置文件路径 | 服务名称 |
| :--- | :--- | :--- | :--- |
| **Hysteria 2** | `hy2` | `/etc/hysteria/config.yaml` | `hysteria-server` |
| **VLESS + REALITY** | `vless` | `/usr/local/etc/xray-reality/config.json` | `xray-reality` |
| **Shadowsocks** | `ssmgr` | `/etc/shadowsocks-rust/config.json` | `shadowsocks-rust` |
| **VLESS (纯 TCP)** | `vless` | `/usr/local/etc/xray-vless-tcp/config.json` | `xray-vless-tcp` |
| **tsubasa** | `tsubasa` | `/etc/tsubasa/exit.toml` | `tsubasa-tun` |

> 若之前已安装过旧版脚本，可直接执行以下指令更新本地快捷命令：
> - 更新 `hy2`：`curl -fsSL https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/hy.sh -o /usr/local/bin/hy2 && chmod +x /usr/local/bin/hy2`
> - 更新 `vless`：`curl -fsSL https://raw.githubusercontent.com/obace/hy2-reality-scripts/refs/heads/main/reality.sh -o /usr/local/bin/vless && chmod +x /usr/local/bin/vless && rm -f /usr/local/bin/reality`
