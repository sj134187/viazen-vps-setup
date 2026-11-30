# ViaZen VPS Setup 验收记录

## V1.1.1 干净 Debian 13 新装验收

- **环境与入口**：现有 Debian 13.8 x86_64 基础镜像的全新 QEMU 写入层，1 vCPU／1 GiB。镜像与留存官方 SHA-512 相符。测试开始前没有 ViaZen 状态或 S-UI。通过真实 `bash viazen.sh` → **01 → 完整或高级自定义 → 灰云直连 → 全部兼容**。使用固定 S-UI 安装缓存、隔离 DNS、导入测试 CA 证书和官方 apt 软件源。安装依赖及官方初始化后，测试驱动漏答首个端口提示，随后通过同一脚本菜单 01 从原状态续接。过程没有手工改动面板配置、创建节点或重新安装。
- **初始化与全局配置**：S-UI 1.6.9／sing-box 1.14.6 自动启动并通过回环初始账号进入官方 API。面板与生成的核心配置一致：一个 Direct 出站，默认出口未显式设置，Endpoint／服务为空，原有 sniff 和 hijack-dns，空的显式 DNS 服务器和规则，未强制网卡。通过客户端访问受控 HTTPS 域名，并在 WS 代理上得到真实 TCP DNS 查询响应。保留官方默认配置。
- **节点和安全**：24401–24410 共十个启用入站。一个启用用户关联全部入站；两个 TLS 模板的引用数分别为 7 和 2，SS2022 无 TLS 引用。核对入站回读、证书、身份、TLS／Reality、WS/gRPC、公布地址、节点监听及已加载的 nftables。两个 Reality 组合均在实际提示中使用授权测试目标的 `域名:443` 输入。
- **逐节点连接**：同机独立网络命名空间使用现有 Linux sing-box 1.14.5，逐个读取官方远程 JSON 对应出站并实际访问受控 HTTPS。Hysteria2、TUIC、Reality Vision、AnyTLS、Naive HTTP/2、SS2022、VLESS WS、Trojan TCP、Trojan WS、Reality gRPC 均通过。验证采用真实 TLS 和认证，未测公网速度。
- **订阅**：通过受信 HTTPS 读取并检查普通 URI/Base64、Mihomo YAML、完整 sing-box JSON 和 Happ。完整 JSON 通过 Linux sing-box 配置检查。Sub-Store 的多来源、Mihomo Provider、私密集合和安全隔离沿用有效历史证据。
- **可用附加入口**：在同一隔离机通过 **04 → 3** 启用独立域名原生 HTTPS 管理。可信证书、未授权 API 拒绝及回环管理员认证通过，原十节点、用户和订阅 URL 均保持。已安装脚本与本地冻结候选逐字节一致。
- **失败续接**：独立定向用例覆盖 DNS 首次不匹配后恢复、达到等待上限、共享证书暂停且已选节点保留，以及完整向导附加入口失败后原直连可用并确能续接。未写入真实 DNS。

真实 Cloudflare CDN／Tunnel、公开 CA 签发及续期、生产 Sub-Store、v2rayNG／Open-Box／Happ 的具体设备导入和外网实测仍待验收。

## 2026-11-30 · V1.1.1 遗留问题定向验收

- 复用既有 Debian 13／S-UI 1.6.9 隔离机，只读核对 11 个受管入站的 TLS、认证、传输、公布地址与官方 URI 及 sing-box JSON。实际可信 HTTPS 返回 12 条合法 URI，8 条使用 v2rayNG 常见候选类型。历史 Snell 实验入站明确标记为范围外。
- 在内存修改已读入的 Reality 模板或导出值。错误公钥、Short ID、跳过证书验证及导出 UUID 不匹配均被拒。实际模板通过 OpenSSL X25519 公私配对检查。没有写入面板。
- 使用同一受信隔离 HTTPS 端点验证读取完整订阅正文。测试样本也覆盖无效 VLESS、空正文、坏端口、缺少认证、HTML、JSON、缓存命中和超限正文，均拒绝。
- 复用独立手工填写字段并提交官方 API 的既有 VLESS WS 样本及其实际 Mihomo 输出。对照 TLS 模板引用、UUID、用户关联、WS 路径及公布地址；确认 WS 无 Vision，监听地址与公布地址可独立。样本的原生输出和隔离客户端转发沿用历史证据。此处没有重新用浏览器手建节点或重跑连接。
- 固定前端核对 S-UI 普通／Clash／JSON 复制、扫码专用载荷，以及 Sub-Store 来源及分享复制。API 样本通过 HTTP 403、HTTP 200 业务失败和敏感字段屏蔽检查。候选测试覆盖域名、端口 443、多选及具体失败原因；未探测真实 Reality 目标。
- 生产 VPS、Cloudflare、网页剪贴板与用户端导入、连接、测速均待实机验收。

