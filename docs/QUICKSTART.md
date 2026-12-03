# 快速开始

## 1. 准备 VPS

使用一台 Debian 12/13 或 Ubuntu 24.04/26.04 LTS 的 x86_64 VPS。保持 SSH 与服务商救援控制台可用。选择域名模式时，准备可管理的域名及对应 DNS 权限。手工管理 DNS 时按向导显示的主机名、地址族与地址设置记录。

发行包上传并解压后，从包内目录执行。使用 root 时可去掉 `sudo --preserve-env=SSH_CONNECTION`。

```bash
sha256sum -c SHA256SUMS && sudo --preserve-env=SSH_CONNECTION bash ./viazen.sh
```

如果 `unzip` 或基础依赖缺失，可用系统软件源安装。root 终端可执行下面的命令。

```bash
apt-get update && apt-get install -y --no-install-recommends bash python3 curl ca-certificates coreutils iproute2 openssl unzip
```

## 2. 在菜单 01 部署

1. 选 **01 → 智能一键部署**。
2. 输入主域名，或留空使用公网 IP。IPv4 为默认。具备可访问的全局 IPv6 时可按向导选择 IPv6，域名模式可选择双栈。
3. 根据需要选协议档。确认域名、证书、端口和可选 Sub-Store。安装中断或某项增强尚未就绪时，用原计划再进入 **01**。
4. 从 **03** 获取适合客户端的订阅。复制完整 HTTPS 地址到客户端的订阅分组，更新后选择一条实际节点打开平时可访问的 HTTPS 页面。延迟显示独立记录。需要扫码时，在可信终端选择生成二维码。
5. 常用菜单和后续扩展见[部署与运维指南](DEPLOYMENT-GUIDE.md)。命令 `sudo bash /usr/local/lib/viazen/viazen.sh` 可打开已安装的维护入口。

## 3. 公开发布后可用的固定版命令

以下命令锁定 GitHub Release `v2.0.0` 与脚本散列。**确认该 Release 的脚本附件可访问后再用这条命令。** 请在受支持系统的 root 交互式 SSH 终端中粘贴整段。已有发行包可直接使用本地安装。

```bash
bash -euc '
  [[ $EUID -eq 0 && -t 0 && -t 1 ]] || { echo "请在 root 的交互式 SSH 终端运行" >&2; exit 1; }
  . /etc/os-release
  case "$ID:$VERSION_ID:$(uname -m)" in
    debian:12:x86_64|debian:13:x86_64|ubuntu:24.04:x86_64|ubuntu:26.04:x86_64) ;;
    *) echo "需要受支持的 Debian 或 Ubuntu x86_64" >&2; exit 1 ;;
  esac
  missing=0
  for tool in python3 curl sha256sum ip ss openssl; do
    command -v "$tool" >/dev/null || missing=1
  done
  test -s /etc/ssl/certs/ca-certificates.crt || missing=1
  if (( missing )); then
    apt-get update
    apt-get -o DPkg::Lock::Timeout=120 install -y --no-install-recommends python3 curl ca-certificates coreutils iproute2 openssl
  fi
  umask 077
  work=$(mktemp -d /var/tmp/viazen-v2.0.0.XXXXXXXX)
  trap "rm -f -- \"$work/viazen.sh\"; rmdir -- \"$work\"" EXIT
  cd "$work"
  if ! curl -q -fsSL --proto "=https" --proto-redir "=https" --connect-timeout 10 --max-time 120 \
    https://github.com/sj134187/viazen-vps-setup/releases/download/v2.0.0/viazen.sh -o viazen.sh; then
    echo "ViaZen v2.0.0 下载失败，请核对 GitHub Release 是否已发布及网络是否可达" >&2
    exit 1
  fi
  printf "%s  viazen.sh\n" fc8943485b17cc269ab70d7360f0cc7b91ec26345f928fc2362d7911323da8c8 | sha256sum -c -
  bash ./viazen.sh
'
```
