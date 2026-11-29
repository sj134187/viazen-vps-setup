# ViaZen VPS Setup V1.0 续接状态

## 当前交付

2026-11-29，V1.0 本地功能范围冻结，准备获授权的 VPS 试装。起点为 `.viazen-lab/baseline-485d49d` 中的八文件，原脚本 SHA-256 为 `485d49d7c0223ccadb654135149a9f5bd2e65f1ac084d0adb6fdd4ae3140979b`。本次修改及隔离测试均在 ViaZen 项目和专用实验目录完成。正式发布包只取本目录八个文件。

轻量 IP 向导、原地升级、四系统证书客户端、后台改密与重置、项目恢复包、同机 IP 桥接、远程聚合配置和端口同步已有隔离证据。各系统的实际范围见 [系统兼容验收](OS_COMPATIBILITY.md)，新增需求与原 48 节逐项对照见 [需求对照](REQUIREMENTS.md)。

下一阶段需单独指定试装机器及授权域名。先做快照，验证第二个 SSH 会话，再测试云安全组、可信 CA 首签和续期、真实 CDN/Tunnel、手机与家庭 Wi-Fi、旧订阅刷新和恢复。试装失败时保留终端和快照，按备份版本核对数据库、证书和规则。GitHub 仓库和 Release 尚未发布。以下各节记录先前批次。

## 基线及组件

- 旧版六文件保存在工作区 `.viazen-lab/baseline-71529dd`，脚本 SHA-256 为 `71529dd20b91697f41d332ce987332114b269d0bcee891a5ca7aaab6b376ecb4`。上游固定 S-UI 1.6.8、sing-box 1.14.4、Sub-Store 2.44.31、前端 2.34.5。没有修改上游源码。
- 本轮七文件起点保存在 `.viazen-lab/baseline-b2ab10f`，脚本 SHA-256 为 `b2ab10fa9d8ab42d884cc58657757d12e03c98b324022c8d59672e28c1e8c50b`。新交付为本目录八个文件。测试机、测试脚本、合成凭据和官方安装件在 `.viazen-lab`，仅供内部复核。

## 最终整改续接

1. 已接入可信 IP SAN、灰云、可选橙云原生订阅、IP 部署后追加域名节点与独立 Certbot 状态。公网短期证书签发、外部 CDN 和 Tunnel 尚待实际授权验证。
2. 统一端口中心已接入正式菜单。隔离验证使用官方 API 改动活动入站，验证实际监听与 nftables；保护逻辑拒绝从仍有其他服务占用的老端口撤销规则。
3. 同机 Sub-Store 通过限定进程、证书和路由接入原生订阅。已验证两个集合并行下载和独立轮换，批量 URI 实际上游解析及精确去重通过。聚合橙云及公网计量仍待完成。
4. 各系统以相同安装入口运行。四系统证据、磁盘与资源记录见独立报告；跨设备及公开 CA 项目在获授权的独立 VPS 上补验。

## 前一轮阶段记录

1. 连续部署向导、独立订阅主机、入口地址解耦。已在 Ubuntu 24.04 1024 MiB x86_64 实际运行，旧 Debian 保留原有链接及功能。
2. 按入口 DNS 计划、受保护业务域阻断、A/CNAME 只建缺失及回读。合成 API 覆盖失败撤回和已有 AAAA 冲突。官方 CDN 公开回源表和实际 nft 规则通过隔离验证。真实 Cloudflare 账户只读和写入均未测试。Named Tunnel 只接预配实例，真实连接器未部署。
3. 已实测低权限官方 Sub-Store、真实来源/集合 API、重名编号、出口拦截及独立可信 Nginx 下载。连接已有实例要求用户配置 SSH 回环。待验证实际公网及不可信来源边界的完整矩阵。
4. S-UI 原生 HTTPS 保留并支持分离域名。实际远程聚合 HTTPS 输出 URI、Base64、Mihomo Provider 和节点 JSON，通过第二隔离网络下载。海外公网、Xray/V2Ray 应用实机、iOS 和 Android 待验收。
5. NaiveProxy HTTP/2 及新增 Trojan 通过真实系统信任与错误认证测试。七种推荐模式与额外包含 Trojan 的全部兼容模式分开。CDN 及 SSH 隧道保留，独立管理 HTTPS 通过外层认证、来源限制和原登录页测试。
6. Ubuntu 镜像按官方散列核对，便携 QEMU 在兼容虚拟硬件下启动。定向回归包含可选入口失败后直连保留、旧 Debian 原凭据及 URL 保留、默认拒绝规则和定时 SSH 回退。隔离机真实重启后重新 SSH 可用，订阅继续工作。BBR 持久配置和恢复已实测。
7. 已整理七文件、最终需求对照及完整性清单。未创建 GitHub 项目或发布。

## 本机复跑入口

| 场景 | 文件 |
| --- | --- |
| 入口与 DNS 逻辑用例 | `.viazen-lab/viazen_policy_smoke.py` |
| Ubuntu 1 GiB 连续向导及 CDN 二次验证 | `.viazen-lab/viazen_wizard_smoke.py`、`viazen_cdn_smoke.py` |
| 官方协议实际连接 | `.viazen-lab/viazen_clients_ubuntu.py`，历史上游测试见旧基线 |
| Debian 独立服务、聚合和远程 HTTPS | `.viazen-lab/viazen_extras_smoke.py`、`viazen_https_check.py` |
| 需要保留的旧配置回归 | `.viazen-lab/viazen_integration.py`、`viazen_legacy_expand.py` |
| 四官方镜像测试 | `.viazen-lab/vm_control.py`、`viazen_os_final.py` |
| 同机聚合与 S-UI 端口同步 | `.viazen-lab/viazen_samehost_ports.py` |
| 批量 URI 与聚合资源 | `.viazen-lab/viazen_substore_bulk.py` |
| 内核、防火墙和 Webroot | `.viazen-lab/viazen_kernel_firewall.py`、`viazen_webroot_smoke.py` |
| 端口备份、证书续期和 IP 转域名 | `.viazen-lab/viazen_port_backup.py`、`viazen_acme_renew_offline.py`、`viazen_ip_upgrade.py` |
| Ubuntu 26.04 的 1 GiB 同机聚合 | `.viazen-lab/viazen_substore_ubuntu.py` |

各脚本通过回环 SSH 在测试机运行，使用合成来源及测试证书。剩余优先事项为自动 AAAA、橙云聚合和四系统可选组件回归。Cloudflare CDN/Tunnel、公开 CA、移动网络、家庭 Wi-Fi、客户端及活动防火墙兼容需要各自的实际验收证据。