## 2026-11-30 · V1.1.1 定向验收

| 项目 | 结果和证据 |
| --- | --- |
| S-UI 原生参数 | Debian 13 既有 S-UI 1.6.9／sing-box 1.14.6 隔离机，用官方 API 回读 VLESS 的 `tls_id`、`addrs` 及 S-UI 生成的 `out_json`。未新建节点 |
| v2rayNG、sing-box、Happ | 同机实际受信 HTTPS。v2rayNG User-Agent 收到 12 条 URI，其中 8 条使用常见类型；显式 sing-box JSON 有出站，Happ 正文可 Base64 解码。无新手机导入、实际代理或延迟证据（L4） |
| Sub-Store | Ubuntu 26.04 官方服务的 systemd PID、回环监听和实际 API 通过。保持实际 PID 和 API、仅在检查输入替换显示名为 MainThread 后仍通过 |
| 证书访问 | Ubuntu 26.04 的专用临时证书目录从 0700 修正为 0750，文件为 0640；实际 S-UI 服务用户可读，其他测试用户对私钥不可读 |
| 橙云 DNS | 定向模拟本机滞后、公共结果成功及公共结果分歧。实际隔离 HTTPS 验证固定连接地址时仍按域名校验 TLS。未调用真实 Cloudflare DNS 或公网边缘 |
| 交互与备份 | 脚本化检查通过，覆盖域名输入、混合 URI 解析、拒绝 HTML/JSON、单协议失败后继续其他已选协议以及一次批次备份 |

继承下方同配置路径的历史实连证据。包括 Reality Vision、Reality gRPC、VLESS WS、Trojan TCP/WS、HY2、TUIC、AnyTLS、SS2022 与 Naive HTTP/2 的代表性隔离转发。未重跑四系统矩阵。本轮没有重现生产 VPS 的 v2rayNG `-1ms` 或 Open-Box 导入故障。

## 2026-11-30 · V1.1.0 发布定向验收

- 复用 Ubuntu 26.04 隔离机与正式 Sub-Store。默认密码模式使用实验 CA 签发的 IP SAN，第二来源持有效密码访问成功。网页和管理 API 拒绝未认证请求，异源写入被拒，同源 API 写入后从官方数据读回并清理。并发未认证请求实际触发 HTTP 429。
- 严格模式使用实验 DNS SAN，第二来源持有效密码仍被拒。检测到已应用的 nftables 规则。两种模式均通过实际 Nginx 重载与关闭复验，回环 API 继续由官方服务提供。
- 向导采用本地模拟验证三种选择、端口冲突、仅为指定名称生成灰云 A 记录、无域名路径不调用 DNS，以及证书步骤失败后的续接。没有实际调用 Cloudflare。真实公网浏览器、公开 CA 与续期继续列为实机验收。

## 2026-11-30 · V1.1.0 冻结版定向检查

- Bash 语法、ShellCheck、内嵌 Python 编译及 README 固定版命令的内外两层 Bash 语法通过。启动命令仅做语法检查。
- 用脚本化输入验证推荐、轻量、完整和自定义方案的默认与自选路径。高级无证书模式可仅选 SS2022 并保留选择数量，拒绝不兼容的 HY2；模拟部分节点完成后，从菜单续接原协议计划，未提前要求签发证书。这些是选择与续接逻辑回归。
- 既有 Ubuntu 26.04 隔离机使用测试 CA 和固定官方 Sub-Store，分别验证独立灰云域名和公网 IP 配置的 DNS SAN、IP SAN、Nginx 实际 TLS、官方页面和管理 API。域名由隔离机的本地解析模拟。未认证及错误密码请求返回 401，未授权来源与异源写入返回 403。认证后的同源请求通过官方 API 新增测试来源，并从官方数据回读后清理。检查已应用的 nftables 规则，同步验证 Nginx 重载及关闭管理入口后回环 API 保留。
- 浏览器手动流程、真实公网可达性、公开 CA 首签和续期、真实 Cloudflare 及客户端设备仍待授权验收。未重跑四系统全量矩阵。下列较早记录按各自版本保留。

## 2026-11-30 · 官方 S-UI 1.6.9 上游回归

