# ViaZen VPS Setup 系统兼容验收

V1.1.1 复用既有 Debian 13 及 Ubuntu 26.04 进行订阅、TLS 权限和 Sub-Store 定向验证。另在 Debian 13.8 的干净写入层通过十种域名组合的新装及逐节点隔离 HTTPS 转发。详情见 [测试结果](TEST_RESULTS.md)。以下为原四系统的验收范围。

V1.1 的固定组件更新为 S-UI 1.6.9 与内置 sing-box 1.14.6。该组合在 Debian 13 复用了已有实例完成迁移、续期重载及受影响协议的连接回归。其余三个系统继续保留 V1.0 的历史实测记录，未以旧组件结果代替新组合验收。

下列四系统是已保留的 V1.0 历史隔离验收。V1.1.0 各项定向验证单独列在 [测试结果](TEST_RESULTS.md)，四系统全量矩阵未重跑。四个系统均为 P0 x86_64 验收目标。隔离环境使用 QEMU，每台分配 1 vCPU 和 1024 MiB，使用独立写入层。镜像散列与官方清单核对。初装测试使用固定 S-UI 1.6.8 及其内置 sing-box 1.14.4，连接使用独立 Linux sing-box 1.14.5。证书由测试 CA 签发并加入虚拟机系统信任，未关闭客户端 TLS 检查。

## 按系统结论

以下基础部署表保留原镜像测试时点。2026-11-29 在这四个独立系统上又分别通过了 Snap Certbot 5.10.0 的 IP 选项检查、官方管理员重置及重新登录、root 私有恢复包校验、受信 HTTPS 订阅与错误订阅凭据拒绝、实际 S-UI 端口同步。

四台隔离机分别重启后，均通过新 SSH 会话核对了 Fail2ban、S-UI 和 ViaZen 防护的活动状态，重新从实际 TLS 订阅服务获取数据并验证错误凭据拒绝。

Ubuntu 测试镜像的系统自动维护在本轮更新了内核。重启后实际读取的 Ubuntu 24.04 内核为 6.8.0-151-generic、Fail2ban 为 1.0.2；Ubuntu 26.04 为 7.0.0-44-generic 和 1.1.0。ViaZen 安装流程没有执行整机升级。

| 本轮系统 | 另行取得的隔离证据 | 仍待验证 |
| --- | --- | --- |
| Debian 12 | 官方 Snap 及系统 Fail2ban；从 SSH 会话保护原端口，实际 sshd jail 单地址封禁与解封 | 本系统完整聚合与设备连接 |
| Debian 13 | 干净轻量向导 → 受信测试 IP 证书，稳定节点与订阅身份；单独实例用 Node 24.22.3 和非 root Caddy 2.6.2 完成同机 IP SAN 聚合；实测 IP 管理后台来源拒绝 | 公共 CA、真实用户网络 |
| Ubuntu 24.04 LTS | Ubuntu 测试盘扩容后实装 Certbot Snap。现有系统服务、订阅、密码、备份及端口规则经实际读回 | 本系统各入口组合及公网 |
| Ubuntu 26.04 LTS | 集合经 HTTPS 生成完整 sing-box 及 Mihomo 配置，验证官方核心格式；多行及 Base64 输入通过真实伪终端和上游 API | 原生手机端及家庭网络刷新 |

