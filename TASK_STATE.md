# ViaZen VPS Setup 续接状态

## V1.1.1 本地候选与断点

- 新装复验基线脚本 SHA-256 为 `24496191702da6f557b81020b092f211f26214a541f9574abfe3b94e8e1d0f6d`。本轮改动集中在 `wizard`、`batch`、`deploy_selected` 与 `verify_direct_dns`，修复完整向导首次授权、证书失败时重复尝试、DNS 等待及附加入口续接。没有改动 S-UI 官方全局默认项。
- 干净 Debian 13.8 通过真实入口初始化并在原状态续接，十个节点通过公开配置字段、实际监听、官方订阅和隔离 HTTPS 逐节点转发。实际核心配置及 DNS 查询结果见 TEST_RESULTS。后续按 README 在用户授权的 VPS、Cloudflare 和终端实机进行外部验收；本轮没有发布 GitHub 或修改生产系统。

- 遗留问题和原部署截图要求已定向并入。起点 SHA-256 `5a6750ca7af622d8f57af12e1841721d5f312bc23e8677051061a2ce06bdafc4`。本轮完成共享订阅检查、受管入站参数对照、只读诊断、Reality 授权候选推荐、API 脱敏及进度分层。状态格式保持 `VERSION=1.0`，不发布。
- 独立 VLESS WS 手工字段样本、官方导出与既有连接证据已复用。S-UI 和 Sub-Store 网页原生复制能力按固定前端核对，实际点击剪贴板和扫码仍待实机。下一步仅按 README 的集中实机清单采集故障证据。生产修改需先列对象、字段和影响范围，再取得授权。

- 起点为公开 V1.1.0，脚本 SHA-256 `83342267b26fcf46cf33cb09bef7ce9b30ef94a4fddc7ba546d9147b971bb7ee`。本轮只修改本地文件及既有隔离机。未登录生产 VPS、未写 Cloudflare 或路由器、未发布 GitHub。
- 已完成并验证 `substore_health`（MainPID／回环／官方 API）、`copy_tls` 和 `verify_sui_tls_access`（项目目录及服务权限）、`verify_edge_dns` 和 `check_public_subscription`（本地与公共结果、TLS 固定地址）、`check_v2rayng_subscription`（真实官方 HTTP 正文）及 `deploy_selected` 的单批次备份。
- S-UI v1.6.9 固定源码的 `service/inbounds.go` 与 `util/genLink.go` 说明官方填充出站、TCP Vision 及 WS/gRPC 的 Flow 处理。定向回读通过。对照了可访问的科技小露、kjfx 和 Redman 页面；两条阿飞网络及 Chris 页面未能读到，未观看视频。参数依据使用官方源码和实际隔离输出。
- **集中实机验收与疑难项**：若 v2rayNG 仍显示 `-1ms`，记录具体 App／内核、同一节点脱敏 URI 参数、服务器握手日志和所用延迟 URL；区分成功导入、代理业务连接、URL 延迟。当前官方 URI 和历史 sing-box 转发不足以解释用户实机异常。Open-Box 官方说明覆盖专用配对，独立版本实际 sing-box／Mihomo 入口和报错尚未采集。拿到这些证据后，仍无法解释的 Reality 握手、Open-Box 直导问题才集中交给 High。既有用例、镜像与证书证据可直接复用。
- 当前可对通过预检的健康 S-UI 1.6.9 安装做维护入口试装。升级回退和后续公网 Cloudflare、公开 CA、用户设备验收见 README。

## V1.1.0 冻结及发布

- 本次基线脚本 SHA-256 为 `9e90d0a6ca933fe420c1195ce1f2a358372593fe855793e2a0713aa79f92870a`。最终定向改动为 Sub-Store 独立 HTTPS 网页后台、旧入口协议预选和轻量续接。最终摘要以本目录的 SHA256SUMS 和验收记录为准。
- Sub-Store 可随智能部署配置，也可从 **05 → 10** 启用。只面向本机受管实例，使用可信证书和独立密码。来源白名单可选，SSH 作为备用。真实公网验收包含浏览器登录及维护、非授权来源拒绝、公开 CA 首签及实际续期，详细清单见 README。

