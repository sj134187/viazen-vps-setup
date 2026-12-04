# ViaZen 故障排查

## 先确定没有通过的是哪一步

从 **07 → 3** 看域名、监听和证书，从 **03 → 6** 看本机受信 HTTPS、订阅正文和响应元数据。客户端需分别记录下载、导入、刷新、业务及延迟。**03 → 8** 可将客户端填写的私密地址与发放地址本机对照。

| 现象 | 下一项最小检查 |
| --- | --- |
| DNS 无结果或返回旧地址 | 核对 A／AAAA、服务器标识和实际地址。DNS 正确后从 01 续接原计划。 |
| TCP 能连，TLS 失败 | 比较默认 DNS 与单次固定真实地址，始终保留主机名、证书验证和原端口。 |
| 管理入口 HTTP 401 | 若未提供认证，401 表示 HTTPS 已到达认证层。区分 S-UI 官方账号、Nginx 外层和 Sub-Store 独立口令。 |
| S-UI 登录提示密码错误 | 在可信 SSH 用 04 → 2 验证初装记录。读取不到现用明文时用已有密码或从同菜单重置。 |
| Cloudflare HTTP 403 | 看预检提示的调用或权限，再查区域、来源 IP 限制和到期时间。CDN 受阻时先用已就绪的直连。 |
| CDN 追加后兼容订阅数量没变 | 先看 03 → 7 地址是否相同、自动同步是否待处理。待同步可用 03 → 7 → 2，不必创建同样的节点。 |
| Sub-Store 登录后白屏 | 在 05 → 12 测本机的 HTML、静态资源和 API。再在浏览器普通窗口与无痕窗口分别用 F12 网络面板记录慢请求。只分享阶段、耗时、状态和资源类型。 |
| 没有延迟或显示 `-1 ms` | 先尝试实际 HTTPS 业务并看流量。测速与真实业务分别记录。 |
| SSL 显示定时器活动 | 这只证明定时任务可用。检查证书到期日期、续期任务最近结果、以及新证书实际生效记录。 |

## Windows 本地对照

在本地 PowerShell 中，把示例域名、端口和 IP 换成自己的，访问后台根路径用于 TLS/HTTP 对照。根路径与私密订阅的完整下载要各自检查。

```powershell
Resolve-DnsName 'store.example.com'
Test-NetConnection 'store.example.com' -Port 24499
curl.exe -q --max-time 15 -sS -o NUL -w 'HTTP %{http_code} TLS %{ssl_verify_result} remote %{remote_ip}\n' 'https://store.example.com:24499/'
curl.exe -q --max-time 15 --resolve 'store.example.com:24499:203.0.113.10' -sS -o NUL -w 'HTTP %{http_code} TLS %{ssl_verify_result} remote %{remote_ip}\n' 'https://store.example.com:24499/'
```

若域名得到 `198.18.0.0/15` 地址，可能经过 Fake-IP。仅固定本次连接的真实地址仍会用原主机名、SNI 和证书校验。对照成功表示两个路径结果不同。要定位 DNS、TUN、系统代理或路由器中的具体机制，还需该层证据。选择自己管理的 Mihomo/OpenClash 过滤配置时，可根据实际模式考虑 `+.example.com` 一类自有域名项。保留原过滤列表。Fake-IP 排除后仍按分流规则处理，需复验实际解析和业务。

## SSH 中断或操作锁占用

新开 SSH，先运行只读状态命令。锁提示可能包括实际操作类型、PID、终端和取得锁的时间。回原终端确认任务是否仍在执行。仅当确认原操作停在输入等待时，可在原终端按 Ctrl+C。原终端不可用时，从救援控制台根据 PID、终端、启动时间和操作类型独立核实后，再考虑定向发送 SIGINT。证书续期、安装、恢复或防火墙回退仍在运行时等待完成。保留锁文件，由系统在持有进程关闭时释放。

```bash
sudo bash /usr/local/lib/viazen/viazen.sh status
```

重新进入 **01** 核对计划状态，已创建的节点仍以官方面板回读为准。出现“隔离中的批量新增”时进入 **11 → 4**。防火墙试用时如断开，先等回退，再从独立控制台或新的 SSH 查看状态。