| 系统与官方镜像 | 实际内核 / Python / systemd / nftables | 本轮实测范围 | 结论 |
| --- | --- | --- | --- |
| Debian 12 bookworm，genericcloud amd64 | 6.1.0-56-cloud-amd64 / 3.11.2 / 252.39 / 1.0.6 | 干净镜像中文向导，从原生源安装 nftables，官方 API、灰云形态可信订阅、八种域名协议逐个实际连接。默认拒绝启用后重启，SSH、规则和订阅恢复 | 部分兼容。IP 在线签发和该机聚合未测试 |
| Debian 13 trixie，genericcloud amd64 | 6.12.118+deb13-cloud-amd64 / 3.13.5 / 257.13 / 1.1.3 | 干净镜像走无域名菜单，可信 IP SAN、错误 IP 拒绝、七种 IP 兼容协议逐个实际连接。默认拒绝启用后重启，SSH、规则和订阅恢复。追加域名 WSS 后旧 IP 订阅仍可用。独立 Debian 13 VM 验证同机聚合、双集合独立轮换、批量 URI 和端口同步 | 部分兼容。公开 CA 及所有可选模式的完整验收未完成 |
| Ubuntu 24.04.5 LTS，Server cloudimg amd64 | 6.8.0-147-generic / 3.12.3 / 255.4 / 1.0.9 | 干净镜像官方 API、可信订阅、八种域名协议逐个实际连接。默认拒绝启用后重启，SSH、规则和订阅恢复。测试 CA 续期重载及失败保持原证书通过。上一隔离轮另有 CDN 回源来源控制实测 | 部分兼容。可选组件及公网待验 |
| Ubuntu 26.04.1 LTS，Server cloudimg amd64 | 7.0.0-43-generic / 3.14.4 / 259.9 / 1.1.6 | 原始镜像根分区约 300 MiB 可用，预检拒绝安装；隔离磁盘扩至 8 GiB 后完成官方 API、可信订阅及八种域名协议真实连接。默认拒绝启用后重启，SSH、规则和订阅恢复。同机官方 Sub-Store 与 S-UI 的 HTTPS 桥接首次与重启后实际通过 | 部分兼容。其它可选组件及公网待验 |

Ubuntu 26.04 测试镜像实际 Python 是 3.14.4。统一入口的能力门槛为 Python 3.11，隔离测试使用各发行版自带版本。

域名形态测试覆盖推荐七种和额外 Trojan。Debian 13 无域名测试覆盖 Hysteria2、TUIC v5、Reality Vision、AnyTLS、Shadowsocks 2022、VLESS WebSocket + TLS、Trojan。IP 模式暂未启用 NaiveProxy。上述均通过实际 sing-box 连接至独立隔离网络；各系统还实际通过了重复新增、默认拒绝、管理口隔离、HTTP-01 临时防火墙、Webroot 路由和 BBR/fq 配置恢复。短期证书在线签发和用户原生 Naive 客户端仍待验。

## 镜像完整性

| 系统 | 与官方清单匹配的镜像校验值 |
| --- | --- |
| Debian 12 SHA-512 | `946b917a37882f16e5b3b0b2cbe5744637d0cd36190b5b53cbb21d14a54557d5b45e9e523021b8f52c1707dbe470489f3515458e0680ded76ee2574b4a8daf1b` |
| Debian 13 SHA-512 | `76488ba3bea2349cc595fedad7748b8ba98d6b36da398eaf2bbbae3db896ba1017d4ff41cd277926784cef2c1c11145a0d600f9b4afde9b8f174d698db0cda03` |
| Ubuntu 24.04 SHA-256 | `04e8f2461a16a44e78a370284471f29616cdd9baf1893df25807b71f985b6c94` |
| Ubuntu 26.04 SHA-256 | `7b90593f5532b49b7e3fe3d2743f0d1f0d822e5b07cebcd8e00c0df8069ecab9` |

