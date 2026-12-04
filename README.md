# ViaZen V2.0.1 Ultimate

ViaZen 可以在一台符合条件的 VPS 上独立完成部署和管理。通过中文菜单选择节点、HTTPS 订阅和可选增强功能。以后增加 VPS 时，在新服务器运行同一脚本，再把它的订阅加入原有聚合集合。

| 项目 | 要求 |
| --- | --- |
| 系统 | Debian 12、Debian 13、Ubuntu 24.04 LTS 或 Ubuntu 26.04 LTS，x86_64，使用 systemd |
| 资源 | 建议至少约 1 GiB 内存，`/var` 至少 650 MiB 可用空间。启用额外服务时预留更多空间 |
| 管理 | 交互式 SSH、root 或 sudo、供应商控制台或其他独立救援入口 |
| 网络 | 可达的公网 IPv4 或 IPv6、可用的软件源和可信 HTTPS。端口按实际部署计划与云平台规则核对 |
| 固定组件 | S-UI 1.6.9，内置 sing-box 1.14.6。可选 Sub-Store 2.44.31 |

## 本地安装

将本地候选 ZIP 上传至获授权的测试 VPS，并在服务器上解压。进入解压出来的 `viazen-v2.0.1-ultimate` 目录。已有 v2.0.0 部署可参考[平滑升级及回退](docs/UPGRADE-GUIDE.md)。

```bash
# 普通用户
sha256sum -c SHA256SUMS && sudo --preserve-env=SSH_CONNECTION bash ./viazen.sh
# root
sha256sum -c SHA256SUMS && bash ./viazen.sh
```

在终端选择 **01 → 智能一键部署**。仅检查环境可运行 `bash ./viazen.sh status`。若系统缺少基础工具，先从发行版软件源安装 `bash python3 curl ca-certificates coreutils iproute2 openssl unzip`。远程上传独立脚本时，使用发行清单核对其 SHA-256。

脚本 SHA-256 以同一候选包的 `SHA256SUMS` 为准。

## 第一次使用

- 选择地址族、输入域名或留空，然后选择智能推荐、进阶兼容、完整自选或自定义。确认计划中的协议、实际端口和可选功能。
- 域名模式可以用受控 DNS 与可信证书。无域名时可使用符合条件的 IP SAN 证书，或先用轻量节点和单节点分享。
- **12** 查看私密交付、后台状态及账号，或前往订阅及二维码。**02** 批量追加节点。**05** 管理聚合。
- **07** 检查 DNS、证书与续期，**08** 管理端口和防护，**11** 备份和恢复。在已装机器上从维护菜单工作。使用严格防护前，保留第二 SSH 连接和独立控制台。

[快速开始及固定版命令](docs/QUICKSTART.md) · [完整中文安装教程](docs/INSTALLATION-TUTORIAL.md) · [多 VPS 与运维](docs/DEPLOYMENT-GUIDE.md) · [排查常见问题](docs/TROUBLESHOOTING.md) · [兼容性](docs/RELEASE-COMPATIBILITY.md) · [v2.0.1 更新说明](docs/RELEASE-NOTES-v2.0.1.md)

## 公开下载

固定版命令和本地安装见[快速开始](docs/QUICKSTART.md)。v2.0.1 的公开命令需对应 Release 附件已上线。[发行列表](https://github.com/sj134187/viazen-vps-setup/releases) · [v2.0.0 历史发行](https://github.com/sj134187/viazen-vps-setup/releases/tag/v2.0.0)