- 上游定向升级改为固定 S-UI 1.6.9 / sing-box 1.14.6，使用官方 Linux amd64 发布资产。已在既有 Debian 13 隔离机通过迁移、原生 HTTPS、节点 ID／客户端关联／订阅地址保持、旧数据库和程序回退。交互升级命令复用缓存包并返回中文菜单。
- 网页订阅采用本次固定官方前端的二维码复制入口，无需另建后台。Open-Box 独立 App 通用订阅直导缺少官方确认，用户设备待验。Sub-Store 继续沿用现有固定版本。
- V1.1 新版上游最后验证包含 WebSocket、NaiveProxy、AnyTLS 真实转发、HTTP 内容格式和原生 HTTPS 测试证书重载。浏览器剪贴板实点、Open-Box 及其他手机客户端、公开 CA 仍需授权设备复验，此项描述上游回归阶段。

- 此轮完成协议自由选择、失败后按协议续接、按实际节点计数，以及原生 S-UI 公网 IPv4 HTTPS 后台。域名和 IP SAN 均有隔离登录、防爆破及回滚证据，IP 测试证书续期已验证实际重载。既有 Nginx 双层、白名单和 SSH 入口保留。
- Snell 核查按固定版本结束。官方 ClashMeta 转换跳过 Snell，既有 JSON 条目证据保留；本地冻结版本维持十种域名组合，历史 13+1 限制见需求表。
- 本轮发布仅限固定 v1.1.0 与对应资产。后续实机验收需在获准环境完成公开 CA、实际续期、云端入口及设备客户端验证。

- 续接改动已写入智能向导、阶段标记、后台、菜单、备份及升级。选择 HTTPS 后台的便捷、严格或仅 SSH 模式。附加入口、Sub-Store、BBR、SSH Fail2ban、默认拒绝按结果分别续接；自动回环授权成功时省略 Token 指引。
- 既有 Debian 隔离机实测便捷模式的非白名单来源和两级认证、登录 HTTP 429、API 隔离和重载，以及轻量部署在无原生订阅时使用独立可信 IP 测试证书。公网 CA、端口可达性及真实 Cloudflare 控制面仍待授权验收。
- 智能新机七节点通过真实 S-UI API 和 HTTPS 订阅验收。VLESS Reality gRPC、Trojan WebSocket 通过实际隔离客户端连接，纳入完整域名方案。Snell 真实 API 和 JSON 有证据，官方 Clash/Mihomo 路径未通过，后续保留为上游兼容限制。
- 交互式升级、同内容数据库备份复用、自动安装 Nginx 后域名 HTTPS 后台独立启动均有定向证据。公网 Cloudflare、命名 Tunnel、公开 CA 与 Shadowrocket UDP 保留在授权验收范围。

- 继承已发布 v1.0.0 的脚本与原回滚历史。脚本状态格式仍为 1.0，CLI 版本标识为 1.1.0，此条为上游升级前的历史阶段。
- 修改内容包括智能直连计划及断点、DNS 重试与复用、编号候选检查、空 nft 链识别、端口自动分配、授权后的 TLS 目标检查、既有节点名兼容、BBR / Fail2ban、二维码、SSH 安全回退入口及轻量 HTTPS 诊断。
- 上述条目保留前轮证据，最终差异和当前边界以本节首三项为准。

## V1.0 历史交付

2026-11-29，V1.0 本地功能范围冻结，准备获授权的 VPS 试装。起点为 `.viazen-lab/baseline-485d49d` 中的八文件，原脚本 SHA-256 为 `485d49d7c0223ccadb654135149a9f5bd2e65f1ac084d0adb6fdd4ae3140979b`。本次修改及隔离测试均在 ViaZen 项目和专用实验目录完成。正式发布包只取本目录八个文件。

轻量 IP 向导、原地升级、四系统证书客户端、后台改密与重置、项目恢复包、同机 IP 桥接、远程聚合配置和端口同步已有隔离证据。各系统的实际范围见 [系统兼容验收](OS_COMPATIBILITY.md)，新增需求与原 48 节逐项对照见 [需求对照](REQUIREMENTS.md)。

下一阶段需单独指定试装机器及授权域名。先做快照，验证第二个 SSH 会话，再测试云安全组、可信 CA 首签和续期、真实 CDN/Tunnel、手机与家庭 Wi-Fi、旧订阅刷新和恢复。试装失败时保留终端和快照，按备份版本核对数据库、证书和规则。此段为历史交付记录。v1.0.0 作为历史公开版本保留。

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