- GitHub 发行资产与官方 SHA256SUMS 的 Linux amd64 值一致。实际解包后验证 S-UI 1.6.9、内置 sing-box 1.14.6。Debian 13 隔离机从 S-UI 1.6.8 迁移，已有节点 ID、客户端关联、私密订阅 URL 和 ViaZen 状态字节保持一致。回退旧程序及数据库后官方 HTTPS API 仍可认证，随后验证带固定包路径的交互式升级回到中文菜单。
- 实际 S-UI HTTPS 认证 API 返回前端使用的公共订阅基址及官方单节点 URI。用合成 User-Agent 读取 Shadowrocket 默认 Base64、Clash Verge YAML、sing-box JSON 和显式 Happ 输出。样本均为 HTTP 200、无重定向、Content-Type 为 text/plain，并包含 no-store；验证了解码与实际配置字段。固定前端源码能确认点击二维码的复制事件及各二维码载荷，浏览器剪贴板实点与手机扫码仍待设备验证。
- Mihomo 输出保留 WebSocket 小写 Host 对应值及自定义头。Linux sing-box 1.14.5 使用实际订阅生成的 WebSocket、NaiveProxy、AnyTLS 出站配置，分别通过核心校验并向独立隔离网络实际转发。测试日志及终端仅记录结果。
- 模拟签发后的真实证书写入和 S-UI 服务重启通过。HTTPS 后台提供了新测试证书，认证 API 和原有订阅继续工作。公开 CA 和周期续期仍待公网验收。
- 核对 Open-Box 官方客户端说明及发行记录。独立 App 的官方路径使用路由器面板的专用配置和配对码，未用真实 Android、桌面 App 或路由器做导入测试。当前证据无法归因用户实机的四种导入失败。

