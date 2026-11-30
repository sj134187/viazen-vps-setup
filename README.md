# ViaZen VPS Setup V1.1.1

## V1.1.1 预发布版（v1.1.1-rc.1）

在交互式 SSH 终端粘贴命令。安装与升级均通过公开 HTTPS 固定下载，并校验已验收的脚本 SHA-256。[预发布页](https://github.com/sj134187/viazen-vps-setup/releases/tag/v1.1.1-rc.1)

**全新 VPS 安装**

```bash
(r=(); if (( EUID )); then r=(sudo --preserve-env=SSH_CONNECTION); fi; "${r[@]}" bash -euc '[[ -t 0 && -t 1 ]] || { echo "请在交互式 SSH 终端运行" >&2; exit 1; }; missing=0; for bin in python3 curl sha256sum ip ss openssl; do command -v "$bin" >/dev/null || missing=1; done; test -s /etc/ssl/certs/ca-certificates.crt || missing=1; if [ "$missing" = 1 ]; then apt-get update && apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends python3 curl ca-certificates coreutils iproute2 openssl || exit 1; fi; umask 077; d=$(mktemp -d /var/tmp/viazen-v1.1.1-rc.1.XXXXXXXX); cd "$d"; curl -q -fsSL --proto "=https" --proto-redir "=https" https://github.com/sj134187/viazen-vps-setup/releases/download/v1.1.1-rc.1/viazen.sh -o viazen.sh; printf "%s  viazen.sh\n" d8d91b9ae449b7c49eb1ce1fe1b5666c25ab9c8b50fd7da4ea80d93c3f2e325f | sha256sum -c -; exec bash ./viazen.sh "$@"' viazen)
```

**已有 ViaZen 原地升级**

```bash
(r=(); if (( EUID )); then r=(sudo --preserve-env=SSH_CONNECTION); fi; "${r[@]}" bash -euc '[[ -t 0 && -t 1 ]] || { echo "请在交互式 SSH 终端运行" >&2; exit 1; }; missing=0; for bin in python3 curl sha256sum ip ss openssl; do command -v "$bin" >/dev/null || missing=1; done; test -s /etc/ssl/certs/ca-certificates.crt || missing=1; if [ "$missing" = 1 ]; then apt-get update && apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends python3 curl ca-certificates coreutils iproute2 openssl || exit 1; fi; umask 077; d=$(mktemp -d /var/tmp/viazen-v1.1.1-rc.1.XXXXXXXX); cd "$d"; curl -q -fsSL --proto "=https" --proto-redir "=https" https://github.com/sj134187/viazen-vps-setup/releases/download/v1.1.1-rc.1/viazen.sh -o viazen.sh; printf "%s  viazen.sh\n" d8d91b9ae449b7c49eb1ce1fe1b5666c25ab9c8b50fd7da4ea80d93c3f2e325f | sha256sum -c -; exec bash ./viazen.sh "$@"' viazen upgrade)
```

**打开已安装的维护菜单**

```bash
sudo bash /usr/local/lib/viazen/viazen.sh
```

已用 root 登录时，维护菜单命令可去掉 `sudo`。使用本地交付时，将八个文件置于同一目录，再执行 `sha256sum -c SHA256SUMS && sudo --preserve-env=SSH_CONNECTION bash viazen.sh`。

进入 **01** 后可选智能部署或完整部署。与历史十种域名组合一致的选择为 **完整或高级自定义 → 灰云直连 → 全部兼容**。平台使用现有 DNS、可信证书和原生订阅，附加入口按选择继续。若准备重装 VPS，请先保存一次必要恢复资料，其中包含域名控制权、证书和续期配置、用户与订阅数据、恢复所需凭据，并在受信位置妥善保存。

在本交付目录校验后运行。现有 S-UI 1.6.9／内置 sing-box 1.14.6 的正常安装可进行维护入口增量试装。待处理批次、原订阅异常或面板服务异常时，先完成检查。升级沿用现有节点、用户、订阅秘密和证书，旧维护入口按内容摘要保存一份。已有故障节点可在 **07 → 3** 只读核对。确认差异后，使用官方 S-UI 定向编辑获准的入站或模板。

```bash
sha256sum -c SHA256SUMS && sudo --preserve-env=SSH_CONNECTION bash viazen.sh upgrade
```

从已运行 V1.1.0 且散列与公开冻结版一致的安装回退时，先核对升级输出中的保留文件路径，再执行：

```bash
sudo install -m 0700 /usr/local/lib/viazen/viazen-83342267b26fcf46cf33cb09bef7ce9b30ef94a4fddc7ba546d9147b971bb7ee.sh /usr/local/lib/viazen/viazen.sh
```

其他起始版本使用升级输出给出的路径。若曾迁移 S-UI 1.6.8 数据库，使用对应的 `rollback-sui` 检查点。下方历史入口固定在 V1.1.0 或 V1.0.0。试装本预发布版请使用本页顶部的命令。

| 当前问题 | 检查入口与状态 |
| --- | --- |
| v2rayNG 普通订阅 | **03 → 6** 分开检查 URI 正文和所识别节点的地址、端口及认证等必要字段。常见类型计数只表示候选。混合订阅可在官方 S-UI 用独立客户端仅关联设备支持的入站，或使用现有 Sub-Store 兼容输出 |
| Reality 显示 `-1ms` | 用 **03 → 5** 获取官方单节点 URI。只填写获授权目标；接受纯域名、`域名:443` 或无路径 HTTPS 地址。可用逗号输入最多五个候选，脚本只推荐通过 DNS、TLS 1.3 与 HTTP/2 检查的候选。客户端独立验证公网端口、Reality 参数、实际业务访问及延迟 URL |
| sing-box / Happ 显示 scan only | 从 **03 → 3/4** 复制对应 HTTPS 远程地址。官方扫码载荷是应用专用导入链接 |
| Open-Box 与自有分流 | Open-Box 独立 App 使用官方路由器面板的配对导入路径；直接接受普通 sing-box JSON 的能力需核对具体设备版本。OpenClash 现有规则体系可使用 **05** 的 `mihomo-provider` 纯节点入口 |
| Sub-Store / CDN / TLS | **05 → 10** 检查独立 HTTPS 后台。橙云解析不一致时检查公共 DNS，传播后从原入口续接。灰云继续要求源站解析匹配。新写入 S-UI 项目证书前后会核对权限 |

见下方集中实机验收清单。隔离验证范围见 [测试结果](TEST_RESULTS.md)。

## 已发布历史版 V1.1.0

以下本地命令在 V1.1.0 交付目录中执行。通过 [GitHub 固定发行页](https://github.com/sj134187/viazen-vps-setup/releases/tag/v1.1.0) 获取交付包，或使用下方一键命令。缺少基础组件时，可从 Debian 或 Ubuntu 的系统软件源安装 `python3 ca-certificates curl coreutils iproute2 openssl`。

```bash
# 首次安装
sha256sum -c SHA256SUMS && sudo --preserve-env=SSH_CONNECTION bash viazen.sh
# 原地升级
sha256sum -c SHA256SUMS && sudo --preserve-env=SSH_CONNECTION bash viazen.sh upgrade
# 回退到此前保存的上游版本及数据库检查点
sha256sum -c SHA256SUMS && sudo bash viazen.sh rollback-sui
```

新装固定 S-UI **1.6.9** 和内置 sing-box **1.14.6**。已有 V1.0/V1.1 系统先校验本地交付，再执行 `sudo --preserve-env=SSH_CONNECTION bash viazen.sh upgrade`。若当前运行 S-UI 1.6.8，命令确认后保存一代旧数据库和程序，迁移时短暂停止代理服务，复验原订阅及后台后安装新菜单入口。已保存官方发行包时可附其路径，脚本会再次核对固定 SHA-256。需要补建 Reality 时，从 **02** 自定义选择 `reality`。

仅在需要退回旧上游版本时执行 `sudo bash viazen.sh rollback-sui`，并按交互提示确认。该操作恢复升级检查点时的旧数据库和维护入口。如果 ViaZen 入口状态已变化，脚本会拒绝覆盖。升级后的节点、客户端或账号改动须先备份并核对。若已启用 Sub-Store 独立 HTTPS 后台，先在 **05 → 10** 关闭，再核对升级检查点。单独换回旧脚本无法恢复旧数据库。

### 在官方网页复制订阅

1. 用部署结果显示的 HTTPS 地址登录 S-UI，进入**客户端**，选择自己的客户端并打开该行的二维码图标。
2. 在**订阅**标签点击二维码本身复制。普通订阅、JSON 订阅、Clash 订阅各有独立二维码。**链接**标签中，点击对应节点二维码复制官方单节点 URI。
3. 底部 `SING-BOX (scan only)` 和 `HAPP (scan only)` 是各自应用的导入二维码。需要文字地址时，点击普通订阅二维码复制，再在链接末尾加 `?format=json` 或 `?format=happ`。已含参数时保留且只指定一个 `format`。只在受信设备复制或保存链接。

sing-box 的 HTTPS 原文也可直接点击 **JSON 订阅二维码**复制。官方 Happ 扫码卡片没有原文复制按钮，可从网页复制普通订阅地址后指定 `?format=happ`。Sub-Store 官方网页的来源及分享列表支持复制相应链接，网页生成的管理区地址可能需要登录。已有 ViaZen 私密公网集合请沿用 **05 → 6** 显示的独立下载链接，管理地址与下载地址分别使用。上述原生入口以固定版前端实现核对，实际浏览器剪贴板和扫码列入实机验收。

| 用途 | 实际输出 |
| --- | --- |
| 自动识别、Shadowrocket | 使用普通订阅 URL。S-UI 以 User-Agent 的产品标识识别已知客户端，其余默认多节点 URI/Base64 |
| Clash Verge Rev、OpenClash、Mihomo、Stash | 使用 S-UI 的 Clash 完整配置 `?format=clash`。仅需 Proxy Provider 时使用 Sub-Store 聚合的 `mihomo-provider` 输出 |
| sing-box | 使用 S-UI 的完整模板 `?format=json`，或扫描 sing-box 专用导入码。Sub-Store 的节点 JSON 和 `sing-box-outbounds` 只是节点资料。聚合的完整 `sing-box` 入口由模板和实际支持的 Nginx 模块提供 |
| Happ | 使用网页 Happ 专用二维码，或将私密 URL 指定为 `?format=happ` |
| v2rayN、v2rayNG、NekoBox、Karing | 优先选择对应版本和内核确实能读的单节点 URI 或订阅格式，按客户端核对协议支持 |

选用本机受管的官方 Sub-Store 时，从 **05 → 10** 开通独立 HTTPS 网页后台。用 **05 → 6** 在受信终端查看完整后台链接、SSH 备用方式和现有私密发布地址。通过官方网页可管理来源、节点与集合。集合下载仍使用原有独立 HTTPS 链接。

### Open-Box

官方发布记录列出 Android、Windows、macOS、Linux 客户端 0.1.457.1。官方文档描述的客户端导入路径是从 **Open-Box 路由器面板 → 设置 → 客户端** 使用「节点分流」或「本地分流」的 Open-Box 二维码、链接或导出文件，并输入面板配对码。路由器端的订阅导入功能有独立入口。现有官方资料没有确认独立 App 可直接导入 ViaZen 的四种普通远程格式，手机实测仍待完成。[Open-Box 官方使用说明](https://github.com/liandu2024/Open-Box#客户端) · [官方发行记录](https://github.com/liandu2024/Open-Box/releases)

### V1.1 HTTPS 管理

在智能向导或菜单 **04 → 3** 选择后台模式。有域名智能部署默认分配 `admin-编号.区名`，无域名使用已核实的公网 IPv4 和自动分配的管理端口。

| 模式 | 访问方式 |
| --- | --- |
| 官方原生 HTTPS（默认） | 浏览器直接登录 S-UI。使用可信 TLS、S-UI 强密码和固定版对单个来源的失败锁定。公网入口接受直接 IPv4 访问，私有网段代理头留给本机运维场景 |
| Nginx 双层认证 HTTPS | 浏览器输入独立外层强密码，再登录原 S-UI。原后台仅回环 |
| Nginx 严格白名单 HTTPS | 在双层认证基础上增加来源 IP 白名单 |
| 仅 SSH | 使用 SSH 隧道访问原 S-UI，公网后台保持关闭 |

选择 Nginx 且缺少依赖时，经授权从系统软件源安装并抑制默认站点。可信 IP 证书可与原生订阅共享，轻量部署也可单独申请。公网使用请核对云安全组的管理 TCP 端口和 ACME 验证条件。遇到证书或切换阻塞，使用菜单 **04 → 3** 回退管理方式；回退 V1.0 脚本前先完成这一步。账号维护从 **04 → 2** 进入，原生认证凭据只在受信终端主动查看。

智能部署从主域名输入开始。留空进入公网 IPv4。回车采用预选七种，或输入逗号分隔的协议代号和数量，例如 `hy2,ws*2,trojan`。仅选中 Reality 才收集握手目标。推荐、轻量、完整方案均可编辑预选列表。完整域名方案预选十种，无域名无证书方案只提供 Reality 与 SS2022，其中可任选一种。失败的协议保留待办，其他成功节点可继续使用。计划保留在 root 专用目录，从菜单 **01** 继续或明确取消尚未创建的协议。菜单 **03** 查看远程订阅或单节点，系统装有 `qrencode` 时可在终端显示二维码。菜单 **10** 提供单次有限 HTTPS 检测。

公开 CA、真实 Cloudflare 及客户端实机仍待验收，详见 [需求对照](REQUIREMENTS.md) 和 [续接状态](TASK_STATE.md)。

### 历史 V1.1.0 固定版一键启动

下方命令仅下载 v1.1.0，经冻结版 SHA-256 校验后启动中文菜单。已用 root 登录时去掉开头的 `sudo --preserve-env=SSH_CONNECTION`。已部署用户使用同一验证流程，将末尾的 `exec bash ./viazen.sh` 改成 `exec bash ./viazen.sh upgrade`。

```bash
sudo --preserve-env=SSH_CONNECTION bash -ec '[[ -t 0 && -t 1 ]] || exit 1; missing=0; for bin in python3 curl sha256sum ip ss openssl; do command -v "$bin" >/dev/null || missing=1; done; test -s /etc/ssl/certs/ca-certificates.crt || missing=1; if [ "$missing" = 1 ]; then apt-get update; apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends python3 curl ca-certificates coreutils iproute2 openssl; fi; umask 077; d=$(mktemp -d /var/tmp/viazen-v1.1.0.XXXXXXXX); cd "$d"; curl -fsSL --proto "=https" --proto-redir "=https" https://github.com/sj134187/viazen-vps-setup/releases/download/v1.1.0/viazen.sh -o viazen.sh; printf "%s  viazen.sh\n" 83342267b26fcf46cf33cb09bef7ce9b30ef94a4fddc7ba546d9147b971bb7ee | sha256sum -c -; exec bash ./viazen.sh'
```

中文一键部署向导。S-UI 管理节点和原生订阅，Sub-Store 负责可选聚合。当前交付经过隔离测试，生产验收情况以 [测试结果](TEST_RESULTS.md) 和 [48 节需求对照](REQUIREMENTS.md) 为准。

## 已发布历史版 v1.0.0

复制下面一行到兼容的 VPS。命令检查基础依赖，通过 HTTPS 下载固定发行件，按冻结时记录的 SHA-256 验证并保留本地脚本，然后进入中文菜单。首次部署选择 **01 一键部署向导**。

```bash
(set -eu; r=; if [ "$(id -u)" != 0 ]; then command -v sudo >/dev/null || { echo "请用 root 登录或安装 sudo" >&2; exit 1; }; r=sudo; fi; $r bash -ec '[[ -t 0 && -t 1 ]] || { echo "请在交互式 SSH 终端运行" >&2; exit 1; }; for x in curl sha256sum mktemp mv python3 systemctl ip ss openssl apt-get; do command -v "$x" >/dev/null || { echo "缺少 $x" >&2; exit 1; }; done; python3 -c "import sys; sys.exit(sys.version_info < (3,11))" && test -s /etc/ssl/certs/ca-certificates.crt || { echo "需要 Python 3.11+ 和系统 CA 证书" >&2; exit 1; }; umask 077; d=$(mktemp -d /var/tmp/viazen-v1.0.0.XXXXXXXX); cd "$d"; curl -fsSL --proto "=https" --proto-redir "=https" https://github.com/sj134187/viazen-vps-setup/releases/download/v1.0.0/viazen.sh -o download.part; echo "e11d479c4b5b7c5c6ac1cdd1743e815de2dcd680274764b46d76b586a8c54cea  download.part" | sha256sum -c -; mv download.part viazen.sh; echo "已保存 $PWD/viazen.sh"; exec bash ./viazen.sh')
```

部署后重新打开管理菜单：

```bash
sudo bash /usr/local/lib/viazen/viazen.sh
```

已用 root 登录时可省略 `sudo`。历史 v1.0.0 已完成 Debian 12、Debian 13、Ubuntu 24.04 LTS、Ubuntu 26.04 LTS 的基础隔离验收，可进行真实 VPS 试装。公开 CA、真实 Cloudflare 及客户端生产环境待验收。后续更新须单独选择并先备份，现有节点、数据库、证书和订阅地址应按版本迁移说明保留。

[仓库](https://github.com/sj134187/viazen-vps-setup) · [中文发行说明](https://github.com/sj134187/viazen-vps-setup/releases/tag/v1.0.0) · [固定版脚本](https://github.com/sj134187/viazen-vps-setup/releases/download/v1.0.0/viazen.sh) · [完整八文件压缩包](https://github.com/sj134187/viazen-vps-setup/releases/download/v1.0.0/viazen-vps-setup-v1.0.0.zip) · [SHA-256 清单](https://github.com/sj134187/viazen-vps-setup/releases/download/v1.0.0/SHA256SUMS)

## 本地文件启动

同一个脚本面向四个 P0 验收目标：Debian 12、Debian 13、Ubuntu 24.04 LTS、Ubuntu 26.04 LTS，均为 x86_64。各系统的已通过范围见 [系统兼容验收](OS_COMPATIBILITY.md)。需要 systemd、Python 3.11+、curl、iproute2、OpenSSL、系统 CA 和可用 SSH。ViaZen 在确认后按需从当前系统仓库安装 nftables。Node.js、Nginx、Certbot 和 cloudflared 只在所选功能需要时才涉及。安装不会升级发行版、替换内核或更改系统 Python 包管理。

在交付文件所在目录核对本地文件，然后运行：

```bash
sha256sum -c SHA256SUMS && sudo --preserve-env=SSH_CONNECTION bash viazen.sh
```

选择 **01 一键部署向导**。S-UI 安装后尝试通过官方账号自动授权。只有自动授权不可用时按提示创建短期 API Token。完成后使用 `sudo bash /usr/local/lib/viazen/viazen.sh` 重新打开菜单。

## 安装后从哪里进入

- **没有域名**。智能模式留空主域名。无需证书时，从 **01 → 2 → 7** 选 Reality、SS2022 或两者。只有选择 Reality 才需获准的 TLS 1.3 / HTTP/2 握手目标。用 **03** 查看官方单节点 URI，管理使用 SSH 隧道或另设可信 HTTPS。再次打开 **01** 可选升级到可信 IP 订阅。
- **后台与密码**。**04 → 1** 查看后台及状态，**04 → 2** 查看初装记录、改密或重置。初装记录在面板改密后即失效。
- **聚合**。**05 → 10** 开通或关闭独立 HTTPS 网页后台；**05 → 6** 查看后台接入信息及私密集合地址。
- **SSH 防护**。**08 → 1 → 8** 查看、启用或解除单个 IP 封禁。系统已有有效 sshd jail 时优先复用。
- **备份和回退**。**11 → 1/2** 创建或恢复同版本面板数据库，**11 → 3** 导出受管文件的 root 私有恢复包。移出服务器前须加密保管。

## 入口、DNS 和证书

| 入口 | 对外发布和监听 | 条件 |
| --- | --- | --- |
| 无域名公网 IPv4 | 节点和原生订阅使用 IP，订阅使用独立 HTTPS 端口 | 需要公信 IP SAN 证书，并保留证书验证。不存在可信证书时只可经确认保留 Reality/SS2022，HTTPS 入口继续关闭 |
| 灰云直连 | 直连节点域名，各节点独立端口 | 相应 A 记录需指向实际公网 IPv4，无不匹配的 AAAA |
| 独立 HTTPS 订阅 | 默认使用 `sub-${服务器标识}` 子域名和独立端口 | 可自定域名，直连和订阅可用同一包含两项 SAN 的可信证书 |
| Cloudflare CDN | 独立橙云 HTTPS 端口，S-UI VLESS WS | Full (strict)、站点启用 WebSocket、确认适用服务条款。ViaZen 校验可信回源并限制至官方回源地址 |
| Named Tunnel | 外部 HTTPS 443，S-UI TLS 仅绑定回环 | 已配置并运行的官方 cloudflared、本地 JSON、独立精确回源路由、匹配 SNI、就绪检查、只读 DNS API 核对 UUID CNAME |
| HTTPS 管理 | 独立灰云域名或本机公网 IPv4 | 原生 HTTPS、Nginx 双层认证、严格白名单或仅 SSH。菜单 **04 → 3** 切换或撤回 |
| 可选橙云原生订阅 | 独立域名，域名向导中单独选择，可与 CDN 节点共存 | 要求 API 确认橙云及 Full (strict)，限制官方回源范围并严格验证 HTTPS。公网待验收 |

菜单 **06** 独立增加 CDN 或 Tunnel。选择这类可选节点入口时，每个入口各新增一个 VLESS WebSocket 节点，已有直连协议选择及原订阅保持。标准 Cloudflare CDN 不承载 Hysteria2、TUIC、普通 TCP 代理或 UDP。任一入口出现失败时，可在隔离状态下恢复该次新增，正常直连继续运行。

DNS 可手工完成，也可通过 **07 → 1** 预览并只创建明确授权的缺失 A 或 Tunnel CNAME，区分灰橙与解析范围。API 回读记录，遇到已存在的不同 A、AAAA 或 CNAME 会停止，正常记录保留。Cloudflare Token 需限制到单个授权区域的 Zone Read 与 DNS Edit。只读校验不要求 DNS Edit。无 Token 时橙云只显示公开边缘网段判断，具体代理状态须在控制台查证。当前发行包不自动创建 AAAA。

所有独立 HTTPS 入口可导入可信链及私钥，域名可选 Certbot HTTP-01 或 Cloudflare DNS-01。若已有 TCP 80 服务，可选证书方式 **4**，在既有服务中预先配置 `/.well-known/acme-challenge/` 和仅管理员可写的目录。ViaZen 先实际读取随机测试文件，随后使用 Webroot，无需停止站点。IP standalone 需要 Certbot 5.3+，IP Webroot 需要 5.4+。两者用 Let's Encrypt shortlived，旧系统可经确认独立使用官方 Snap。项目续期用独立 Certbot 目录和定时器，每次验证 SAN、信任链和私钥，失败时保留原证书。受管默认拒绝策略只为 HTTP-01 临时开放 TCP 80，结束后恢复；云安全组及公网实际签发仍需另行验收。[Let's Encrypt IP 证书说明](https://letsencrypt.org/2026/03/11/shorter-certs-certbot/) · [Cloudflare HTTPS 端口](https://developers.cloudflare.com/fundamentals/reference/network-ports/) · [Cloudflare Full (strict)](https://developers.cloudflare.com/ssl/origin-configuration/ssl-modes/full-strict/) · [Tunnel 回源参数](https://developers.cloudflare.com/tunnel/reference/origin-parameters/)

已有可信 IP 原生订阅的安装可通过 **06** 增加域名节点，同时保留原 IP 订阅。修改 DNS、切换正式域名或同时发布第二条原生订阅仍需检查限制。聚合下载可选择灰云域名、可信 IPv4 或独立橙云域名。

## 模式、节点及订阅

推荐部署包含 Hysteria2、TUIC v5、VLESS Reality Vision、AnyTLS、NaiveProxy HTTP/2、Shadowsocks 2022 和 VLESS WebSocket + TLS。NaiveProxy HTTP/2 已用真实 sing-box 客户端和系统信任的实验 CA 验证，原生客户端及公网仍待测。域名轻量预选前三种。无域名无证书轻量只列出 Reality 和 SS2022，支持任选或组合，完整 IP 推荐包含 Trojan，排除 Naive。完整域名预选另含 Trojan TCP + TLS、Trojan WebSocket + TLS 和 VLESS Reality gRPC。自定义示例 `hy2,ws*2,trojan`。后期使用 **02** 批量新增，重复执行保留已经存在的同名入站和手工调整。

**03** 从真实 S-UI 服务展示智能识别、通用 URI/Base64、Clash/Mihomo、sing-box JSON、Happ 地址。分享 URI 和二维码由原面板提供。新用户可直接在兼容客户端订阅远程 HTTPS，切换客户端无需迁移分流规则。S-UI 通用 URI 使用同站点 Base64 设置，聚合入口另外提供真正的远程纯 URI 与 Base64。[S-UI 固定版](https://github.com/alireza0/s-ui/releases/tag/v1.6.9) · [API 文档](https://github.com/alireza0/s-ui/wiki/API-Documentation)

## 官方 Sub-Store

整个网络只需部署一套。**05** 可按固定 SHA-256 安装官方 2.44.31 后端及 2.34.5 前端，或者连接已用 SSH 映射到本机回环的现有实例。安装需要 Node.js 22 或 24 及 nftables。当前系统源有兼容版本时，经确认可安装缺失依赖；旧运行时可继续供其他服务使用。经确认，项目可从 Node.js 官方下载并核验独立 24.22.3，仅供聚合服务使用。独立运行时升级须重新核对官方安全版本。Sub-Store 使用独立低权限账号，系统规则阻止本机、内网及云元数据访问。已连接的外部实例继续用 SSH 管理。具备 DNS SAN 证书和 Nginx 时，可使用 **05 → 9** 添加同机 S-UI 来源，只给该账号开放一条专用回环 HTTPS 路径。IP SAN 同机来源额外需要可用的系统 Caddy 2，通过同一条回环桥接服务校验 IP 身份。Caddy 的默认网站不由 ViaZen 管理，请先核对端口。约 1 GB 的系统可先用基础部署，若长期资源不足，可独立部署聚合服务。

智能部署可在安装 Sub-Store 时一并选择 HTTPS 后台，已有本机受管实例可从 **05 → 10** 启用。域名智能部署可复用已授权的 Cloudflare 自动 DNS，创建独立灰云 A 记录。手工 DNS 时，把 `store-{服务器标识}.{区名}` 的灰云 A 记录指向当前 VPS，核对没有不匹配的 AAAA。无域名时使用当前已核实的公网 IPv4 与独立 HTTPS 端口，需要包含 IP SAN 的可信证书。向导复用 Certbot 或导入可信证书。Certbot 受管证书参与自动续期，导入的证书需在到期前更新。默认允许任意 IPv4 来源到达认证页。可选严格模式，将此管理 TCP 端口限制到指定 IPv4 或 CIDR，并在云安全组设置相同范围。也可仅通过 SSH 管理。

打开向导完整地址，使用独立账号 `viazen-store` 和一次性显示的随机密码。网页及管理 API 均要求独立密码，统一应用请求限速和跨站保护。严格模式另有来源白名单。原始 Sub-Store 仍只在回环监听。动态 IP 变化、域名或证书不可用时，通过 **05 → 6** 提供的 SSH 备用方式管理。忘记密码可从 **05 → 10** 关闭并重新启用。管理入口关闭后，已有聚合下载可继续使用。

同一菜单可录入机场 HTTPS、自建 VPS HTTPS 和独立节点 URI。可单条输入、多行粘贴或导入 Base64，每次最多 50 条；在受信终端输入空行结束，完全相同的 URI 只保留一条。集合由官方 API 保存或刷新，使用官方重名编号，保留同名的不同节点。HTTPS 聚合只开放集合下载的精确路径，可同时发布多个集合，逐个轮换、停用或删除访问标识。聚合提供纯 URI、Base64、Mihomo Provider、含代理组和规则的 Mihomo 完整配置及通用节点 JSON。匹配的集合另提供官方 sing-box 出站和带本机 mixed 入站的完整配置，后者需要 Nginx http_sub_module。Shadowrocket、Stash、Surge、Loon、Quantumult X 按上游实际可生成内容提供，完整 App 导入仍需设备验收。[Sub-Store](https://github.com/sub-store-org/Sub-Store) · [官方前端](https://github.com/sub-store-org/Sub-Store-Front-End)

## 安全维护

- **08 → 1** 打开端口和防火墙中心。可查看 TCP/UDP 监听、进程、节点及专用端口、实际 nftables 规则，建议空闲端口，按 TCP/UDP 新增或关闭受管规则，以及备份和恢复受管策略。S-UI 网页改动后使用 **08 → 1 → 4** 从官方配置和实际监听同步。活动 SSH、ACME、管理及回源端口等受保护；有其他监听者时拒绝关闭。活动的 UFW、firewalld 或未知基础链须由管理员先处理。云安全组请在厂商控制台分别放行需要的 TCP/UDP，公网可达性须从其他网络验证。
- **08 → 2** 可试用默认拒绝。脚本必须确认活动 SSH 端口和全部已知节点协议，安排 90 秒定时回退。保留当前 SSH，在第二个会话验证后确认保存。云安全组仍须由管理员核对。
- **09** 可用内核已有 BBR 与 fq，选择仅当前运行或持久化。只管理 ViaZen 的配置文件，可恢复原值。BBR 不等同于 QUIC 调优或任何线路提速保证。
- **11** 保留官方同版本数据库备份与恢复。恢复需要备份时的域名、证书来源、端口和有效的既有 Token。证书私钥及系统配置另行保管。
- **11 → 4** 核对中断批次。专用端口继续隔离，中断确认后才释放。**11 → 5** 管理 ViaZen 自身命令入口，已经由 Certbot 续期时先迁移钩子。
- 公网连通性须实际从两个不同网络测试。手机、家庭 Wi-Fi、Xray/V2Ray 客户端和公网 DNS/ACME 未验收，未以监听或配置生成冒充成功。

旧候选版和本轮七文件起点均已按原 SHA-256 保存。已启用新增入口的环境回退前，须先关闭新增入口并恢复对应的旧数据库、防火墙和证书状态。访问标识、数据库备份及私钥需按凭据级别保管。详细状态见 [需求对照](REQUIREMENTS.md) 和 [验收记录](TEST_RESULTS.md)。早期测试文档中的发布状态记录于功能冻结时。

## 获得授权后的实机验收清单

- 在现有 VPS 先采集只读信息。保留第二个 SSH 会话，从 **07 → 3** 记录故障入站 ID、TLS 引用、用户关联与订阅差异。需要写入时，先列出改动字段、受影响节点和订阅，再等待单独授权。
- 在用户设备记录 App、内核版本及脱敏错误。v2rayNG 分开测官方 Reality 单节点、原普通订阅和仅关联已确认支持入站的订阅，记录导入数量、真实代理访问、延迟 URL 和服务端握手结果。Open-Box 分别记录 sing-box 与 Mihomo 专用入口；另外用对应客户端刷新 **03 → 3/4** 的 sing-box、Happ HTTPS 地址。
- 从公网验证 Sub-Store 生产 HTTPS 的证书、认证、官方页面和私密聚合下载，确认原始管理端口只在回环监听。对真实 Cloudflare CDN 核对 DNS、边缘 HTTPS、WebSocket／订阅正文及私密缓存。涉及公开证书续期时单独记录服务重载。
- 选同一故障节点分别从家庭 Wi‑Fi 和手机移动网络完成一次实际访问。必要时做一次短时测速，分别记录握手、实际访问和时延结果。日志、URI 和配置截图先去除密码、UUID、订阅路径及其他秘密。

## 上游与发布边界

八个交付文件中仅有 ViaZen 脚本、说明和校验清单。S-UI 与 Sub-Store 前端的固定版随附 GPL-3.0，Sub-Store 后端随附 AGPL-3.0。部署时从项目上游获取校验过的发行件。另行打包或镜像这些组件时需随包核对相应许可、声明和对应源码义务。[S-UI](https://github.com/alireza0/s-ui) · [Sub-Store 后端](https://github.com/sub-store-org/Sub-Store) · [Sub-Store 前端](https://github.com/sub-store-org/Sub-Store-Front-End)
