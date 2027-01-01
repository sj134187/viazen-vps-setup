# ViaZen V2.0.2 Ultimate RC.16.7-dev.1 | Mihomo V1.1.0-RC4.2

Optional browser-only HTTPS forward proxy with independent authentication and explicitly permitted source IPv4, and authenticated loopback-only SOCKS5 for a protected network. Neither is added to VPN nodes, subscriptions or federation. Plain SOCKS5 is not exposed to the public internet. Browser-only SSH installation/start/restart is blocked pending dependency security review; existing management SSH is unaffected.

Operating system maintenance targets: Debian 12/13 and Ubuntu 24.04/26.04 LTS on x86_64. Read-only OS detection, fail-closed platform gate, native 3.10-compatible hash helper, and a long-term regression matrix are provided. Ubuntu 22.04 remains experimental, Debian 11 new installation and RPM/Windows platforms are not supported.

Exact frozen bytes: four native OS-family/version QEMU fixtures, 24 real HTTPS/loopback SOCKS5 checks each (96 total), including authentication, proper TLS, ACL/source changes, shutdown/uninstall and unchanged scoped core/firewall/sshd files. Clean Debian 13 official image with pinned S-UI 1.6.9: staged RC16.5 core install, real entry upgrade, idempotent repeat, trusted rollback and re-upgrade (5 checks). This is not full per-OS fresh VPN-protocol/aggregate/federation acceptance. Real eight production VPS, public WAN/NAT/ACME renewal and physical AdsPower or other commercial clients were not tested. No production changes. Mihomo V1.1.0-RC4.2 is unchanged.

Pre-release candidate only, not Latest. Stable main, historical refs and Latest v2.0.1 must remain unchanged.

The exact script is accompanied by SHA256SUMS. Corresponding Sub-Store and front-end upstream source archives, licenses and readable patches are supplied in sources/ (AGPL-3.0 and GPL-3.0). Apply with git apply in extracted source trees. Runtime patches are implemented in viazen.sh. The REALITY data notice is provided separately.
