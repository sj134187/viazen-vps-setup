# ViaZen V2.0.2 Ultimate RC.5 独立验收

本候选用于本人在干净 VPS 使用 FinalShell 独立验收。使用 Debian 12/13 或 Ubuntu 24.04/26.04 LTS x86_64，至少约 1 GiB 内存和 650 MiB 可用磁盘。

在 root 交互终端整段粘贴，进入菜单后选择 **01 智能一键部署**。已有 RC.3 或 RC.4 时，同一命令先升级维护入口和受管 Sub-Store HTTPS 配置，然后打开菜单；无需再进入菜单 05 手动修复。已有完整部署可以直接使用维护菜单。干净 VPS 请选择 01，且有域名时可选择智能推荐五协议。选择官方原生 HTTPS 后台后，使用私密交付中心提供的完整 S-UI 地址和账户。Sub-Store 使用交付的完整 HTTPS 管理地址和独立账号密码。HTTPS 凭据、订阅和二维码只在可信终端查看。

```bash
bash -euo pipefail -c '
  [[ $EUID -eq 0 && -t 0 && -t 1 ]] || { echo "请在 root 交互终端运行。" >&2; exit 1; }
  need=()
  command -v curl >/dev/null || need+=(curl)
  [[ -s /etc/ssl/certs/ca-certificates.crt ]] || need+=(ca-certificates)
  command -v python3 >/dev/null || need+=(python3)
  command -v ip >/dev/null && command -v ss >/dev/null || need+=(iproute2)
  command -v openssl >/dev/null || need+=(openssl)
  command -v sha256sum >/dev/null || need+=(coreutils)
  if ((${#need[@]})); then
    apt-get update && apt-get install -y --no-install-recommends "${need[@]}" || { echo "基础依赖安装失败，已停止。" >&2; exit 1; }
  fi
  work=$(mktemp -d)
  cd "$work"
  curl -q -fsSL --proto "=https" --proto-redir "=https" --connect-timeout 10 --max-time 120 \
    https://raw.githubusercontent.com/sj134187/viazen-vps-setup/refs/tags/v2.0.2-rc.5-bootstrap/candidates/v2.0.2-rc.5/viazen.sh -o viazen.sh \
    || { echo "ViaZen RC.5 下载失败，已停止。" >&2; exit 1; }
  printf "%s  viazen.sh\n" 3336b1b6c675bb89ead3bbc773198ba559c4895ce3d1dedc407e3e27ad682a0d | sha256sum -c - \
    || { echo "ViaZen RC.5 SHA-256 校验失败，已停止。" >&2; exit 1; }
  bash -n ./viazen.sh
  if [[ -f /usr/local/lib/viazen/viazen.sh ]]; then
    bash ./viazen.sh upgrade-entry
  fi
  exec bash ./viazen.sh
'
```

向导会显示 DNS 暂未匹配的主机名和复查时间。权威正确但递归存在长否定缓存时，域名可共享最多 40 分钟等待。完成官方订阅刷新、代表性客户端业务和已选入口的检查后，再按提示用第二 SSH 窗口运行严格防护确认命令。CDN 需要目标入口验证为 Full (strict)，区域启用 WebSocket，并具备相应的读取权限。隔离试验已经验证首次安装、续接及浏览器入口，实际公网、ACME 和客户设备由操作者分别验收。正式发行仍待批准。

## Corresponding source

The modified parts of Sub-Store 2.44.31 are provided under AGPL-3.0 and the modified parts of
Sub-Store Front-End 2.34.5 under GPL-3.0. The exact upstream corresponding source archives, their
license texts, and the readable patches are in `sources/`. Upstream notices remain in each archive.

Apply the corresponding patch with `patch -p1` in the extracted project directory. For the
backend, run `pnpm install --frozen-lockfile` and `pnpm run bundle:esbuild` inside `backend`,
using the pnpm version in the upstream project. For the frontend, use the pinned project's
`package.json` and upstream build instructions. The runtime patch is implemented in `viazen.sh`.
When offering a modified Sub-Store instance over a network, provide its users with the
corresponding source and patches.

The [REALITY data notice](REALITY-SNAPSHOT.md) records the domain data and its origin.
