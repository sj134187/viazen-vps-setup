# ViaZen V2.0.2 REALITY 候选来源

2026-12-10 按用户最新确认的范围，从 `afeinet/sni-test` 获取当前 `main/sni.sh`，将域名作为数据提取。原文件 1,345 字节，SHA-256 `c240a1dee4fdab16cb90c625634a6187b40e050b5f7028a1eb8261a5962a2496`。原顺序中的 14 个域名全部通过格式验证，源内重复 0 个。原内置 13 项与上游重合 2 个，合并后共 **25 个**。脚本按字母顺序保存去重后的主机名，其按 LF 逐行序列化的 SHA-256 为 `d9b17a390821321ebf9fc06dac353107b5ad9eee1dcfca88afdb7117c34c2116`。 [原始数据](https://raw.githubusercontent.com/afeinet/sni-test/main/sni.sh)

`AUDIT-05` 和 `CUM-01` 的指定首批数据随包条款已完成。发行件只包含域名事实，保留既有项目参考，也保留上游名单中的 `www.xbox.com`。上游的程序、说明、延迟、排名和排列顺序均未采用。上游公开仓库许可证文件仍未找到。 [上游文件树](https://github.com/afeinet/sni-test) · [美国版权局公开事实和编排说明](https://www.copyright.gov/circs/circ33.pdf)

部署时从固定 HTTPS 来源按需解析候选数据，保持 24 小时私有缓存并和内置数据去重。后续成功同步会替换上一份动态名单。同步失败时保留最近有效动态数据，缓存缺失或损坏时完整内置名单仍可用。历史 `reality-snapshot-filter.json` 已退出候选选择，旧文件可保留用于回退。缓存只含来源、时间、文件完整性摘要和主机名。

使用候选仍由操作者确认授权，由当前 VPS 验证 DNS、公网地址、TLS 1.3、证书身份及 HTTP/2。已有运行节点继续使用 S-UI 已登记的握手目标。