同名云镜像可能继续更新。官方入口见 [Debian 12](https://cloud.debian.org/images/cloud/bookworm/latest/)、[Debian 13](https://cloud.debian.org/images/cloud/trixie/latest/)、[Ubuntu 24.04](https://cloud-images.ubuntu.com/releases/24.04/release/) 和 [Ubuntu 26.04](https://cloud-images.ubuntu.com/releases/26.04/release/)。

## 组件和系统能力

| 系统 | Bash / iproute2 / CA（包版本） | OpenSSL / curl | Certbot / Cloudflare DNS 插件 | Node.js / Nginx / UFW / Fail2ban |
| --- | --- | --- | --- | --- |
| Debian 12 | 5.2.15-2+b13 / 6.1.0-3 / 20250419~deb12u2 | 3.0.22 / 7.88.1 | 实装 Certbot 2.1.0，Cloudflare DNS 插件包 2.0.0-1 加载成功 | 候选 18.20.4 / 1.22.1 / 0.36.2 / 1.0.2 |
| Debian 13 | 5.2.37-2+b10 / 6.15.0-1 / 20250419+deb13u1 | 3.5.9 / 8.14.1 | 实装 Certbot 4.0.0，Cloudflare DNS 插件包 4.0.0-1 加载成功 | 官方源候选 20.19.2 / 1.26.3 / 0.36.2 / 1.1.0；另一个测试机实际运行 Node 24.22.3、Nginx 1.26.3、Sub-Store 2.44.31 和前端 2.34.5 |
| Ubuntu 24.04 | 5.2.21-2ubuntu4 / 6.1.0-1ubuntu6.4 / 20260601~24.04.1 | 3.0.13 / 8.5.0 | 实装 Certbot 2.9.0，Cloudflare DNS 插件包 2.0.0-1 加载成功 | 候选 18.19.1 / 1.24.0 / 0.36.2 / 1.0.2 |
| Ubuntu 26.04 | 5.3-2ubuntu1 / 6.19.0-1ubuntu1.1 / 20260816ubuntu0.26.04.2 | 3.5.5 / 8.18.0 | 实装 Certbot 4.0.0，Cloudflare DNS 插件包 4.0.0-2 加载成功 | 实装 Node.js 22.22.1、Nginx 1.28.3、Sub-Store 2.44.31 和前端 2.34.5；UFW、Fail2ban 候选 0.36.2、1.1.0 |

各系统源的 Certbot 候选版本适用于对应的域名证书路径。IP 模式独立核对执行程序版本和命令能力，standalone 使用 5.3+，Webroot 需要 5.4+。插件加载只验证客户端本机能力。cloudflared、Cloudflare DNS-01、IP 短期证书公开签发和续期尚未验收。Node 18 和 20 不满足聚合版本门槛，使用它们的系统须另行预备可信 Node 22 或 24。[Let’s Encrypt 与 Certbot 官方说明](https://letsencrypt.org/2026/03/11/shorter-certs-certbot/)

## 1 GiB 资源记录

以下内存列为来宾系统 `MemAvailable`；运行服务数值为 cgroup 采样，包含 S-UI 的嵌入核心，随进程活动和文件缓存变化。安装期间最低可用内存是采样值。

| 系统 | 启动可用 / 安装最低可用 | 重启验收可用 | S-UI 安装后 / 重启采样 | S-UI 程序目录 |
| --- | --- | --- | --- | --- |
| Debian 12 | 765 / 626 MiB | 733 MiB | 13.7 / 88.2 MiB | 108332 KiB |
| Debian 13 | 未归档 / 596 MiB | 721 MiB | 13.5 / 82.1 MiB | 108328 KiB |
| Ubuntu 24.04 | 未归档 | 671 MiB | 安装后未归档 / 83.4 MiB | 108332 KiB |
| Ubuntu 26.04 | 781 / 658 MiB | 595 MiB | 9.5 / 115.5 MiB | 108328 KiB |

Debian 13 单独的 1.5 GiB 同机聚合试验中，Sub-Store cgroup 采样约 81.7 MiB，聚合 Nginx 约 2.5 MiB，桥接 Nginx 约 3.7 MiB。S-UI 另计约 85 MiB。Ubuntu 26.04 的 1 GiB 同机试验中，首次与重启后采样的 S-UI 约 117 至 118 MiB，Sub-Store 约 63 至 157 MiB，桥接 Nginx 约 3.3 MiB。Sub-Store 固定前后端目录占 8232 KiB，数据占 12 KiB，未计 Node.js 依赖。四系统聚合长稳、安装瞬时峰值及满载测量仍待验。

## 剩余验收

- **隔离环境**。四系统均已从发行版软件源配置 Fail2ban，核对真实 sshd jail 和 nft 封禁集合、单地址解除封禁与既有管理会话。Ubuntu 24.04 试验曾遇到系统安全更新占用软件锁，Ubuntu 26.04 的测试时钟曾落后于签名软件源。保留软件锁和签名时间校验，条件恢复后重试成功。各系统的全部入口组合、SSH 试用超时、整机迁移与全部聚合场景仍未逐项跑完。
- **功能边界**。自动 AAAA 和跨机整包恢复尚未实现。聚合橙云已有受限回源与私密下载路径，真实 Cloudflare 账户和公网仍待验。菜单卸载范围为 ViaZen 命令入口，保留 S-UI 及运行数据。活动第三方防火墙由管理员先核对。
- **公网环境**。真实 IP/域名公开证书签发、HTTP-01、DNS-01、CDN、Named Tunnel、云安全组、IPv6、移动网络和家庭 Wi-Fi。未使用生产 VPS 或真实账户验证。

四系统均保留为 P0。各系统只有在本机完成该系统的必验项目后，才可标为完整隔离验收通过。