官方资料见 [S-UI 发布](https://github.com/alireza0/s-ui/releases/tag/v1.6.9)、[资产校验](https://github.com/alireza0/s-ui/releases/expanded_assets/v1.6.9)、[固定前端](https://github.com/alireza0/s-ui-frontend/blob/ca50f6959b2c361ed382e15734622d670bee5093/src/layouts/modals/QrCode.vue)、[Open-Box 客户端](https://github.com/liandu2024/Open-Box#客户端)。

## 2026-11-30 · V1.1.0 最终定向验收

- 复用两台 Debian 13 隔离机，分别验证独立域名和独立 IP SAN 原生管理。启用阶段验证官方 HTTPS 和未授权 API 拒绝。正确密码进入、错误密码拒绝；从合成直连来源故意连续输错 10 次后，该来源的正确密码仍被临时拒绝，更改转发地址头无影响，另一来源仍能登录。域名切换期间原 HTTPS 订阅可读。两机均实际切回回环，新旧节点计划一致。
- 独立原生 IP 后台续期以测试 CA 和离线签发替身驱动。S-UI 实际重启并提供新的测试证书，维护 API 继续通过可信 HTTPS 验证和认证。
- 协议选择测试覆盖默认七种、完整十种、多个节点、无域名不输入 Cloudflare Token、未选 Reality 不询问目标。官方 API 回归中，新增 Reality 因所选目标不能解析而保留为未完成；同计划的 VLESS WebSocket 成功新增并出现在 HTTPS 订阅，旧入站 ID 全部保留。
- Snell 定向回看固定版官方转换分支。ClashMeta 生成器跳过 Snell，URI 导出也缺少对应分支。前一轮已有实际入站监听和 JSON 条目，缺少可交付的官方订阅和客户端连接证据，此轮结束该项接入。[固定版官方 ClashMeta 转换](https://github.com/alireza0/s-ui/blob/v1.6.8/sub/clashService.go) · [固定版官方链接生成](https://github.com/alireza0/s-ui/blob/v1.6.8/util/genLink.go)
- 四系统历史测试继续继承。本轮公网待测包括真实 CA 签发与周期续期、实际 Cloudflare/CDN/Tunnel、云安全组及 Shadowrocket UDP。

## 2026-11-30 · V1.1 定向检查

- 智能七节点新机集成验收使用同一官方 Debian 13 基础镜像的新隔离盘。合成 DNS、授权的隔离 Reality 目标及测试 CA 下，从空白安装完成官方 S-UI、回环授权、服务重启、七入站与 HTTPS 订阅。官方 API 回读七入站，HTTPS JSON 包含七节点，Reality 使用 Vision。拒绝确认默认拒绝后，待处理防护仍可从菜单继续。既有 Reality 数据转发证据沿用。
- 在既有 Debian 隔离机验证 HTTPS 后台。便捷模式使用可信 IP SAN 和既有原生证书，非白名单来源无外层密码返回 401、输入外层密码到达登录页、连续登录请求出现 429、直接 Token API 返回 404，Nginx 重载成功。严格模式在关闭原生 HTTPS 订阅的测试状态下使用独立可信 IP 证书，非白名单来源持有效外层凭据仍返回 403。
- 同机定向增加 Trojan WebSocket 与 VLESS Reality gRPC。官方 API 创建后读到实际 HTTPS JSON，Linux sing-box 1.14.5 校验配置并经两节点分别访问隔离网络。Snell v5 试验实际创建并监听，官方 JSON 有节点，Clash/Mihomo 节点输出检查未通过，暂未纳入正式脚本。
- 从缺少 Nginx 的 Debian 13 测试环境按需安装系统 Nginx，默认站点保持关闭，域名 HTTPS 管理独立服务通过 TLS 验证。官方数据库连续备份命中相同字节及状态，复用已有备份路径。
- 本地隔离机的 V1.0 系列维护入口经交互式驱动升级，已读回原 HTTPS 订阅并用真实终端进入 11 组中文菜单。升级前后应用状态文件、nftables 配置和证书字节一致。
- 智能附加入口的分阶段调用和 Token 复用通过替身测试。已完成项不会再次创建，Sub-Store、Fail2ban 和默认拒绝未完成时保留计划。未调用实际 Cloudflare、Named Tunnel 或公开 CA。
- HY2 可选带宽使用实际官方 API 创建并回读。服务器填写上行 80、下行 10 Mbps 时，订阅客户端实际返回上行 10、下行 80 Mbps。既有默认自适应节点继续保留。

- Debian 13 复用既有隔离机和官方组件。先更新过期门槛内的合成证书，再用官方 S-UI API 新建一个 Reality 入站，验证原入站 ID 保留、真实受信 HTTPS 订阅回读、新 Reality 握手及经客户端向隔离网络实际转发。
- 同机验证现有 HTTPS 订阅可读、错误凭据拒绝、两种 IP 链接可读取及运行中节点与 nftables 同步。模拟测试覆盖空规则与实际规则的分类、Cloudflare 拒绝后重试、编号冲突、端口冲突及升级入口的重复执行。
- 使用新接入的 S-UI 官方回环会话复测一次 Reality 追加及真实业务转发。无需人工 Token，既有入站 ID 保留。完整智能初装的首次 S-UI 重启、生产签发和全部七节点仍需走一次完整流程。
- HY2/TUIC 新增本机检查可输出 UDP 监听、订阅配置中的 TLS 名和认证字段是否齐全，不打印认证值。真实云安全组、Shadowrocket UDP 握手/测速以及 NaiveProxy 的实机延迟暂无新证据。
- 各系统上一版未受影响的历史测试继续保留。V1.1 没有重跑四系统全量，也没有执行真实 VPS 安装或公开发布。

## 2026-11-29 冻结前定向验收

| 实测项目 | 观察结果 |
| --- | --- |
| 无域名轻量 → 完整 | 干净 Debian 13，1 核、1 GiB。真实中文终端选择 01 → 7，登录官方面板获取 Token，创建 Reality 和 SS2022。读取两个官方 URI，从独立网络访问明文订阅失败。随后导入受信测试 IP 证书，增加 Trojan；保留原节点、端口及订阅身份，并实际读取 HTTPS JSON。此次升级使用本地测试 CA |
| 系统与证书工具 | Debian 12、Debian 13、Ubuntu 24.04、Ubuntu 26.04 各自实际运行官方 Snap Certbot 5.10.0，逐机检查版本和 IP/证书配置选项。Ubuntu 24.04 测试盘原先仅剩 109 MiB，扩容后安装成功。未向公开 CA 提交订单 |
| 真实续期调度 | Debian 13 临时测试机的 systemd 定时器实际触发 ViaZen 的续期命令，使用隔离的空操作签发客户端和有效测试证书，原 HTTPS 订阅继续工作。此前的测试 CA 轮换覆盖证书替换、实际重启、错误证书和保留有效配置 |
| 账户与配置恢复包 | 四台分别调用官方 CLI 和回环 API 完成密码重置，并用新密码登录改回原测试密码。四台写出的恢复包均为 0600、散列匹配，已检查数据库及项目文件；有 Sub-Store 的系统也检查来源与集合导出。跨机整包恢复尚无实测 |
| 旧节点与端口 | 四台分别回读真实 TLS 订阅、拒绝错误订阅凭据，调用官方 API 并同步实际 nft 规则。真实协议数据转发及低内存数据来自本文件后续各系统基线记录 |
| IP 管理入口 | Debian 13 独立 IP HTTPS 后台使用测试 CA 的可信 IP SAN。无外层凭据返回 401，合法来源与外层密码取得官方登录页，其他来源持正确密码仍返回 403。随后关闭独立入口 |
| 同机聚合 | Debian 13 系统未预装合适的 Node。实际使用专用 Node 24.22.3、Sub-Store 2.44.31 和发行版 Caddy 2.6.2；独立动态非 root 服务使用 systemd 凭据。以聚合 UID 通过 IP-SAN HTTPS 下载返回 200，正常转换至少七条节点。管理路径和附加查询被桥接拒绝 |
| 完整远程配置 | Ubuntu 26.04 官方 Sub-Store → 私密 Nginx HTTPS。下载的完整 sing-box 配置由 Linux sing-box 1.14.5 校验通过。另取原始完整 Mihomo 配置及其 Provider，用本机 Mihomo 做配置检查通过。不同客户端原生设备导入仍待验 |
| 批量输入 | 对真实官方 Sub-Store 使用 Linux 伪终端粘贴多行和 Base64。确认凭据未回显、完全相同的 URI 只存一次、格式错误的来源未写入。已实际回读官方数据并清理合成来源 |
| SSH 防护 | 四种系统分别实际启用系统 Fail2ban 的 sshd jail，对文档保留地址执行一次测试封禁，核对地址进入项目 nft 集合，再单地址解封。原 SSH 通道可继续操作。测试未对真实账号发起密码猜测 |
| 本轮重启 | Debian 12、Debian 13、Ubuntu 24.04 与 Ubuntu 26.04 分别从重启后的新 SSH 会话复查。Fail2ban、S-UI 和 ViaZen 防护均运行，私密 HTTPS 订阅可读，错误凭据被拒绝，端口同步通过。Debian 13 的 IP 桥接在重启后仍可从官方 Sub-Store 取回至少七个节点 |
| 聚合回源限制 | Ubuntu 26.04 的真实 Nginx 使用合成来源清单，URI、完整 Mihomo 和完整 sing-box 三种下载均对授权来源返回 200、其他来源返回 403。此次测试替代了 Cloudflare 控制面，实际橙云仍待公网验收 |
| 本地发布检查 | Bash 语法、ShellCheck 及内嵌 Python 编译通过。交付目录仅含八个规定文件，清单覆盖脚本及六份文档 |

公开发行风险核对包括固定发行件校验及上游公告。sing-box 的历史 SOCKS 认证公告影响版本早于本项目固定核心。Sub-Store 的管理端保持回环，私密下载仅开放集合的固定路径。依赖全量漏洞扫描、第三方客户端供应链审计和生产安全保证均不在此次证据内。[sing-box 公告](https://github.com/SagerNet/sing-box/security/advisories/GHSA-r5hm-mp3j-285g) · [S-UI 公告](https://github.com/alireza0/s-ui/security/advisories) · [Sub-Store 发行记录](https://github.com/sub-store-org/Sub-Store/releases/tag/2.38.0) · [前端公告](https://github.com/sub-store-org/Sub-Store-Front-End/security/advisories)

公网待验包括真实 HTTP-01、DNS-01、短期 IP 证书续期、云安全组、橙云缓存与回源、Named Tunnel、家庭 Wi-Fi 及移动网络。客户端待验包括 iOS、Android 和各应用的导入、刷新、DNS、IPv6 与断线行为。

## 四系统及统一端口验收

四台隔离虚拟机均为官方 x86_64 镜像、1 vCPU、1024 MiB。每台独立执行中文向导、官方二进制启动、真实面板登录和 API 授权，创建 VLESS WebSocket + TLS、Shadowsocks 2022，使用可信实验 CA 从 S-UI 获取远程 HTTPS 配置。详细系统及资源记录见 [OS_COMPATIBILITY.md](OS_COMPATIBILITY.md)。

| 专项 | 实际结果 |
| --- | --- |
| Debian 12 路径 | 镜像起初未装 nftables。从本系统仓库安装 v1.0.6，实际挂载规则并重启。新 SSH、保护服务及订阅恢复。 |
| Debian 13 无域名路径 | 向导使用公网 IP 形式、可信 IP SAN、真实节点和 HTTPS 订阅。错误 IP SAN 被拒绝。重启后实际 SSH 与订阅恢复。隔离地址及测试 CA 均不用于生产。 |
| 无域名追加域名节点 | 在同一 Debian 13 IP 安装增加受信域名 WSS，第二隔离网络实际完成新域名 TLS；旧 IP 私密 HTTPS 地址逐字保持并同时包含既有与新节点。 |
| Ubuntu 24.04 路径 | 真实固定包、API、受信订阅、协议回归和重启均通过。 |
| Ubuntu 26.04 路径 | 首次启动只有约 300 MiB 可用磁盘，预检查正确停止。将隔离虚拟磁盘扩至 8 GiB 后再次部署。Python 3.14.4、systemd 259.9 和 nftables 1.1.6 下，启用默认拒绝后重启，新 SSH、规则、S-UI 和 HTTPS 均正常。 |
| 协议与批量 | 灰云形态的 Debian 12、Ubuntu 24.04、Ubuntu 26.04 各自通过八种真实协议连接。Debian 13 的无域名形态通过七种兼容节点连接。每台用官方 API 追加，再次执行保留原入站 ID，对照实际 HTTPS 配置并通过 sing-box 向第二隔离网络真实转发。 |
| 默认拒绝和 Webroot | 四台实际应用 nftables 并重载。第二隔离网络验证 SSH 与订阅端口可达，管理与无关端口不可达。HTTP-01 临时 TCP 80 放行时无关监听仍挡住，恢复后实际在监听的 TCP 80 再次被挡。IP 和域名 Webroot 在实际 HTTP 服务验证，探针已清理，拒绝普通账号可写目录。 |
| BBR/fq | 四台分别使用原生模块实际启用 BBR/fq，验证持久配置写入并精确恢复初始设置。测试未测外部吞吐和 QUIC。 |
| 端口同步 | Debian 13 实际经官方 API 改 S-UI 入站。旧 TCP 端口被其他进程占用时，拒绝变更规则。该进程退出后，同步新 TCP 并仅关闭旧 TCP，保留 UDP 入站及 HTTPS，禁止手工关 SSH。Debian 12 另测试仅授权 UDP、备份校验、已改用途的端口拒绝恢复及正确恢复。 |
| 同机聚合 | Debian 13 上官方 Sub-Store 实际读取同机 HTTPS 限定桥接，常规内部目标仍受限。两个集合真实 HTTPS 并行可取，轮换其中一个地址只使自身旧地址失效。三条粘贴 URI 中一条重复，官方 API 实际输出两个不同节点。Ubuntu 26.04 的 1 GiB 镜像也实际安装 Node.js 和官方 Sub-Store，修正桥接和 API 冷启动就绪检查后，同机 S-UI HTTPS 来源首次与重启后回读均通过。 |
| 安全续期 | Ubuntu 24.04 将实验 CA 的新证书经新续期流程换入，真实重启 S-UI 后订阅可用；随后提供无效证书，旧有效证书继续服务。此试验未访问公开 ACME。 |
| ACME 客户端 | 四台分别从原生仓库安装 Certbot、Cloudflare DNS 插件，实际加载 standalone、webroot 和 DNS 插件。各仓库的 Certbot 版本均未达到 IP 证书门槛，因此 IP 申请要另用通过能力检查的可信客户端。 |
| 未进行的公网验收 | 公开 CA 签发、证书续期计时器对公开 CA 的实际触发、Snap 安装、实际 Cloudflare DNS-01、真实橙云和 Named Tunnel 尚未验收。 |

四系统目前只达到部分兼容。要达成正式完整验收，仍需分别覆盖所有可选组件与维护路径，并取得公网、移动网络及真实客户端证据。

交付脚本通过 Bash 语法、ShellCheck、内嵌 Python 编译与文件完整性校验。

## 前一轮整改回归

| 项目 | 证据 | 结果或边界 |
| --- | --- | --- |
| 旧 Debian 安装 | 真机隔离回归 | 原订阅 URL 与管理隔离不变。实际防火墙重载、低权限出口限制和官方备份通过。新增 Trojan 后回读确认原凭据、既有入站和订阅标识未变 |
| Ubuntu 24.04 / 1 GiB | 官方镜像虚拟机 | 真实 24.04.5、配置内存 1024 MiB、CPU 1 核。自动识别实际 inactive 的 UFW 后，无需停用它。固定 S-UI 安装、中文连续向导、后台一次授权、批量 VLESS WS 与 Trojan、独立可信 HTTPS 订阅通过 |
| 可选入口失败隔离 | 真机隔离回归 | 首次公开网段读取出现异常，可选 CDN 停止，直连节点和订阅仍在。后续使用公开 API 地址表，从维护菜单对应实现启用 CDN，保持直连和原订阅 URL |
| CDN 回源 | 真机隔离与合成来源网络 | 实际官方 S-UI 回源 TLS，订阅含 CDN 节点独立域名及端口。第二网络模拟官方范围的地址能连接，范围外地址被拦。没有真实 Cloudflare 账户或公网边缘验证 |
| Named Tunnel | 源码、逻辑用例 | 独立监听、外部 443、CNAME 规划、严格 SNI 和预配连接器核对。未使用真实 Cloudflare Tunnel 或验证实际边缘流量 |
| DNS 记录操作 | 合成 API | 验证 A / CNAME 灰橙计划、AAAA 冲突、已存在规则、只读路径、失败回滚新增及业务域名阻断。无真实写入 |
| Sub-Store 本体和聚合 | 真机隔离回归 | Debian 低权限实际安装固定前后端、写入和读取官方 API 的两条独立来源、合并、真实重名编号、JSON / URI / V2Ray Base64 / ClashMeta 非空。已验证 Node 服务访问本机管理端口被拦、Nginx 可信 HTTPS、精确私密下载及拒绝附加查询和管理路径。更早的官方回环证据还覆盖两个合成远程来源 |
| 聚合远程格式 | 独立隔离网络 | 从另一个网段实际下载四个可信 HTTPS 端点。纯 URI、Base64 解码相等、Mihomo Provider YAML 容器和 Sub-Store 节点 JSON 均验证。V2Ray Base64 仅代表上游格式，未开 Xray/V2Ray 客户端做连接 |
| 独立 HTTPS 管理 | 真机隔离回归 | Nginx 和 S-UI 实际启动，未提供外层凭据返回 401，正确凭据进入 S-UI 登录页。第二网段不在白名单，返回 403。原 SSH 隧道配置保持。未开公网 |
| Trojan 与 NaiveProxy HTTP/2 | 真机隔离转发 | Ubuntu 上从真实 S-UI HTTPS 订阅读出两协议配置，以 Linux sing-box 1.14.5 及系统信任的实验 CA 实际代理到另一网络，正确连接并拒绝错误认证。无需用不安全参数跳过证书验证。公开签发证书和 NaiveProxy 原生客户端未验收 |
| 默认拒绝 | 真机隔离回归 | Ubuntu 检测实际 SSH 22，试用、应用 nft 且有独立回退定时器。实际重启后新 SSH 会话可连接，S-UI、规则和受信订阅均正常 |
| BBR 持久化和恢复 | 真机隔离回归 | Ubuntu 实际从 cubic / fq_codel 切换到 BBR / fq，核对独立开机配置文件，恢复原系统参数。真实网络提速未测试 |
| 部署模式 | 逻辑回归 | 推荐 7 种、全部兼容 8 种，Ubuntu 真实客户端验证新加的 Trojan 以及 Naive HTTP/2 |
| 外部设备和发布 | 未测试 | 没有真实 Cloudflare DNS/ACME、公网或跨运营商下载、iOS、Android、Xray/V2Ray 客户端、路由器、家庭 Wi-Fi 测试。没有 GitHub 正式发布 |

## 上一候选版基线验收

开发验收记录日期为 2026-11-28。全部运行测试都使用本地临时环境及测试凭据。生产 VPS、实际域名账户、OpenClash 和其他用户设备均不在本轮权限内。

| 项目 | 证据和结论 |
| --- | --- |
| Suoha 参考基线 | 本地 SHA-256 `5aac1887a57e3fe8e54d05fe4cba6335ba04dd1fe53955f4409814d4f0077d4a`。原版本未改动 |
| 上游版本和完整性 | S-UI v1.6.8 amd64 包与 GitHub 官方 SHA-256 `5b093f3835c0fa816b85e750d63305980cfaf8834a5c6bd531d238e96d56c096` 一致。上游关联 sing-box v1.14.4。Sub-Store 后端 2.44.31 发布 JS 与 GitHub 官方 SHA-256 `263e7709692908a87c98736b5bcbc1e9f22c690c51c97b2824474c47f63bd048` 一致 |
| 许可证和安全公告 | 固定源码的 S-UI 为 GPL-3.0，Sub-Store 后端 AGPL-3.0、前端 GPL-3.0。审查时两个主要仓库暂无正式发布的安全公告。Sub-Store 有公开项目安全风险报告，部署须单独验证访问隔离，暂无公网自动安装。依赖的完整漏洞扫描待补齐 |
| 官方 Debian 隔离安装 | Debian 13 x86_64、systemd 257，官方指定版本安装程序完成。初始管理员、实际面板和订阅监听、开启系统服务均已验证 |
| S-UI API | 在官方 Web 登录授权流程创建临时 Token。错误和缺失 Token 被业务层拒绝，认证后读取设置、创建 TLS 和客户端、七种入站、回读关联，批量追加保留了手工 WebSocket 路径。核心及面板重启后复查通过 |
| 官方 HTTPS 订阅 | 独立 HTTPS 订阅端口使用实验 CA。验证链和域名，错误信任被拒绝，错误秘密标识被拒绝，管理 API 未出现在订阅监听端口。验证 `no-store`、URI/Base64、sing-box JSON、Clash YAML 和基于 User-Agent 识别。新增后旧 URL 包含新入站 |
| 真实客户端回环 | 用实际 Linux sing-box 1.14.5 和受控目标，VLESS WS、Hysteria2、TUIC、AnyTLS、SS2022、VLESS Reality Vision 实际转发成功，全部实测拒绝错误认证。完整官方 JSON 通过 sing-box 配置检查。官方 YAML 通过 Windows Mihomo 1.19.34 配置检查 |
| NaiveProxy | 官方入站和分享 URI 实际生成。实际 sing-box 客户端显式加入实验 CA 后，HTTP/2、HTTP/3 均完成代理连接并拒绝错误密码。仅有官方自签公钥参数时 HTTP/2 未连通。NaiveProxy 原生客户端、公网信任链和跨设备待验证，ViaZen 菜单仅开放 HTTP/2 实验选项 |
| Sub-Store | Windows Node 24 实际运行官方 2.44.31 后端并在回环加载已校验的 2.34.5 官方网页。获取两个合成测试源，创建更新集合，合并独立 URI。JSON、ClashMeta 和 URI 均包含三类对象。未带或已撤销分享凭据被拒绝，未配置的管理路径不可达。真实管理身份认证、来源访问边界和公网隔离待验收 |
| 真实公网及生产变更 | 未测试 HTTP-01、DNS-01、自动签发续期、实际 Cloudflare 账户/记录、跨运营商、公网端口和手机/路由器。未发布 GitHub |

上游核对入口见 [S-UI 安全政策](https://github.com/alireza0/s-ui/security)、[S-UI 安装包](https://github.com/alireza0/s-ui/releases/expanded_assets/v1.6.8)、[S-UI API](https://github.com/alireza0/s-ui/wiki/API-Documentation)、[Sub-Store 固定安装包](https://github.com/sub-store-org/Sub-Store/releases/expanded_assets/2.44.31) 和 [Sub-Store 安全公告](https://github.com/sub-store-org/Sub-Store/security/advisories)。

## ViaZen 独立入口回归

| 验收 | 实际结果 |
| --- | --- |
| 全新 Debian 13 / x86_64 | 1.5 GiB 测试机，实际中文终端安装固定官方组件并启动受保护面板。首次安装期间发现目录权限问题，已在新磁盘复验 |
| 批量新增与订阅 | 窄伪终端实际输入确认证书并批量创建 5 个常规节点。复查真实 HTTPS、授权失败、证书身份、缓存、客户端关联和三种格式。原组合重跑没有新建节点 |
| 官方备份和恢复 | 低权限服务的官方 Web 备份端点及 ViaZen 备份通过。使用同版本备份恢复，确认临时 WebSocket 修改回到原值，并复查受信 HTTPS |
| 系统防护 | 实际 nftables 重载通过，S-UI 运行用户对私有回环目的的主动访问被拒绝。隔离机重启后从第二网络可访问 HTTPS 订阅，管理端口无法连接。云防火墙和公网未测试 |
| 证书更新 | 使用验证环境测试 CA 触发续期钩子并实际重启校验，合法新证书换入，无效证书被拒绝并保留活动证书。Certbot 在线挑战、计时触发和生产 CA 尚未部署 |
| 本地交互 | Bash 语法及内嵌 Python 编译通过，中文窄伪终端经过真实回归。FinalShell、手机、不同公网线路、Ubuntu 和低于 1.5 GiB 的实际部署仍待验证 |

上一轮记录对应灰云开发候选版。整改后的新增证据见本文件首节，生产与公网边界仍需单独验收。
