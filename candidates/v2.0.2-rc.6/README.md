# ViaZen V2.0.2 Ultimate RC.6 独立验收与多 VPS 联合聚合

本候选用于本人在干净 VPS 或已有 RC.5 VPS 使用 FinalShell 独立验收。使用 Debian 12/13 或 Ubuntu 24.04/26.04 LTS x86_64，至少约 1 GiB 内存和 650 MiB 可用磁盘。

在 root 交互终端整段粘贴。已有 RC.3/RC.4/RC.5 部署时，同一命令自动先完成维护入口无损升级（保留既有节点、证书、订阅地址、集合密钥与分享 Token），然后进入中文菜单；无需重装或重置。

- **全新部署**：进入菜单后选择 **01 智能一键部署**；在正式 HTTPS 聚合阶段可直接选择 **0 独立部署 / 1 创建联合聚合组 / 2 加入已有联合聚合组**。
- **已有节点无损联合**：在已运行正式 HTTPS 聚合的现有节点上，直接进入 **05 Sub-Store 聚合中心 → 14 多 VPS 联合聚合管理**；第一台选择 **1 创建联合聚合组** 并生成一次性邀请令牌，后续任意节点只需粘贴一次邀请令牌（**2 加入已有联合聚合组**），所有成员自动双向同步来源、各成员独立集合及稳定全部成员联合集合 `viazen-all`。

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
    https://raw.githubusercontent.com/sj134187/viazen-vps-setup/refs/tags/v2.0.2-rc.6-bootstrap/candidates/v2.0.2-rc.6/viazen.sh -o viazen.sh \
    || { echo "ViaZen RC.6 下载失败，已停止。" >&2; exit 1; }
  printf "%s  viazen.sh\n" b59ff5277f4fcf17031e9d6d97015e396deff2629b833bf364c13a221f0db4a5 | sha256sum -c - \
    || { echo "ViaZen RC.6 SHA-256 校验失败，已停止。" >&2; exit 1; }
  bash -n ./viazen.sh
  if [[ -f /usr/local/lib/viazen/viazen.sh ]]; then
    bash ./viazen.sh upgrade-entry
  fi
  exec bash ./viazen.sh
'
```

无永久主节点联合聚合在所有剩余成员之间自动保持最终一致：永久移除原创建者或缩减至单成员后仍可继续运行并接受新成员加入，剩余成员原有订阅地址、集合密钥与官方分享 Token 保持不变。隔离试验已通过 4+ 独立 Sub-Store 实机多实例联合测试、RC.5 定向回归与无损升级回滚校验；真实公网双机联合、CDN 回源与物理客户端验收仍由操作者分别确认，正式发行待批准。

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
