# ViaZen V2.0 Ultimate

ViaZen 可以在一台符合条件的 VPS 上独立完成部署和管理。通过中文菜单选择节点、HTTPS 订阅和可选增强功能。以后增加 VPS 时，在新服务器运行同一脚本，再把它的订阅加入原有聚合集合。

| 项目 | 要求 |
| --- | --- |
| 系统 | Debian 12、Debian 13、Ubuntu 24.04 LTS 或 Ubuntu 26.04 LTS，x86_64，使用 systemd |
| 资源 | 建议至少约 1 GiB 内存，`/var` 至少 650 MiB 可用空间。启用额外服务时预留更多空间 |
| 管理 | 交互式 SSH、root 或 sudo、供应商控制台或其他独立救援入口 |
| 网络 | 可达的公网 IPv4 或 IPv6、可用的软件源和可信 HTTPS。端口按实际部署计划与云平台规则核对 |
| 固定组件 | S-UI 1.6.9，内置 sing-box 1.14.6。可选 Sub-Store 2.44.31 |

## 本地安装

将发行 ZIP 上传至 VPS，并在服务器上解压。进入解压出来的 `viazen-v2.0.0-ultimate` 目录。普通 Linux 用户和 root 分别用下面对应的一行。

```bash
# 普通用户
sha256sum -c SHA256SUMS && sudo --preserve-env=SSH_CONNECTION bash ./viazen.sh
# root
sha256sum -c SHA256SUMS && bash ./viazen.sh
```

在终端选择 **01 → 智能一键部署**。仅检查环境可运行 `bash ./viazen.sh status`。若系统缺少基础工具，先从发行版软件源安装 `bash python3 curl ca-certificates coreutils iproute2 openssl unzip`。远程上传独立脚本时，使用发行清单核对其 SHA-256。

最终脚本 SHA-256

```text
fc8943485b17cc269ab70d7360f0cc7b91ec26345f928fc2362d7911323da8c8
```

## 第一次使用

- 选择地址族、输入域名或留空，然后选择智能推荐、进阶兼容、完整自选或自定义。确认计划中的协议、实际端口和可选功能。
- 域名模式可以用受控 DNS 与可信证书。无域名时可使用符合条件的 IP SAN 证书，或先用轻量节点和单节点分享。
- **03** 打开客户端订阅与二维码。**02** 管理节点并批量追加。**05** 管理聚合。
- **07** 检查 DNS、证书与续期，**08** 管理端口和防护，**11** 备份和恢复。在已装机器上从维护菜单工作。使用严格防护前，保留第二 SSH 连接和独立控制台。

[快速开始及固定版本一键命令](docs/QUICKSTART.md) · [功能、协议、多 VPS 与运维](docs/DEPLOYMENT-GUIDE.md) · [兼容性与已知限制](docs/RELEASE-COMPATIBILITY.md) · [版本记录](CHANGELOG.md)

## 公开下载

公开安装命令使用 GitHub Release 的固定版本附件。附件尚未上线或当前网络无法下载时，可直接使用本地发行包。[发行列表](https://github.com/sj134187/viazen-vps-setup/releases)
