#!/usr/bin/env bash
# ViaZen VPS Setup V1.0
set -euo pipefail
umask 077
command -v python3 >/dev/null || { echo '请先通过系统软件源安装 Python 3.11 或更高版本。' >&2; exit 1; }
unset VIAZEN_TTY
if [[ -t 0 && -t 1 ]]; then
    exec 3<&0
    export VIAZEN_TTY=3
fi
exec python3 - "$0" "$@" <<'PY'
import base64
import contextlib
import fcntl
import getpass
import hashlib
import http.cookiejar
import http.client
import ipaddress
import json
import os
import platform
import pwd
import re
import secrets
import shutil
import socket
import ssl
import subprocess
import sys
import tarfile
import tempfile
import termios
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from pathlib import Path

VERSION = "1.0"
CDN_PORTS = (2053, 2083, 2087, 2096, 8443)
ENTRY_NAMES = {"direct": "直连", "domain": "新增灰云域名", "cdn": "Cloudflare CDN", "tunnel": "Cloudflare Named Tunnel"}
SUI_VERSION = "1.6.8"
CORE_VERSION = "1.14.4"
SUI_SHA256 = "5b093f3835c0fa816b85e750d63305980cfaf8834a5c6bd531d238e96d56c096"
SUI_URL = "https://github.com/alireza0/s-ui/releases/download/v1.6.8/s-ui-linux-amd64.tar.gz"
BASE = Path("/etc/viazen")
STATE = BASE / "state.json"
DB = Path("/var/lib/viazen-sui")
CERTS = Path("/etc/viazen-tls")
ACME = BASE / "acme"
BIN = Path("/usr/local/s-ui/sui")
SCRIPT = Path("/usr/local/lib/viazen/viazen.sh")
GUARD = BASE / "firewall.nft"
UNITS = Path("/etc/systemd/system")
GUARD_UNIT = UNITS / "viazen-guard.service"
SUI_UNIT = UNITS / "s-ui.service"
SUI_OVERRIDE = UNITS / "s-ui.service.d/60-viazen.conf"
ACCOUNT = "viazen-sui"
NAMES = {
    "hy2": ("Hysteria2", "hysteria2", "udp"),
    "tuic": ("TUIC v5", "tuic", "udp"),
    "reality": ("VLESS Reality Vision", "vless", "tcp"),
    "anytls": ("AnyTLS", "anytls", "tcp"),
    "naive": ("NaiveProxy HTTP/2", "naive", "tcp"),
    "ss2022": ("Shadowsocks 2022", "shadowsocks", "both"),
    "ws": ("VLESS WebSocket + TLS", "vless", "tcp"),
    "trojan": ("Trojan TCP + TLS", "trojan", "tcp"),
}
LIGHT = ("hy2", "tuic", "reality")
LOCAL_TESTED = ("hy2", "tuic", "reality", "anytls", "naive", "ss2022", "ws")
ALL_COMPATIBLE = (*LOCAL_TESTED, "trojan")
IP_CANDIDATES = ("ss2022", "reality", "ws", "trojan", "hy2", "tuic", "anytls")
BOUNDARY = (
    "127.0.0.0/8", "0.0.0.0/8", "10.0.0.0/8", "100.64.0.0/10",
    "169.254.0.0/16", "172.16.0.0/12", "192.168.0.0/16", "198.18.0.0/15",
    "224.0.0.0/3", "::/128", "::1/128", "::ffff:0:0/96", "64:ff9b::/96",
    "64:ff9b:1::/48", "fc00::/7", "fe80::/10", "ff00::/8",
)
HOST_RE = re.compile(r"(?=.{1,253}$)(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z](?:[a-z0-9-]{0,61}[a-z0-9])?\Z")
PEM_RE = re.compile(br"-----BEGIN CERTIFICATE-----\s+.+?-----END CERTIFICATE-----", re.S)


class Stop(Exception):
    pass


class HTTPSOnly(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urllib.parse.urlsplit(newurl).scheme != "https":
            raise Stop("已拒绝非 HTTPS 重定向。")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def operation(args, *, name=None, live=False, check=True, env=None, timeout=120):
    try:
        result = subprocess.run([str(i) for i in args], capture_output=not live,
                                timeout=timeout, check=False, env=env)
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise Stop(f"{name or args[0]} 无法运行或超时。") from exc
    if check and result.returncode != 0:
        raise Stop(f"{name or args[0]} 失败（返回码 {result.returncode}）。")
    return result


def output(args, **kw):
    return operation(args, **kw).stdout.decode("utf-8", "replace").strip()


def as_sui(*args, **kw):
    # Official S-UI puts its intermediate backup next to argv[0]. Keep the actual binary root-owned.
    command=[BIN,*args]
    if args[0]=="backup":
        command=["bash","-c",'exec -a "$1" "$2" "${@:3}"',"viazen",DB/"sui",BIN,*args]
    return operation(["runuser", "-u", ACCOUNT, "--", "env", f"SUI_DB_FOLDER={DB}", *command], **kw)


def verify_sui_version():
    report=as_sui("-v",name="检查官方面板版本").stdout.decode("utf-8","replace")
    if not re.search(rf"(?m)^S-UI Panel\s+{re.escape(SUI_VERSION)}\s*$",report) or not re.search(rf"(?m)^Sing-Box\s+v{re.escape(CORE_VERSION)}\s*$",report):
        raise Stop("面板或核心版本超出已验证范围，请核对固定版本和 API。")


def atomic(path, data, mode=0o600):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, name = tempfile.mkstemp(prefix="." + path.name + "-", dir=path.parent)
    tmp = Path(name)
    try:
        with os.fdopen(fd, "wb") as stream:
            stream.write(data if isinstance(data, bytes) else data.encode())
            os.fchmod(stream.fileno(), mode)
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(tmp, path)
    finally:
        tmp.unlink(missing_ok=True)


def require_root():
    if os.geteuid() != 0:
        raise Stop("此操作需要管理员权限，请从 SSH 终端运行 sudo bash viazen.sh。")


def shell_lock():
    require_root()
    stream = Path("/run/lock/viazen.lock").open("a")
    try:
        fcntl.flock(stream, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        stream.close()
        raise Stop("已有 ViaZen 操作在运行，请稍后重试。") from None
    return stream


def save(state):
    atomic(STATE, json.dumps(state, ensure_ascii=False, indent=2) + "\n")


def current():
    if not STATE.is_file():
        raise Stop("未发现 ViaZen 安装记录。")
    state = json.loads(STATE.read_text())
    if state.get("version") != VERSION:
        raise Stop("安装记录版本不兼容。")
    return state


def cleaned(text):
    if any(ord(c) < 32 or 127 <= ord(c) <= 159 for c in text):
        raise Stop("输入含控制字符，请重新输入。")
    return text.strip()


def ask(message, default=None):
    prompt = message + (f" [{default}]" if default is not None else "")
    if len(prompt)>25:
        print(prompt)
        prompt = "请输入"
    entered = cleaned(input(prompt + "："))
    if entered.lower() in ("返回", "cancel"):
        raise Stop("已取消。")
    return entered or (str(default) if default is not None else "")


def confirm(message):
    return ask(message + "（输入「确认」继续）") == "确认"


def host(value):
    normalized = value.lower().rstrip(".")
    if not HOST_RE.fullmatch(normalized):
        raise Stop("请输入有效的 ASCII 节点子域名。国际化域名请使用 Punycode。")
    return normalized


def port(value):
    if not value.isascii() or not value.isdecimal() or not 1024 <= int(value) <= 65535:
        raise Stop("端口须在 1024 到 65535 之间。")
    return int(value)


def os_info():
    try:
        return dict(line.strip().split("=", 1) for line in Path("/etc/os-release").read_text().splitlines()
                    if "=" in line and not line.lstrip().startswith("#"))
    except OSError:
        return {}


def platform_check():
    info = os_info()
    release = (info.get("ID", "").strip('"'), info.get("VERSION_ID", "").strip('"'))
    if release not in (("debian","12"),("debian","13"),("ubuntu","24.04"),("ubuntu","26.04")) or platform.machine() != "x86_64":
        raise Stop("安装目标为 Debian 12/13 或 Ubuntu 24.04/26.04 LTS 的 x86_64 系统。")
    if not Path("/run/systemd/system").is_dir() or sys.version_info < (3, 11):
        raise Stop("需要 systemd 和 Python 3.11 或更高版本。")
    if any(not shutil.which(command) for command in ("ss","curl","openssl","systemctl","ip","apt-get")) or not Path("/etc/ssl/certs/ca-certificates.crt").is_file():
        raise Stop("当前系统缺少可信 CA、iproute2、curl、OpenSSL 或受支持的系统软件源。")
    mem = int(re.search(r"(?m)^MemTotal:\s+(\d+)", Path("/proc/meminfo").read_text())[1])
    free = shutil.disk_usage("/var").free
    if mem < 800_000 or free < 650 * 1024**2:
        raise Stop("建议至少约 1 GB 内存及 650 MiB 可用磁盘，当前资源不足。")
    return mem // 1024, free // 1024**2


def active(unit):
    return operation(["systemctl", "is-active", "--quiet", unit], check=False).returncode == 0


def status():
    print("系统", os_info().get("PRETTY_NAME", platform.system()).strip('"'), platform.machine())
    print("内核", platform.release(), "CPU", os.cpu_count())
    if not Path("/run/systemd/system").is_dir():
        return
    print("S-UI", "运行中" if active("s-ui.service") else "未运行")
    print("ViaZen 防护", "运行中" if active("viazen-guard.service") else "未运行")
    if STATE.exists() and os.geteuid() == 0:
        state = current()
        print("部署阶段", state.get("phase"), "订阅入口", "已开放本机防火墙" if state.get("public") else "仅限本机")
        print("公网连通性须由客户端所在网络复查。")


def trusted_open():
    return urllib.request.build_opener(HTTPSOnly(), urllib.request.ProxyHandler({}))


def public_ipv4():
    try:
        with trusted_open().open("https://api.ipify.org", timeout=6) as response:
            value = ipaddress.IPv4Address(response.read(64).decode("ascii").strip())
            return str(value) if value.is_global else ""
    except (ValueError, OSError):
        return ""


def valid_ip(value):
    try:
        result = ipaddress.IPv4Address(value)
    except ValueError as exc:
        raise Stop("请输入有效的公网 IPv4。") from exc
    if not result.is_global or result.is_multicast or result.is_reserved:
        raise Stop("此模式需要公网 IPv4，局域网或保留地址不可作为正式入口。")
    return str(result)


def dns_addresses(domain):
    try:
        return {str(ipaddress.ip_address(item[4][0])) for item in
                socket.getaddrinfo(domain, None, type=socket.SOCK_STREAM)}
    except socket.gaierror:
        return set()


def verify_direct_dns(domain, address):
    addresses = dns_addresses(domain)
    if addresses != {address}:
        observed = "、".join(sorted(addresses)) or "未解析"
        raise Stop(f"当前系统解析为 {observed}。灰云 IPv4 直连模式要求只解析到 {address}。")
    print("当前 DNS 与灰云直连配置匹配。仍需在客户端网络核对。")


def sub_host(state):
    return state.get("subscription_domain") or state["domain"]


def ip_identity(name):
    try:
        return ipaddress.ip_address(name)
    except ValueError:
        return None


def url_host(name):
    identity=ip_identity(name)
    return f"[{identity}]" if identity and identity.version==6 else name


def ingress(state, role):
    if role == "direct":
        return {"host": state["domain"], "listen": "0.0.0.0"}
    return state.get("ingress", {}).get(role)


def endpoint(state, role, local_port):
    entry = ingress(state, role)
    return entry["host"], (443 if role == "tunnel" else local_port)


def firewall_conflict():
    managed = ["firewalld.service"] if active("firewalld.service") else []
    if shutil.which("ufw"):
        status=operation(["ufw","status"],env=dict(os.environ,LC_ALL="C"),check=False)
        if status.returncode!=0 or not status.stdout.decode(errors="replace").startswith("Status: inactive"):
            managed.append("UFW")
    elif active("ufw.service"):
        managed.append("无法核实规则的 UFW")
    if shutil.which("nft"):
        result = operation(["nft","-j","list","ruleset"],check=False)
        if result.returncode != 0:
            raise Stop("无法读取 nftables 实际规则。")
        objects = json.loads(result.stdout)["nftables"]
        owned={"viazen_guard"}
        if (BASE/"fail2ban-owned").is_file():
            owned.add("viazen_f2b")
        if (BASE/"substore.nft").is_file(): owned.add("viazen_substore")
        if any("chain" in entry and entry["chain"].get("hook") in {"input", "output"}
                and entry["chain"].get("table") not in owned for entry in objects):
            managed.append("现有 nftables input/output 链")
    if managed:
        raise Stop("检测到已有防火墙：" + "、".join(managed) + "。初装需使用已核对的独立环境，原有规则继续由管理员管理。")


def used_ports():
    if not shutil.which("ss"):
        raise Stop("缺少 iproute2（ss）。")
    result = set()
    for line in output(["ss","-H","-lntu"]).splitlines():
        fields = line.split()
        if len(fields) >= 5:
            match = re.search(r":(\d+)$", fields[4])
            if match:
                result.add(int(match[1]))
    return result


def make_guard(state):
    uid = pwd.getpwnam(ACCOUNT).pw_uid
    port_set = [state["panel_port"]]
    if not state.get("public"):
        port_set.append(state["sub_port"])
    port_set.extend(state.get("staged", []))
    guarded = ", ".join(map(str, sorted(set(port_set))))
    private4 = ", ".join(item for item in BOUNDARY if ":" not in item)
    private6 = ", ".join(item for item in BOUNDARY if ":" in item)
    scope = []
    port_rules=state.get("port_rules",{})
    for proto in ("tcp","udp"):
        close=port_rules.get(proto,{}).get("closed",[])
        if close:
            scope.append(f'iifname != "lo" {proto} dport {{ {", ".join(map(str,close))} }} drop')
    edge_nodes=list(state.get("access", {}).values())
    if state.get("subscription_nets"):
        edge_nodes.append({"role":"cdn","port":state["sub_port"],**state["subscription_nets"]})
    for node in edge_nodes:
        if node["role"] == "cdn":
            for family in (4, 6):
                ranges = node.get(f"net{family}", [])
                proto = "ip" if family == 4 else "ip6"
                selector = f'{proto} saddr != {{ {", ".join(ranges)} }}' if ranges else f'meta nfproto ipv{family}'
                scope.append(f'iifname != "lo" {selector} tcp dport {node["port"]} drop')
            scope.append(f'iifname != "lo" udp dport {node["port"]} drop')
        elif node["role"] == "tunnel":
            for proto in ("tcp", "udp"):
                scope.append(f'iifname != "lo" {proto} dport {node["port"]} drop')
    strict=state.get("strict_firewall")
    if strict:
        opens={"tcp":set(strict["ssh"]+strict["extra_tcp"]),"udp":set()}
        if state.get("public"):
            opens["tcp"].add(state["sub_port"])
        for node in state.get("access",{}).values():
            if node["role"]=="tunnel":
                continue
            for proto in opens:
                if node["transport"] in (proto,"both"):
                    opens[proto].add(node["port"])
        for proto in opens:
            opens[proto].update(port_rules.get(proto,{}).get("allowed",[]))
        scope += ['iifname "lo" accept','ct state established,related accept',
                  'ip protocol icmp accept','meta l4proto ipv6-icmp accept',
                  'ip protocol udp udp sport 67 udp dport 68 accept',
                  'meta nfproto ipv6 udp sport 547 udp dport 546 accept']
        for proto,opened in opens.items():
            if opened:
                numbers=", ".join(map(str,sorted(opened)))
                scope.append(f'{proto} dport {{ {numbers} }} accept')
        scope.append("drop")
    scoped = "\n    ".join(scope)
    admin_gate=f'oifname "lo" meta skuid != 0 tcp dport {state["panel_port"]} drop' if state.get("admin_locked") else ""
    return f"""add table inet viazen_guard
delete table inet viazen_guard
table inet viazen_guard {{
  chain input {{
    type filter hook input priority -20; policy accept;
    iifname != "lo" tcp dport {{ {guarded} }} drop
    iifname != "lo" udp dport {{ {guarded} }} drop
    {scoped}
  }}
  chain egress {{
    type filter hook output priority -20; policy accept;
    {admin_gate}
    meta skuid {uid} ct state established,related accept
    meta skuid {uid} oifname "lo" ip daddr 127.0.0.53 udp dport 53 accept
    meta skuid {uid} oifname "lo" ip daddr 127.0.0.53 tcp dport 53 accept
    meta skuid {uid} fib daddr type local drop
    meta skuid {uid} ip daddr {{ {private4} }} drop
    meta skuid {uid} ip6 daddr {{ {private6} }} drop
  }}
}}
"""


def refresh_guard(state):
    rules = make_guard(state)
    with tempfile.TemporaryDirectory(dir=BASE) as temp:
        candidate = Path(temp) / "rules.nft"
        atomic(candidate, rules)
        operation(["nft","--check","-f",candidate], name="防火墙规则语法检查")
        operation(["nft","-f",candidate], name="应用 ViaZen 独立防火墙")
        atomic(GUARD, rules)
    operation(["nft","list","table","inet","viazen_guard"],name="复查实际防火墙规则")


def fetch_sui(path):
    with trusted_open().open(SUI_URL, timeout=40) as src, path.open("wb") as dest:
        hasher = hashlib.sha256()
        count = 0
        while chunk := src.read(1024 * 1024):
            count += len(chunk)
            if count > 180 * 1024**2:
                raise Stop("S-UI 安装包意外过大。")
            hasher.update(chunk)
            dest.write(chunk)
    if hasher.hexdigest() != SUI_SHA256:
        raise Stop("S-UI 安装包 SHA-256 不匹配，已停止。")


def install(options=None):
    mem, disk = platform_check()
    if STATE.exists() or BIN.parent.exists() or SUI_UNIT.exists() or Path("/usr/bin/s-ui").exists():
        raise Stop("已有 S-UI 或 ViaZen 记录，请用继续部署或维护菜单。")
    firewall_conflict()
    if not shutil.which("curl") or not shutil.which("ip") or not shutil.which("openssl"):
        raise Stop("请先从 Debian 软件源安装 curl、iproute2、openssl。")
    print("资源检查通过", f"内存 {mem} MiB，可用磁盘 {disk} MiB")
    if options is None:
        detected = public_ipv4()
        address = valid_ip(ask("公网 IPv4（NAT 请确认显式端口映射）",detected or None))
        domain = host(ask("节点和订阅使用的子域名（灰云，先手动解析）"))
        if dns_addresses(domain):
            verify_direct_dns(domain,address)
        label = ask("服务器标识（英文小写、数字和短横线）")
        options = {"address": address, "domain": domain, "label": label}
    address,domain,label=(options[k] for k in ("address","domain","label"))
    if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,24}",label):
        raise Stop("服务器标识格式不正确。")
    panel_port = port(ask("管理面板本机端口",2095))
    sub_port = port(ask("HTTPS 订阅端口",2096))
    if panel_port == sub_port or {panel_port, sub_port}.intersection(used_ports()):
        raise Stop("面板或订阅端口占用，请选择其他端口。")
    try:
        pwd.getpwnam(ACCOUNT)
    except KeyError:
        pass
    else:
        raise Stop("发现同名服务账户，请确认其现有用途。")
    if DB.exists() or CERTS.exists() or GUARD_UNIT.exists() or SUI_OVERRIDE.exists():
        raise Stop("发现既有配置目录或系统服务，已停止。")
    print(f"计划安装 S-UI {SUI_VERSION}，面板 {panel_port} 仅限本机。HTTPS 订阅 {sub_host(options)}:{sub_port} 校验后开放。")
    if not confirm("确认安装官方面板"):
        raise Stop("已取消安装。")
    BASE.mkdir(mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=BASE) as tmp:
        archive = Path(tmp)/"s-ui.tar.gz"
        print("正在下载和核验固定版 S-UI…",flush=True)
        fetch_sui(archive)
        if not shutil.which("nft"):
            print("正通过系统软件源安装 nftables…",flush=True)
            operation(["apt-get","update"],live=True,timeout=300)
            operation(["apt-get","install","-y","--no-install-recommends","nftables"],live=True,timeout=300)
        firewall_conflict()
        state = {"version":VERSION,"phase":"安装准备","domain":domain,"address":address,"label":label,
                 "panel_port":panel_port,"sub_port":sub_port,"panel_path":"app-"+secrets.token_hex(8),
                 "sub_path":"subscriptions","public":False,"staged":[],"plan":{},**options}
        save(state)
        operation(["useradd","--system","--user-group","--home-dir",DB,"--shell","/usr/sbin/nologin",ACCOUNT])
        account = pwd.getpwnam(ACCOUNT)
        DB.mkdir(mode=0o700)
        os.chown(DB,account.pw_uid,account.pw_gid)
        BIN.parent.mkdir(mode=0o755)
        BIN.parent.chmod(0o755)
        with tarfile.open(archive, "r:gz") as bundle:
            for filename,dest,mode in (("sui",BIN,0o755),("s-ui.service",SUI_UNIT,0o644)):
                member = bundle.getmember("s-ui/"+filename)
                if not member.isfile():
                    raise Stop("官方安装包结构异常。")
                atomic(dest,bundle.extractfile(member).read(),mode)
        atomic(BIN.parent / ".viazen", f"S-UI {SUI_VERSION}\n")
    bootstrap=secrets.token_urlsafe(32)
    verify_sui_version()
    as_sui("migrate",name="官方数据库初始化")
    as_sui("setting","-port",panel_port,"-path","/"+state["panel_path"]+"/",
           "-subPort",sub_port,"-subPath","/"+state["sub_path"]+"/",name="官网面板端口设置")
    state["admin_locked"]=True
    save(state)
    if b"reset admin credentials success" not in as_sui("admin","-username","viazen-admin","-password",bootstrap,name="官方管理员设置").stdout:
        raise Stop("临时管理员初始化未获官方确认。")
    atomic(SCRIPT,Path(sys.argv[1]).resolve().read_bytes(),0o700)
    atomic(SUI_OVERRIDE,f"""[Unit]
Requires=viazen-guard.service
After=viazen-guard.service
[Service]
User={ACCOUNT}
Group={ACCOUNT}
Environment=SUI_DB_FOLDER={DB}
ExecStart=
ExecStart=/bin/bash -c 'exec -a {DB}/sui {BIN}'
NoNewPrivileges=yes
ProtectSystem=strict
ProtectHome=true
ReadWritePaths={DB}
PrivateTmp=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
LimitNOFILE=65536
RestartSec=5s
""",0o644)
    atomic(GUARD_UNIT,f"""[Unit]
Description=ViaZen scoped S-UI traffic guard
After=network-pre.target nftables.service
Before=s-ui.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f {GUARD}
ExecReload=/usr/sbin/nft -f {GUARD}
[Install]
WantedBy=multi-user.target
""",0o644)
    refresh_guard(state)
    operation(["systemctl","daemon-reload"])
    operation(["systemctl","enable","--now","viazen-guard.service","s-ui.service"],name="启动面板和防护")
    if not active("s-ui.service") or not active("viazen-guard.service"):
        raise Stop("面板或防护服务异常。保留记录及保护规则，请先检查状态。")
    for attempt in range(50):
        try:
            with socket.create_connection(("127.0.0.1",panel_port),timeout=1):
                break
        except OSError:
            time.sleep(.2)
    password=secrets.token_urlsafe(32)
    change_admin(state,"viazen-admin",bootstrap,password)
    atomic(BASE/"initial-admin",f"viazen-admin\n{password}\n")
    state.pop("admin_locked")
    refresh_guard(state)
    state["phase"] = "等待官方 API 授权"
    save(state)
    if not state.get("wizard"):
        panel_info(state)
    return state


def panel_info(state, *, guided=False):
    port_number=state["panel_port"]
    print(f"在电脑新开终端，使用原 SSH 用户及服务器地址运行 ssh -NT -L {port_number}:127.0.0.1:{port_number} 用户@服务器")
    print(f"保持隧道运行，再用浏览器访问 http://127.0.0.1:{port_number}/{state['panel_path']}/")
    print("登录官方面板后，在设置的 API Token 页面创建短期 Token。")
    if guided:
        print("本向导会在当前会话等待 Token，授权后直接继续证书和批量部署。")
    else:
        print("可从主菜单查看初始管理员，随后选择「继续部署 / 批量新增」。")


class Panel:
    def __init__(self,state):
        verify_sui_version()
        self.state = state
        self.base = f"http://127.0.0.1:{state['panel_port']}/{state['panel_path']}/apiv2/"
        self.client = urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
        self.token = getpass.getpass("请粘贴官方 S-UI API Token（不会回显或保存）：").strip()
        if not re.fullmatch(r"[A-Za-z0-9_-]{24,100}",self.token):
            raise Stop("未输入有效的 Token。")
        self.call("settings")

    def call(self, route, form=None, *, upload=None):
        headers={"Token":self.token}
        body=urllib.parse.urlencode(form).encode() if form is not None else None
        if upload is not None:
            boundary=secrets.token_hex(18)
            headers["Content-Type"]="multipart/form-data; boundary="+boundary
            prefix=f'--{boundary}\r\nContent-Disposition: form-data; name="db"; filename="backup.db"\r\nContent-Type: application/octet-stream\r\n\r\n'
            body=prefix.encode()+upload+f"\r\n--{boundary}--\r\n".encode()
        request = urllib.request.Request(self.base+route,data=body,headers=headers)
        try:
            with self.client.open(request,timeout=18) as response:
                raw = response.read(12 * 1024**2 + 1)
                if len(raw) > 12 * 1024**2:
                    raise Stop("S-UI API 返回数据过大。")
                payload = json.loads(raw)
        except (OSError,ValueError):
            raise Stop(f"S-UI API 未能完成 {route.split('?')[0]}。") from None
        if not isinstance(payload,dict) or payload.get("success") is not True:
            raise Stop(f"S-UI 拒绝 {route.split('?')[0]}。请核对授权、输入及面板日志。")
        return payload.get("obj")

    def put(self, object_name, action, doc, client=None):
        form={"object":object_name,"action":action,"data":json.dumps(doc,ensure_ascii=False)}
        if client is not None:
            form["initUsers"]=str(client)
        return self.call("save",form)

    def rows(self, object_name):
        data=self.call(object_name)
        if isinstance(data,dict): return data.get(object_name) or []
        return data or []

    def inbound(self, identifier):
        found=self.call(f"inbounds?id={int(identifier)}")["inbounds"]
        if len(found)!=1:
            raise Stop("无法唯一确认 S-UI 入站。")
        return found[0]


def assert_ok_host(operation_list, *, name):
    result = operation(operation_list, name=name, check=False)
    if result.returncode != 0:
        raise Stop(name + "失败。")
    return result.stdout


def check_tls(chain, key, domain):
    try:
        data=chain.read_bytes()
        key_data=key.read_bytes()
    except OSError as exc:
        raise Stop("无法读取证书或私钥文件。") from exc
    if len(data)>300000 or len(key_data)>20000:
        raise Stop("证书或私钥大小异常。")
    blocks=PEM_RE.findall(data)
    if not blocks:
        raise Stop("没有找到 PEM 格式的证书。")
    with tempfile.TemporaryDirectory(dir=BASE) as temp:
        leaf=Path(temp)/"leaf.crt"
        leaf.write_bytes(blocks[0]+b"\n")
        intermediate=Path(temp)/"chain.crt"
        intermediate.write_bytes(b"\n".join(blocks[1:])+b"\n")
        alternative=assert_ok_host(["openssl","x509","-in",leaf,"-noout","-ext","subjectAltName"],name="检查证书 SAN")
        identity=ip_identity(domain)
        if not identity and b"DNS:" not in alternative:
            raise Stop("证书需要匹配的 DNS SAN。")
        if identity and b"IP Address:" not in alternative:
            raise Stop("证书需要匹配的 IP SAN。")
        verify_flag="-verify_ip" if identity else "-verify_hostname"
        opts=["-untrusted",intermediate] if len(blocks)>1 else []
        assert_ok_host(["openssl","verify","-CApath","/etc/ssl/certs","-purpose","sslserver",verify_flag,domain,*opts,leaf],name="证书链和服务身份检查")
        assert_ok_host(["openssl","x509","-in",leaf,"-checkend","86400","-noout"],name="有效期检查")
        cert_pub=assert_ok_host(["openssl","x509","-in",leaf,"-noout","-pubkey"],name="读取证书公钥")
        key_pub=assert_ok_host(["openssl","pkey","-in",key,"-passin","pass:","-pubout"],name="读取私钥公钥")
        if cert_pub!=key_pub:
            raise Stop("证书与私钥不匹配。")
    return data,key_data


def copy_tls(state,data,key_data):
    account=pwd.getpwnam(ACCOUNT)
    if not CERTS.exists():
        CERTS.mkdir(mode=0o750)
        os.chown(CERTS,0,account.pw_gid)
        CERTS.chmod(0o750)
    cert=CERTS/"fullchain.pem"
    key=CERTS/"privkey.pem"
    for path,content in ((cert,data),(key,key_data)):
        atomic(path,content,0o640)
        os.chown(path,0,account.pw_gid)
    return cert,key


def cloudflare(token, method, path, doc=None):
    req=urllib.request.Request("https://api.cloudflare.com/client/v4/"+path,method=method,
        data=json.dumps(doc).encode() if doc is not None else None,
        headers={"Authorization":"Bearer "+token,"Content-Type":"application/json"})
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect())
    try:
        with opener.open(req,timeout=12) as response:
            data=json.loads(response.read(1024**2))
    except (OSError,ValueError):
        raise Stop("Cloudflare API 请求失败。") from None
    if data.get("success") is not True:
        raise Stop("Cloudflare 拒绝操作，请核对 Zone Read 和限区域 DNS Edit。")
    return data["result"]


class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self,*_):
        return None


def protect_domain(name):
    # The reserved business zone and all its descendants are blocked without publishing its name.
    restricted = "765cd4a0cf582c5abf7bfb9dd3ce3cb626222ec9e4dd81c0ba7deb08efb58b8d"
    parts = name.split(".")
    if any(hashlib.sha256(".".join(parts[i:]).encode()).hexdigest() == restricted for i in range(len(parts)-1)):
        raise Stop("该业务域名及其子域不允许由 ViaZen 管理。")


def cloud_nets():
    try:
        with trusted_open().open("https://api.cloudflare.com/client/v4/ips",timeout=15) as response:
            official=json.loads(response.read(16384))
        if official.get("success") is not True:
            raise ValueError("unsuccessful public endpoint")
        listed=official["result"]
    except (OSError,ValueError,KeyError) as exc:
        raise Stop("无法读取 Cloudflare 官方公开回源地址表。现有直连保持可用。") from exc
    result = {}
    for family in (4, 6):
        try:
            nets=[ipaddress.ip_network(text) for text in listed[f"ipv{family}_cidrs"]]
        except (ValueError,KeyError,TypeError) as exc:
            raise Stop("Cloudflare 官方地址表格式不符合预期。") from exc
        if not nets or len(nets) > 128 or any(
                n.version != family or not n.is_global or n.prefixlen < (12 if family == 4 else 24)
                for n in nets):
            raise Stop("Cloudflare 官方回源网段无法验证。")
        result[f"net{family}"] = [str(n) for n in nets]
    return result


def verify_edge_dns(domain, nets):
    addresses = dns_addresses(domain)
    networks = [ipaddress.ip_network(n) for family in nets.values() for n in family]
    if not addresses or any(not any(ipaddress.ip_address(address) in n for n in networks) for address in addresses):
        raise Stop(f"{domain} 的解析不是可识别的 Cloudflare 边缘地址，橙云入口未启用。")
    print(domain, "解析匹配 Cloudflare 边缘。范围判断无法核实记录内容及实际代理开关。")


def dns_plan(state, roles):
    result = {}
    for role in roles:
        name = sub_host(state) if role == "subscription" else ingress(state,role)["host"]
        protect_domain(name)
        if role == "tunnel":
            uuid_text = ingress(state,role)["tunnel"]
            record = {"name":name,"type":"CNAME","content":uuid_text+".cfargotunnel.com","proxied":True}
        else:
            record = {"name":name,"type":"A","content":state["address"],"proxied":role=="cdn" or (role=="subscription" and state.get("subscription_front")=="cdn")}
        if name in result and result[name] != record:
            raise Stop("入口不能共用条件冲突的 DNS 记录。")
        result[name] = record
    return list(result.values())


def cf_route(zone, token):
    protect_domain(zone)
    zones=cloudflare(token,"GET","zones?"+urllib.parse.urlencode({"name":zone,"status":"active"}))
    if len(zones)!=1 or zones[0].get("name")!=zone or not re.fullmatch(r"[0-9a-f]{32}",zones[0].get("id","")):
        raise Stop("无法唯一确认指定 Cloudflare 区域。")
    return "zones/"+zones[0]["id"]+"/dns_records"


def record_matches(existing, wanted):
    return (existing.get("type") == wanted["type"] and existing.get("name") == wanted["name"]
            and str(existing.get("content")).rstrip(".").lower() == wanted["content"].rstrip(".").lower()
            and existing.get("proxied") is wanted["proxied"])


def dns_api_plan(zone, records, token, *, write):
    protect_domain(zone)
    for expected in records:
        protect_domain(expected["name"])
        head=expected["name"].split(".")[0]
        if not expected["name"].endswith("."+zone) or head in {"www","mail","smtp","imap","pop","autodiscover"}:
            raise Stop("只允许操作明确指定区域中的节点子域名。")
    route=cf_route(zone,token)
    missing=[]
    for record in records:
        query="?" + urllib.parse.urlencode({"name":record["name"],"per_page":100})
        matches=cloudflare(token,"GET",route+query)
        if not matches and write:
            missing.append(record)
        elif len(matches)!=1 or not record_matches(matches[0],record):
            raise Stop(f"{record['name']} 的 A、AAAA 或 CNAME 与计划不符，未覆盖任何已有记录。")
        else:
            print(record["name"],"现有记录一致。")
    added=[]
    try:
        for record in missing:
            made=cloudflare(token,"POST",route,dict(record,ttl=1 if record["proxied"] else 300))
            identifier=made.get("id","")
            if not re.fullmatch(r"[a-f0-9]{32}",identifier):
                raise Stop("Cloudflare 未返回可核对的新增记录编号。")
            added.append((identifier, record))
            if not record_matches(cloudflare(token,"GET",route+"/"+identifier),record):
                raise Stop("新增记录未通过回读验证。")
            print(record["name"],"创建并回读一致。")
    except (Stop,OSError,KeyboardInterrupt):
        for identifier,expected in reversed(added):
            try:
                if record_matches(cloudflare(token,"GET",route+"/"+identifier),expected):
                    cloudflare(token,"DELETE",route+"/"+identifier)
                    print(expected["name"],"本次新增记录已撤回。")
            except (Stop,OSError):
                print(expected["name"],"未能撤回，请在 Cloudflare 核对。")
        raise


def dns_workflow(state, roles):
    records=dns_plan(state,roles)
    for record in records:
        print(record["name"],record["type"],record["content"],"橙云" if record["proxied"] else "灰云")
    choice=ask("DNS 方式 1 手动，2 Cloudflare 校验并创建缺失记录，0 返回",1)
    if choice=="1":
        print("请按上述计划手动解析。脚本不会更改已有 DNS。")
        return
    if choice!="2":
        raise Stop("已取消 DNS 操作。")
    zone=host(state.get("zone") or ask("授权 Cloudflare DNS 区域"))
    protect_domain(zone)
    if not confirm(f"授权在 {zone} 仅创建上述缺少的节点记录"):
        raise Stop("已取消 DNS 操作。")
    token=getpass.getpass("限此区域的 Cloudflare Token：").strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{25,120}",token):
        raise Stop("请使用限范围的 Cloudflare Token。")
    dns_api_plan(zone,records,token,write=True)


def check_subscription_edge(name,address,zone,p):
    if p not in CDN_PORTS and p!=443:
        raise Stop("订阅端口不属于 Cloudflare 支持的 HTTPS 端口。")
    nets=cloud_nets()
    verify_edge_dns(name,nets)
    token=getpass.getpass("只读 Cloudflare Token（DNS、Zone Read、SSL 设置读取）：").strip()
    if not re.fullmatch(r"[A-Za-z0-9_-]{25,120}",token):
        raise Stop("橙云订阅须核对代理记录及 Full (strict)。")
    dns_api_plan(zone,[{"name":name,"type":"A","content":address,"proxied":True}],token,write=False)
    route=cf_route(zone,token).split("/dns_records",1)[0]
    value=cloudflare(token,"GET",route+"/settings/ssl")
    if value.get("value")!="strict":
        raise Stop("橙云订阅要求 Full (strict)，ViaZen 不修改区域 SSL 设置。")
    return nets


def check_public_subscription(url):
    opener=urllib.request.build_opener(NoRedirect(),urllib.request.ProxyHandler({}))
    try:
        with opener.open(url,timeout=10) as reply:
            if reply.status!=200 or not reply.read(1) or "no-store" not in reply.headers.get("Cache-Control","").lower() or reply.headers.get("CF-Cache-Status","").upper() in {"HIT","STALE","UPDATING"}:
                raise Stop("公网订阅未通过下载或私密缓存校验。")
    except OSError:
        raise Stop("公网订阅无法通过 HTTPS 下载，已隐藏私密 URL。") from None


def add_dns(state):
    roles=["direct","subscription"]+list(state.get("ingress",{}))
    dns_workflow(state,roles)


def check_connector(entry):
    cfg=Path(entry["config"])
    if not cfg.is_absolute() or not cfg.is_file():
        raise Stop("缺少已配置的 cloudflared 本地 JSON。")
    config=json.loads(cfg.read_text())
    if config.get("tunnel")!=entry["tunnel"]:
        raise Stop("本地连接器 JSON 的 Tunnel UUID 不匹配。")
    rules=config.get("ingress",[])
    exact=[rule for rule in rules if rule.get("hostname")==entry["host"]]
    if len(exact)!=1 or exact[0].get("service")!=f"https://127.0.0.1:{entry['port']}" or exact[0].get("path"):
        raise Stop("命名 Tunnel 缺少该独立域名到预定回环 HTTPS 端口的精确路由。")
    for rule in rules[:rules.index(exact[0])]:
        hostname=rule.get("hostname", "")
        if not hostname or (hostname.startswith("*.") and entry["host"].endswith(hostname[1:])):
            raise Stop("在精确 Tunnel 路由前存在会优先匹配的路由。")
    options={**config.get("originRequest",{}),**exact[0].get("originRequest",{})}
    if options.get("noTLSVerify") is True or options.get("originServerName")!=entry["host"] or options.get("matchSNItoHost"):
        raise Stop("Tunnel 回源必须验证证书并使用匹配的 originServerName。")
    if not active("cloudflared.service"):
        raise Stop("已配置的 cloudflared.service 未运行。")
    pid=int(output(["systemctl","show","cloudflared.service","-p","MainPID","--value"]))
    if pid<2:
        raise Stop("未发现实际运行的 cloudflared 进程。")
    argv=Path(f"/proc/{pid}/cmdline").read_bytes().decode().split("\0")
    paths=[arg.partition("=")[2] for arg in argv if arg.startswith("--config=")]
    paths += [argv[i+1] for i,arg in enumerate(argv[:-1]) if arg=="--config"]
    if paths!=[str(cfg)] or Path(argv[0]).name!="cloudflared":
        raise Stop("正在运行的连接器与指定 JSON 路径不一致。")
    metrics=config.get("metrics","")
    if not re.fullmatch(r"127\.0\.0\.1:[0-9]{1,5}",metrics):
        raise Stop("连接器配置需设置独立的回环 metrics。")
    with urllib.request.build_opener(NoRedirect(), urllib.request.ProxyHandler({})).open("http://"+metrics+"/ready",timeout=6) as reply:
        if reply.status!=200:
            raise Stop("连接器尚未准备就绪。")


def subscription(state,name,mode=None,*,external=False,reject=False):
    domain=sub_host(state)
    address=url_host(domain)
    url=f"https://{address}:{state['sub_port']}/{state['sub_path']}/{urllib.parse.quote(name,safe='')}"
    suffix="?format="+mode if mode in ("clash","json","happ") else ""
    if external:
        return url+suffix
    raw = socket.create_connection(("127.0.0.1",state["sub_port"]),timeout=8)
    try:
        with ssl.create_default_context().wrap_socket(raw,server_hostname=domain) as conn:
            request=(
                f"GET /{state['sub_path']}/{urllib.parse.quote(name,safe='')}{suffix} HTTP/1.1\r\n"
                f"Host: {address}:{state['sub_port']}\r\nUser-Agent: ViaZen/1.0\r\nConnection: close\r\n\r\n"
            )
            conn.sendall(request.encode("ascii"))
            response=http.client.HTTPResponse(conn)
            response.begin()
            if reject:
                if response.status not in (400,403,404):
                    raise Stop("未授权请求未被明确拒绝。")
                return b""
            if response.status!=200 or "no-store" not in (response.getheader("Cache-Control") or ""):
                raise Stop("订阅请求失败或缺少私密缓存控制。")
            result=response.read(8*1024**2+1)
            if len(result)>8*1024**2:
                raise Stop("订阅响应过大。")
            return result
    finally:
        raw.close()


def settings(panel,state,cert,key):
    expected={"webListen":"127.0.0.1","subListen":"0.0.0.0","subDomain":sub_host(state),
              "subCertFile":str(cert),"subKeyFile":str(key),"subEncode":"true",
              "subCustomHeaders":"Cache-Control: private, no-store\nReferrer-Policy: no-referrer"}
    existing=panel.call("settings")
    if any(existing.get(name)!=value for name,value in expected.items()):
        if state.get("public"):
            raise Stop("现有订阅服务与 ViaZen 记录不一致，请先核对面板。不会因新增入口重写或重启现有服务。")
        panel.put("settings","edit",expected)
        if any(panel.call("settings").get(name)!=value for name,value in expected.items()):
            raise Stop("官方订阅监听、证书或响应头的回读未通过。")
        operation(["systemctl","restart","s-ui.service"],name="应用面板与 HTTPS 订阅设置")
        for _ in range(20):
            try:
                panel.call("settings")
                break
            except Stop:
                time.sleep(.3)
        else:
            raise Stop("S-UI 重启后未就绪。")


def base_tls(state, cert, key):
    names=sorted({state["domain"],sub_host(state)})
    for domain in names:
        data=check_tls(cert,key,domain)
    return data


def certbot_version(executable):
    if not executable or not Path(executable).is_file():
        return ()
    found=re.search(r"certbot\s+(\d+)\.(\d+)",output([executable,"--version"],timeout=20))
    return tuple(map(int,found.groups())) if found else ()


def apt_candidate(package):
    report=output(["apt-cache","policy",package],env=dict(os.environ,LC_ALL="C"),timeout=15)
    match=re.search(r"(?m)^\s*Candidate:\s+(\S+)",report)
    return match[1] if match and match[1]!="(none)" else ""


def certbot_ip_support(binary,minimum):
    if certbot_version(binary)<minimum:
        return False
    help_text=output([binary,"--help","all"],timeout=25)
    return "--ip-address" in help_text and "--preferred-profile" in help_text


def certbot_select(ip_mode,dns,webroot=False):
    if ip_mode:
        minimum=(5,4) if webroot else (5,3)
        for binary in ("/usr/bin/certbot","/snap/bin/certbot"):
            if certbot_ip_support(binary,minimum):
                return binary
        # Prefer the native package when it already advertises IP support.
        candidate=apt_candidate("certbot")
        version=re.match(r"(?:\d+:)?(\d+)\.(\d+)",candidate)
        if version and tuple(map(int,version.groups()))>=minimum and not Path("/usr/bin/certbot").exists():
            operation(["apt-get","install","-y","--no-install-recommends","certbot"],live=True,timeout=240)
            if certbot_ip_support("/usr/bin/certbot",minimum):
                return "/usr/bin/certbot"
        if not confirm("安装 EFF 签发的 Certbot Snap，原有 Certbot 和证书保持独立"):
            raise Stop("可用 Certbot 缺少 IP 证书支持。")
        if not shutil.which("snap"):
            operation(["apt-get","update"],live=True,timeout=300)
            operation(["apt-get","install","-y","--no-install-recommends","snapd"],live=True,timeout=300)
        details=output(["snap","info","certbot"],env=dict(os.environ,LC_ALL="C"),timeout=35)
        if not re.search(r"(?m)^publisher:[ \t]+Certbot Project \(certbot-eff(?:✓|\*\*)?\)✓?[ \t]*$",details):
            raise Stop("无法核验 Snap Store 发布账号，未安装。")
        if not Path("/snap/bin/certbot").exists():
            operation(["snap","install","certbot","--classic"],live=True,timeout=210)
        if not certbot_ip_support("/snap/bin/certbot",minimum):
            raise Stop("签名发行渠道中的 Certbot 未通过 IP 证书能力检查。")
        return "/snap/bin/certbot"
    if not Path("/usr/bin/certbot").exists() or dns and not Path("/usr/lib/python3/dist-packages/certbot_dns_cloudflare").exists():
        packages=["certbot"]+["python3-certbot-dns-cloudflare"]*dns
        operation(["apt-get","update"],live=True,timeout=300)
        unavailable=[package for package in packages if not apt_candidate(package)]
        if unavailable:
            raise Stop("当前系统已启用的软件源没有 "+ "、".join(unavailable)+"。请核对本发行版官方组件或导入可信证书。")
        operation(["apt-get","install","-y","--no-install-recommends",*packages],live=True,timeout=240)
    return "/usr/bin/certbot"


@contextlib.contextmanager
def acme_firewall():
    if not STATE.is_file():
        yield
        return
    state=current()
    firewall_conflict()
    if not state.get("strict_firewall") or 80 in state["strict_firewall"]["extra_tcp"]:
        yield
        return
    unit="viazen-acme-fw-rescue"
    temporary={**state,"strict_firewall":dict(state["strict_firewall"],extra_tcp=[*state["strict_firewall"]["extra_tcp"],80])}
    operation(["systemd-run","--unit="+unit,"--on-active=10m","--timer-property=AccuracySec=1s",
               "/usr/sbin/nft","-f",GUARD],name="准备 TCP 80 定时回退")
    try:
        with tempfile.TemporaryDirectory(dir=BASE) as folder:
            trial=Path(folder)/"acme.nft"
            atomic(trial,make_guard(temporary))
            operation(["nft","--check","-f",trial])
            operation(["nft","-f",trial])
        yield
    finally:
        operation(["nft","-f",GUARD],name="恢复项目持久防火墙规则")
        operation(["systemctl","stop",unit+".timer"],check=False)


def acme_cli(executable):
    return [executable,"--config-dir",ACME/"config","--work-dir",ACME/"work","--logs-dir",ACME/"logs"]


def check_webroot(value,names):
    root=Path(value)
    if not root.is_absolute() or root.resolve(strict=True)!=root:
        raise Stop("Webroot 必须是本机真实绝对目录，不能经过符号链接。")
    check_dir=root/".well-known/acme-challenge"
    if not check_dir.is_dir() or check_dir.resolve(strict=True)!=check_dir:
        raise Stop("请先设置现有 HTTP 服务的 /.well-known/acme-challenge/ 路由和目录。")
    for directory in (check_dir,*check_dir.parents):
        status=directory.stat()
        if status.st_uid!=0 or status.st_mode&0o022:
            raise Stop("Webroot 路径及父目录须由 root 所有，且普通用户不可写。")
    token=secrets.token_urlsafe(24)
    proof=check_dir/token
    file=proof.open("xb")
    try:
        with file:
            file.write(token.encode())
            os.fchmod(file.fileno(),0o644)
        for name in names:
            conn=http.client.HTTPConnection("127.0.0.1",80,timeout=5)
            try:
                conn.request("GET","/.well-known/acme-challenge/"+token,headers={"Host":url_host(name)})
                response=conn.getresponse()
                if response.status!=200 or response.read(65)!=token.encode():
                    raise Stop("现有网站未通过 Webroot 路由实际读取验证，未申请证书。")
            finally:
                conn.close()
    finally:
        proof.unlink(missing_ok=True)
    return root


def verify_names(cert,key,names):
    for identity in names:
        data=check_tls(cert,key,identity)
    return data


def certificate_material(names, purpose, *, edge=False):
    ips=[name for name in names if ip_identity(name)]
    if ips and (len(ips)!=1 or len(names)!=1 or not ip_identity(ips[0]).is_global):
        raise Stop("公网 IP 证书当前每张只管理一个已确认 IP。")
    for name in names:
        protect_domain(name)
    choice=ask("证书方式 2 智能自动申请；1 高级导入；3 强制 DNS-01；4 现有 HTTP Webroot",2)
    if choice=="1":
        cert=Path(ask("证书完整链文件"))
        key=Path(ask("私钥文件路径"))
        return verify_names(cert,key,names),"import"
    if choice not in ("2","3","4") or (choice=="3" and ips) or (choice=="4" and edge):
        raise Stop("所选验证方式不适用。IP 证书使用公开 HTTP-01。")
    dns=bool((edge or choice=="3") and not ips)
    webroot=None
    if choice=="4":
        webroot=check_webroot(ask("现有 HTTP 验证路由对应的 Webroot 绝对路径"),names)
    elif not dns and 80 in used_ports():
        raise Stop("TCP 80 已被占用。请使用现有 HTTP Webroot、适用的 DNS-01 或导入证书。")
    email=ask("Let's Encrypt 邮箱")
    if not re.fullmatch(r"[^@\s]+@[^@\s]+\.[^@\s]+",email):
        raise Stop("请输入有效邮箱。")
    print("待签发身份", "、".join(names))
    if not dns:
        print("请确认公网 TCP 80、NAT 或云安全组实际可达，并确认这些地址由你控制。")
    if not confirm("确认签发和 Let's Encrypt 服务条款"):
        raise Stop("已取消签发。")
    executable=certbot_select(bool(ips),dns,bool(webroot))
    name=purpose+"-"+hashlib.sha256(",".join(names).encode()).hexdigest()[:20]
    record=ACME/"registry"/(name+".json")
    live=ACME/"config/live"/name
    if record.is_file():
        item=json.loads(record.read_text())
        if item["names"]!=list(names) or item["purpose"]!=purpose:
            raise Stop("证书记录不匹配。")
        return verify_names(live/"fullchain.pem",live/"privkey.pem",names),"acme:"+name
    auth=[]
    credential=ACME/"tokens"/(name+".ini")
    if dns:
        token=getpass.getpass("限目标 DNS 区域的 Cloudflare Token（不回显）：").strip()
        if not re.fullmatch(r"[A-Za-z0-9_-]{25,120}",token):
            raise Stop("Token 格式不正确。")
        atomic(credential,"dns_cloudflare_api_token = "+token+"\n")
        auth=["--dns-cloudflare","--dns-cloudflare-credentials",credential,"--dns-cloudflare-propagation-seconds","60"]
    elif webroot:
        auth=["--webroot","--webroot-path",webroot]
    else:
        auth=["--standalone","--preferred-challenges","http","--http-01-address","0.0.0.0"]
    identity=["--ip-address",ips[0],"--preferred-profile","shortlived"] if ips else [
        part for identity in names for part in ("-d",identity)]
    args=[*acme_cli(executable),"certonly","--non-interactive","--agree-tos","--email",email,"--cert-name",name,*auth,*identity]
    try:
        with (contextlib.nullcontext() if dns else acme_firewall()):
            operation(args,live=True,timeout=420,name="可信证书签发")
        data=verify_names(live/"fullchain.pem",live/"privkey.pem",names)
    except (Stop,OSError,KeyboardInterrupt):
        if dns and not live.exists():
            credential.unlink(missing_ok=True)
        raise
    atomic(record,json.dumps({"names":list(names),"purpose":purpose,"executable":executable,"dns":dns,
                              "webroot":str(webroot) if webroot else ""}))
    return data,"acme:"+name


def bind_certificate(source,cert,key,service,domain,local_port,probe="tls"):
    if not source.startswith("acme:"):
        return
    record=ACME/"registry"/(source[5:]+".json")
    managed=json.loads(record.read_text())
    targets={"cert":str(cert),"key":str(key),"service":service,"domain":domain,"port":local_port,"probe":probe}
    if all(managed.get(k)==v for k,v in targets.items()) and active("viazen-acme.timer"):
        return
    managed.update(targets)
    atomic(record,json.dumps(managed))
    atomic(UNITS/"viazen-acme.service",f"""[Unit]
Description=ViaZen managed ACME renewal
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=/bin/bash {SCRIPT} acme-renew
""",0o644)
    atomic(UNITS/"viazen-acme.timer","""[Unit]
Description=Check ViaZen certificates four times daily
[Timer]
OnCalendar=*-*-* 00,06,12,18:12:00
Persistent=true
RandomizedDelaySec=15m
[Install]
WantedBy=timers.target
""",0o644)
    operation(["systemctl","daemon-reload"])
    operation(["systemctl","enable","--now","viazen-acme.timer"],name="启用项目证书续期计时器")


def acme_renew():
    with shell_lock():
        failures=[]
        for path in sorted((ACME/"registry").glob("*.json")):
            item=json.loads(path.read_text())
            if not item.get("cert") or not active(item["service"]):
                continue
            if item["purpose"]=="native" and current().get("certificate_source")!="acme:"+path.stem:
                continue
            cert,key=Path(item["cert"]),Path(item["key"])
            live=ACME/"config/live"/path.stem
            old=[cert.read_bytes(),key.read_bytes()]
            permissions=[p.stat() for p in (cert,key)]
            changed=False
            try:
                if item.get("webroot"):
                    check_webroot(item["webroot"],item["names"])
                elif not item["dns"] and 80 in used_ports():
                    if operation(["openssl","x509","-in",cert,"-checkend","172800","-noout"],check=False).returncode != 0:
                        raise Stop("TCP 80 被占用，续期受阻。")
                    continue
                with (contextlib.nullcontext() if item["dns"] else acme_firewall()):
                    operation([*acme_cli(item["executable"]),"renew","--cert-name",path.stem,"--quiet"],timeout=470,name="续期")
                data=verify_names(live/"fullchain.pem",live/"privkey.pem",item["names"])
                if list(data)==old:
                    continue
                changed=True
                for output_path,blob,mode in zip((cert,key),data,permissions):
                    atomic(output_path,blob,mode.st_mode&0o777)
                    os.chown(output_path,mode.st_uid,mode.st_gid)
                operation(["systemctl","restart",item["service"]],name="应用验证通过的新证书")
                if item["purpose"]=="native" and active("viazen-substore-bridge.service"):
                    operation(["systemctl","restart","viazen-substore-bridge.service"],name="同步同机桥接证书")
                for attempt in range(20):
                    try:
                        if item["probe"]=="subscription":
                            state=current()
                            subscription(state,state["client_name"])
                        else:
                            readiness({"host":item["domain"]},item["port"])
                        break
                    except (OSError,Stop):
                        if attempt==19: raise Stop("服务验证失败。")
                        time.sleep(.4)
            except (OSError,Stop):
                if changed:
                    for output_path,blob,mode in zip((cert,key),old,permissions):
                        atomic(output_path,blob,mode.st_mode&0o777)
                        os.chown(output_path,mode.st_uid,mode.st_gid)
                    operation(["systemctl","restart",item["service"]],check=False)
                    if item["purpose"]=="native" and active("viazen-substore-bridge.service"):
                        operation(["systemctl","restart","viazen-substore-bridge.service"],check=False)
                print("证书续期检查失败，活动证书保留",item["purpose"],file=sys.stderr)
                failures.append(item["purpose"])
        if failures:
            raise Stop("有证书续期未通过。计时器下次将安全重试。")


def certificate(state):
    names=sorted({state["domain"],sub_host(state)})
    data,source=certificate_material(names,"native",edge=state.get("subscription_front")=="cdn")
    state["certificate_source"]=source
    return copy_tls(state,*data)


def renew_hook():
    require_root()
    if not STATE.exists(): return
    state=current()
    source=state.get("certificate_source","")
    if not source.startswith("viazen-") or state.get("phase")!="就绪": return
    expected=Path("/etc/letsencrypt/live")/source
    if os.environ.get("RENEWED_LINEAGE")!=str(expected): return
    with shell_lock():
        cert=CERTS/"fullchain.pem"
        key=CERTS/"privkey.pem"
        previous=(cert.read_bytes(),key.read_bytes())
        data=base_tls(state,expected/"fullchain.pem",expected/"privkey.pem")
        try:
            copy_tls(state,*data)
            operation(["systemctl","restart","s-ui.service"],name="续期后安全重载")
            for _ in range(24):
                try:
                    subscription(state,state["client_name"])
                    break
                except (Stop,OSError):
                    time.sleep(.4)
            else:
                raise Stop("S-UI 的 HTTPS 订阅未恢复。")
        except (Stop,OSError):
            copy_tls(state,*previous)
            operation(["systemctl","restart","s-ui.service"],check=False)
            raise Stop("续期验证失败，已恢复上一套证书。") from None


def official_backup():
    require_root()
    snapshot=current()
    verify_sui_version()
    folder=BASE/"backups"
    folder.mkdir(mode=0o700,exist_ok=True)
    account=pwd.getpwnam(ACCOUNT)
    with tempfile.TemporaryDirectory(prefix="viazen-backup-") as temp:
        os.chown(temp,account.pw_uid,account.pw_gid)
        scratch=Path(temp)/"backup.db"
        as_sui("backup","-output",scratch,name="官方数据库备份")
        if scratch.is_symlink() or not scratch.is_file():
            raise Stop("官方备份未生成可用文件。")
        data=scratch.read_bytes()
    if not data.startswith(b"SQLite format 3\0"):
        raise Stop("官方备份未返回有效数据库。")
    name=folder/("sui-"+time.strftime("%Y%m%d-%H%M%S")+"-"+secrets.token_hex(2)+".db")
    atomic(name,data)
    atomic(name.with_suffix(".json"),json.dumps({"sui":SUI_VERSION,"sha256":hashlib.sha256(data).hexdigest(),"state":snapshot},ensure_ascii=False))
    print("已备份到",name,"其中包含敏感配置，请妥善保管。")
    return name


def backup_project():
    import io
    if not confirm("创建仅 root 可读的未加密恢复包，内含节点、私钥及订阅秘密"):
        return
    db=official_backup()
    folder=db.parent
    dest=db.with_suffix(".tar.gz")
    export={}
    if SUBSTATE.exists():
        sub=json.loads(SUBSTATE.read_text())
        if sub.get("owned"):
            api=SubStore(sub)
            export={key:api.call("/api/"+key) for key in ("subs","collections")}
    with tempfile.TemporaryDirectory(dir=folder) as temp:
        archive=Path(temp)/"recovery.tar.gz"
        with tarfile.open(archive,"w:gz") as bundle:
            for path in (db,db.with_suffix(".json"),SCRIPT):
                if path.is_file():
                    bundle.add(path,arcname=str(path).lstrip("/"),recursive=False)
            for root in (BASE,CERTS):
                for directory,dirs,files in os.walk(root,followlinks=False):
                    dirs[:]=[d for d in dirs if Path(directory,d)!=folder and not Path(directory,d).is_symlink()]
                    for file in files:
                        item=Path(directory,file)
                        if item.is_symlink() and not item.resolve().is_relative_to(root):
                            raise Stop("恢复包遇到指向项目外部的链接，请单独备份。")
                        if item.is_file() and not file.endswith(".lock"):
                            bundle.add(item,arcname=str(item).lstrip("/"),recursive=False)
            units=("viazen-acme.service","viazen-acme.timer","viazen-aggregate.service","viazen-guard.service","viazen-remote-panel.service","viazen-substore-bridge.service","viazen-substore-guard.service","viazen-substore.service","viazen-substore.service.d/61-local-bridge.conf")
            for unit in [SUI_UNIT,SUI_OVERRIDE,*(UNITS/name for name in units),Path("/etc/fail2ban/jail.d/99-viazen-ssh.local")]:
                if unit.is_file() and not unit.is_symlink():
                    bundle.add(unit,arcname=str(unit).lstrip("/"),recursive=False)
            if export:
                data=json.dumps(export,ensure_ascii=False).encode()
                entry=tarfile.TarInfo("official-substore/sources-and-collections.json")
                entry.size=len(data)
                entry.mode=0o600
                bundle.addfile(entry,io.BytesIO(data))
        archive.chmod(0o600)
        with archive.open("rb") as stream:
            digest=hashlib.file_digest(stream,"sha256").hexdigest()
        archive.replace(dest)
        atomic(dest.with_suffix(".sha256"),digest+"  "+dest.name+"\n")
    print("本机恢复包",dest,"。跨机恢复须逐模块核对版本、权限和端口后再导入。")


def restore(state):
    if not (((state.get("public") or state.get("ip_light") and state.get("plan")) and not state.get("staged")) or state.get("phase")=="恢复待验证"):
        raise Stop("只恢复已就绪且无待恢复批次的本机安装。")
    directory=BASE/"backups"
    choices=sorted(directory.glob("sui-*.db"),reverse=True)
    choices=[p for p in choices if p.with_suffix(".json").is_file()][:12]
    if not choices:
        raise Stop("未找到有完整校验信息的 ViaZen 备份。")
    for i,path in enumerate(choices,1): print(i,path.name)
    selected=ask("选择恢复编号")
    if not selected.isascii() or not selected.isdigit() or not 1<=int(selected)<=len(choices):
        raise Stop("备份编号无效。")
    path=choices[int(selected)-1]
    meta=json.loads(path.with_suffix(".json").read_text())
    candidate=meta["state"]
    ready=candidate.get("public") or candidate.get("ip_light") and candidate.get("plan")
    if meta["sui"]!=SUI_VERSION or not ready or candidate.get("admin_locked") or candidate.get("staged") or sub_host(candidate)!=sub_host(state) or any(candidate.get(k)!=state.get(k) for k in ("version","address","domain","panel_port","sub_port","sub_path","panel_path","certificate_source","client_name","ip_light")):
        raise Stop("只支持同版本、同域名证书来源及同端口的已就绪备份。")
    if path.stat().st_size>64*1024**2:
        raise Stop("数据库超过 ViaZen 的恢复大小上限，请用官方面板处理。")
    data=path.read_bytes()
    if hashlib.sha256(data).hexdigest()!=meta["sha256"] or not data.startswith(b"SQLite format 3\0"):
        raise Stop("数据库完整性校验失败。")
    if not confirm("恢复会替换当前面板数据库，并回到备份时的手工更改和节点。先备份当前配置再继续"):
        return
    panel=Panel(state)
    safety=official_backup()
    operation(["systemctl","is-active","viazen-guard.service"],name="恢复前防火墙检查")
    isolation={**state,"public":False,"staged":sorted(set(state["plan"].values())|set(candidate["plan"].values())),"phase":"恢复待验证"}
    refresh_guard(isolation)
    save(isolation)
    try:
        panel.call("importdb",upload=data)
        operation(["systemctl","restart","s-ui.service"],name="恢复后重启官方面板")
        for _ in range(25):
            try:
                rows=panel.rows("inbounds")
                break
            except Stop:
                time.sleep(.4)
        else:
            raise Stop("恢复后 API 授权未能继续。请核对备份中的 Token。")
        active_rows={x["tag"]:x.get("listen_port") for x in rows}
        if any(active_rows.get(tag)!=p for tag,p in candidate["plan"].items()):
            raise Stop("恢复后的入站与备份记录不符。")
        if candidate.get("public"):
            subscription(candidate,candidate["client_name"])
        else:
            for item in candidate.get("access",{}).values():
                transports=("tcp","udp") if item["transport"]=="both" else (item["transport"],)
                if any((t,item["port"]) not in listeners() for t in transports):
                    raise Stop("轻量节点恢复后缺少相应监听。")
        refresh_guard(candidate)
        save(candidate)
    except (Stop,OSError):
        print("恢复未完成验证，相关端口仍受保护。恢复前的备份位于",safety)
        raise
    print("官方恢复通过入站和当前模式的本机复查。公网需另测。")

def renew_check(state):
    cert=CERTS/"fullchain.pem"
    key=CERTS/"privkey.pem"
    base_tls(state,cert,key)
    mode=state.get("certificate_source","")
    if mode=="import":
        print("当前使用导入的证书。请在到期前按原签发方式更新。")
    elif mode.startswith("acme:"):
        print("ViaZen 独立 ACME 续期计时器", "运行中" if active("viazen-acme.timer") else "未运行，请由管理员检查。")
    else:
        print("Certbot 自动续期由系统计时器执行，状态",
              "运行中" if active("certbot.timer") else "未运行，请由管理员检查。")
    print("域名、剩余有效期、信任链和私钥均通过检查。")


def validate_reality_target(name,state):
    if name==state["domain"]:
        raise Stop("Reality 握手目标须是已获准单独使用的 TLS 站点。")
    addresses=dns_addresses(name)
    if not addresses or any(not ipaddress.ip_address(x).is_global for x in addresses):
        raise Stop("Reality 握手目标必须解析为公网地址。")
    config=ssl.create_default_context()
    config.minimum_version=ssl.TLSVersion.TLSv1_3
    config.set_alpn_protocols(["h2"])
    with socket.create_connection((name,443),timeout=8) as raw:
        with config.wrap_socket(raw,server_hostname=name) as channel:
            if channel.selected_alpn_protocol()!="h2":
                raise Stop("Reality 握手目标未通过 TLS 1.3 和 HTTP/2 检查。")


def mode_selection(ip_mode=False):
    recommended=IP_CANDIDATES if ip_mode else LOCAL_TESTED
    light=("reality","ss2022") if ip_mode else LIGHT
    print(f"1 推荐 {len(recommended)} 种  2 轻量 {len(light)} 种  3 全部兼容  4 自定义")
    choice=ask("方案",1)
    if choice=="1":
        return [(k,1) for k in recommended]
    if choice=="3":
        return [(k,1) for k in ALL_COMPATIBLE if not ip_mode or k in IP_CANDIDATES]
    if choice=="2":
        return [(k,1) for k in light]
    if choice!="4":
        raise Stop("无效方案。")
    for key,(description,_,_) in NAMES.items():
        print(key,description)
    requested=ask("按逗号选择，如 hy2,tuic,ws*2").split(",")
    output_modes={}
    for value in requested:
        mode,sep,multiplier=value.strip().partition("*")
        if mode not in NAMES or (ip_mode and mode not in IP_CANDIDATES) or (sep and (not multiplier.isascii() or not multiplier.isdigit())):
            raise Stop("发现未知协议或数量。")
        count=int(multiplier) if sep else 1
        if not 1<=count<=8 or mode in output_modes:
            raise Stop("每个协议可选 1 到 8 个节点，每个协议只填写一次。")
        output_modes[mode]=count
    return list(output_modes.items())


def plan_nodes(state,panel,modes,role="direct"):
    old={item["tag"]:item for item in panel.rows("inbounds")}
    taken=used_ports() | {item["listen_port"] for item in old.values() if item.get("listen_port")}
    taken.update((state["panel_port"],state["sub_port"]))
    taken.update(p for rule in state.get("port_rules",{}).values() for p in rule.get("closed",[]))
    result=[]
    for key,count in modes:
        for number in range(1,count+1):
            entry_prefix="" if role=="direct" else role+"-"
            tag=f"viazen-{state['label']}-{entry_prefix}{key}-{number:02d}"
            if tag in old:
                print(tag,"已存在，保留所有面板设置。")
                continue
            candidate=next((p for p in range(24401,24591) if p not in taken),None)
            if candidate is None:
                raise Stop("默认端口范围已无空闲端口，可在自定义方案指定其他端口。")
            chosen=port(ask(f"{NAMES[key][0]} 第 {number} 个节点端口",candidate)) if role=="direct" else ingress(state,role)["port"]
            if chosen in taken:
                raise Stop(f"端口 {chosen} 已占用。未开始写入。")
            taken.add(chosen)
            result.append((key,tag,chosen))
    return result


def keypair(panel):
    items=panel.call("keypairs?k=reality")
    if not isinstance(items,list) or len(items)!=2:
        raise Stop("官方 API 未返回 Reality 密钥。")
    result=[str(item).partition(": ")[2] for item in items]
    if any(not re.fullmatch(r"[A-Za-z0-9_-]{43}",value) for value in result):
        raise Stop("官方生成的 Reality 密钥格式不符。")
    return result


def tls_profile(panel,state,cert,key,target="",role="direct"):
    title=" TLS" if role=="direct" else " "+role.upper()+" TLS"
    name="ViaZen "+state["label"]+(" Reality" if target else title)
    existing=[i for i in panel.rows("tls") if i["name"]==name]
    if len(existing)>1:
        raise Stop("存在同名 TLS 模板，请从面板核对。")
    if existing:
        saved=existing[0]
        if target:
            if saved.get("server",{}).get("reality",{}).get("handshake",{}).get("server")!=target:
                raise Stop("现有 Reality 模板与选择的目标不符，已保留旧配置。")
        elif saved.get("server",{}).get("certificate_path")!=str(cert):
            raise Stop("现有 TLS 模板由其他路径管理，已保留旧配置。")
        return saved["id"], False
    if target:
        private,public=keypair(panel)
        short=secrets.token_hex(8)
        srv={"enabled":True,"server_name":target,
             "reality":{"enabled":True,"handshake":{"server":target,"server_port":443},"private_key":private,"short_id":[short]}}
        cli={"enabled":True,"server_name":target,"utls":{"enabled":True,"fingerprint":"chrome"},
             "reality":{"enabled":True,"public_key":public,"short_id":short}}
    else:
        srv={"enabled":True,"certificate_path":str(cert),"key_path":str(key)}
        cli={"enabled":True,"server_name":ingress(state,role)["host"]}
    panel.put("tls","new",{"name":name,"server":srv,"client":cli})
    matches=[x for x in panel.rows("tls") if x["name"]==name and x.get("server")==srv]
    if len(matches)!=1:
        raise Stop("TLS 记录未通过回读验证。")
    return matches[0]["id"], True


def native_client(panel,state,needed=()):
    client=state.get("client_name")
    if not client:
        client=secrets.token_urlsafe(30)
        state["client_name"]=client
        save(state)
    rows=[entry for entry in panel.rows("clients") if entry.get("name")==client]
    if rows:
        if len(rows)!=1 or not rows[0].get("enable"):
            raise Stop("原有订阅客户端被停用或出现重名，已保留面板配置。")
        identifier=rows[0]["id"]
        if "trojan" in needed:
            detail=panel.call(f"clients?id={identifier}")["clients"]
            if len(detail)!=1 or not isinstance(detail[0].get("config"),dict):
                raise Stop("无法读取既有订阅客户端的认证配置。")
            row=detail[0]
            if "trojan" not in row["config"]:
                config={**row["config"],"trojan":{"name":client,"password":secrets.token_urlsafe(28)}}
                panel.put("clients","edit",dict(row,config=config))
                actual=panel.call(f"clients?id={identifier}")["clients"][0]
                if actual.get("config")!=config or actual.get("inbounds")!=row.get("inbounds"):
                    raise Stop("扩展 Trojan 凭据后回读不匹配。请从备份核对。")
        return identifier
    if state.get("public"):
        raise Stop("原订阅客户端已被修改或删除。应由管理员检查，ViaZen 不重置授权。")
    configs={k:{"name":client,"password":secrets.token_urlsafe(28)} for k in ("hysteria2","anytls","trojan")}
    configs["tuic"]={"name":client,"uuid":str(uuid.uuid4()),"password":secrets.token_urlsafe(28)}
    configs["vless"]={"name":client,"uuid":str(uuid.uuid4()),"flow":"xtls-rprx-vision"}
    configs["naive"]={"username":client,"password":secrets.token_urlsafe(28)}
    configs["shadowsocks16"]={"name":client,"password":base64.b64encode(secrets.token_bytes(16)).decode()}
    panel.put("clients","new",{"name":client,"enable":True,"inbounds":[],"links":[],"config":configs,"remark":state["label"]})
    rows=[entry for entry in panel.rows("clients") if entry.get("name")==client and entry.get("enable")]
    if len(rows)!=1:
        raise Stop("未能确认新的订阅客户端。")
    return rows[0]["id"]


def inbound_data(state,mode,tag,port_number,cert_id,reality_id,role="direct"):
    name,published_port=endpoint(state,role,port_number)
    node={"tag":tag,"type":NAMES[mode][1],"enable":True,"listen":ingress(state,role)["listen"],"listen_port":port_number,
          "tls_id":0 if mode=="ss2022" else reality_id if mode=="reality" else cert_id,
          "addrs":[{"server":name,"server_port":published_port}]}
    if mode=="tuic":
        node["congestion_control"]="cubic"
    elif mode=="ss2022":
        node.update(method="2022-blake3-aes-128-gcm",password=base64.b64encode(secrets.token_bytes(16)).decode())
    elif mode=="ws":
        node["transport"]={"type":"ws","path":"/"+secrets.token_hex(12)}
    elif mode=="naive":
        node["network"]="tcp"
    return node


def verify_subscriptions(state,wanted):
    raw=subscription(state,state["client_name"])
    links=base64.b64decode(raw,validate=True).decode().splitlines()
    if not links or any("://" not in line for line in links):
        raise Stop("官方 URI / Base64 输出无节点或格式异常。")
    sing=json.loads(subscription(state,state["client_name"],"json"))
    nodes=sing.get("outbounds") if isinstance(sing,dict) else []
    if not isinstance(nodes,list):
        raise Stop("官方 sing-box 输出没有 outbounds。")
    by_port={(node.get("server"),node.get("server_port"),node.get("type")) for node in nodes if isinstance(node,dict)
             and not (node.get("tls") or {}).get("insecure")}
    if not wanted.issubset(by_port):
        raise Stop("官方 sing-box 输出缺少预期服务器、入站端口或协议。")
    yaml=subscription(state,state["client_name"],"clash")
    if not re.search(br"(?m)^proxies:\s*$",yaml):
        raise Stop("官方 Clash / Mihomo 输出缺少节点列表。")
    subscription(state,secrets.token_urlsafe(30),reject=True)
    return len(links)


def check_listeners(state,planned):
    if set((state["panel_port"],state["sub_port"])) - used_ports():
        raise Stop("面板或订阅服务没有监听。")
    for key,tag,port_number in planned:
        expected=("tcp","udp") if NAMES[key][2]=="both" else (NAMES[key][2],)
        for transport in expected:
            listing=output(["ss","-H","-lnt" if transport=="tcp" else "-Hlnu",f"sport = :{port_number}"])
            if not listing:
                raise Stop(f"{tag} 未发现预期的 {transport.upper()} 监听。")


def edge_certificate(state,role):
    entry=ingress(state,role)
    location=CERTS/role
    cert,key=location/"fullchain.pem",location/"privkey.pem"
    if cert.exists() and key.exists():
        check_tls(cert,key,entry["host"])
        return cert,key,entry.get("certificate_source","import")
    print("回源证书须覆盖",entry["host"],"并由系统信任。")
    data,source=certificate_material([entry["host"]],role,edge=role in ("cdn","tunnel"))
    account=pwd.getpwnam(ACCOUNT)
    location.mkdir(mode=0o750,exist_ok=True)
    os.chown(location,0,account.pw_gid)
    location.chmod(0o750)
    for path,blob in zip((cert,key),data):
        atomic(path,blob,0o640)
        os.chown(path,0,account.pw_gid)
    entry["certificate_source"]=source
    save(state)
    return cert,key,source


def readiness(entry,origin_port):
    ctx=ssl.create_default_context()
    with socket.create_connection(("127.0.0.1",origin_port),timeout=5) as raw:
        with ctx.wrap_socket(raw,server_hostname=entry["host"]):
            pass


def batch(modes=None,role="direct",panel=None,*,show=True,upgrade_ip=False):
    require_root()
    state=current()
    if state.get("phase")=="安装准备" or not active("s-ui.service") or not active("viazen-guard.service"):
        raise Stop("面板或保护服务未就绪。请先检查实际状态。")
    if state.get("staged"):
        raise Stop("上次写入仍处于隔离状态。请核对面板和备份后运行维护菜单的中断恢复。")
    firewall_conflict()
    entry=ingress(state,role)
    if entry is None:
        raise Stop("该入口尚未配置。")
    protect_domain(entry["host"])
    protect_domain(sub_host(state))
    sub_nets=None
    if state.get("subscription_front")=="cdn":
        if state.get("public"):
            sub_nets=state["subscription_nets"]
        else:
            sub_nets=check_subscription_edge(sub_host(state),state["address"],state["zone"],state["sub_port"])
    elif not ip_identity(sub_host(state)):
        verify_direct_dns(sub_host(state),state["address"])
    nets={}
    if role=="direct":
        if entry["host"]!=sub_host(state) and not ip_identity(entry["host"]):
            verify_direct_dns(entry["host"],state["address"])
    elif role=="domain":
        if not state.get("public"):
            raise Stop("请先使原订阅就绪；当前迁移保留其独立证书和端口。")
        verify_direct_dns(entry["host"],state["address"])
    else:
        if not state.get("public"):
            raise Stop("请先完成直连订阅，再启用可选入口。")
        if role=="cdn" and (entry["port"] not in CDN_PORTS or not confirm("已为该域名确认 Full (strict)、WebSocket 与服务条款")):
            raise Stop("CDN 回源要求未确认。")
        nets=cloud_nets()
        verify_edge_dns(entry["host"],nets)
        if role=="tunnel":
            token=getpass.getpass("Cloudflare 只读 DNS Token（确认 Tunnel CNAME）：").strip()
            if not state.get("zone") or not re.fullmatch(r"[A-Za-z0-9_-]{25,120}",token):
                raise Stop("命名 Tunnel 须核对官方 DNS 记录。")
            dns_api_plan(state["zone"],dns_plan(state,[role]),token,write=False)
            check_connector(entry)
    panel=panel or Panel(state)
    ip_mode=role=="direct" and bool(ip_identity(entry["host"]))
    modes=(modes if modes is not None else mode_selection(ip_mode)) if role=="direct" else [("ws",1)]
    if ip_mode and any(code not in IP_CANDIDATES for code,_ in modes):
        raise Stop("请求的节点超出 IP 模式兼容范围。")
    planned=plan_nodes(state,panel,modes,role)
    if not planned and not (ip_mode and not state.get("public") and state["plan"]):
        print("所选节点均已存在。原面板配置保持不变。")
        return
    reality_target=""
    if any(mode=="reality" for mode,_,_ in planned):
        templates=[i for i in panel.rows("tls") if i["name"]=="ViaZen "+state["label"]+" Reality"]
        previous=templates[0].get("server",{}).get("reality",{}).get("handshake",{}).get("server") if len(templates)==1 else None
        reality_target=host(ask("已获准作为 Reality 握手目标的 TLS 1.3 站点",previous))
        validate_reality_target(reality_target,state)
    print("计划",entry["host"],ENTRY_NAMES[role],"· 使用原 S-UI 管理 · 备份后逐条新增")
    for mode,tag,selected_port in planned:
        print(tag,NAMES[mode][0],NAMES[mode][2].upper(),selected_port)
    print("本轮只开放通过本机检查的新端口。若有云安全组或 NAT，仍需按清单在其后台设置。")
    if not confirm("授权上述节点创建和独立防火墙开放"):
        raise Stop("已取消批量新增。")
    official_backup()
    certificate_ready=True
    if state.get("ip_light") and not upgrade_ip and not state.get("certificate_source"):
        if not ip_mode or any(key not in ("ss2022","reality") for key,_,_ in planned):
            raise Stop("轻量模式仅启用 Reality 和 SS2022。请从向导 01 升级。")
        certificate_ready=False
        cert=key=None
    elif not state.get("certificate_source"):
        try:
            cert,key=certificate(state)
            save(state)
        except (Stop,OSError) as error:
            print("可信证书未完成：",str(error) if isinstance(error,Stop) else "本机文件或网络不可用。")
            safe=[row for row in planned if row[0] in ("ss2022","reality")]
            if not ip_mode or not safe or not confirm("可信 IP 证书未就绪。仅部署所选 SS2022 或 Reality，HTTPS 订阅保持隔离"):
                raise
            planned=safe
            certificate_ready=False
            cert=key=None
    else:
        cert,key=CERTS/"fullchain.pem",CERTS/"privkey.pem"
        base_tls(state,cert,key)
    if certificate_ready:
        settings(panel,state,cert,key)
        bind_certificate(state["certificate_source"],cert,key,"s-ui.service",sub_host(state),state["sub_port"],"subscription")
    client_id=native_client(panel,state,(key for key,_,_ in planned))
    node_cert,node_key,edge_source=(cert,key,"import") if role=="direct" else edge_certificate(state,role)
    cert_id=tls_profile(panel,state,node_cert,node_key,role=role)[0] if certificate_ready else 0
    reality_id=tls_profile(panel,state,cert,key,reality_target)[0] if reality_target else 0
    state["staged"]=[p for _,_,p in planned]
    state["pending"]={tag:p for _,tag,p in planned}
    save(state)
    refresh_guard(state)
    created={}
    before={i["tag"] for i in panel.rows("inbounds")}
    try:
        if before.intersection(state["pending"]):
            raise Stop("检测到面板并发更改，已停止。")
        for mode,tag,p in planned:
            print("正在通过官方 API 创建",tag,flush=True)
            doc=inbound_data(state,mode,tag,p,cert_id,reality_id,role)
            panel.put("inbounds","new",doc,client_id)
            candidates=[i for i in panel.rows("inbounds") if i["tag"]==tag]
            if len(candidates)!=1:
                raise Stop("未能唯一回读新入站。")
            created[tag]=candidates[0]["id"]
            reread=panel.inbound(created[tag])
            if any(reread.get(k)!=v for k,v in doc.items()):
                raise Stop("新入站与部署计划不符。")
        clients=[i for i in panel.rows("clients") if i["id"]==client_id]
        if len(clients)!=1 or not set(created.values()).issubset(clients[0]["inbounds"]):
            raise Stop("未确认所有新入站均关联到现有订阅。")
        check_listeners(state,planned)
        if role!="direct":
            readiness(entry,planned[0][2])
        links=verify_subscriptions(state,{(*endpoint(state,role,p),NAMES[mode][1]) for mode,_,p in planned}) if certificate_ready else 0
        ready={**state,"public":certificate_ready,"staged":[],"pending":{},"phase":"就绪" if certificate_ready else "IP 节点就绪，HTTPS 待证书"}
        if certificate_ready:
            ready.pop("ip_light",None)
        elif ip_mode:
            ready["ip_light"]=True
        if sub_nets:
            ready["subscription_nets"]=sub_nets
        ready["plan"]={**state["plan"],**state["pending"]}
        ready["access"]={**state.get("access",{}),**{tag:{"port":p,"role":role,"transport":NAMES[mode][2],**(nets if role=="cdn" else {})} for mode,tag,p in planned}}
        refresh_guard(ready)
        if sub_nets and not state.get("public"):
            try:
                check_public_subscription(subscription(ready,ready["client_name"],external=True))
            except Stop:
                refresh_guard(state)
                raise
        save(ready)
        if role!="direct":
            bind_certificate(edge_source,node_cert,node_key,"s-ui.service",entry["host"],planned[0][2])
    except (Stop,OSError,ValueError):
        print("批量新增未完成。新增端口继续隔离，尝试撤销已回读确认的本次入站。")
        for tag,identifier in reversed(list(created.items())):
            try:
                found=panel.inbound(identifier)
                if found["tag"]==tag and found["listen_port"]==state["pending"][tag] and tag not in before:
                    panel.put("inbounds","del",tag)
            except Stop:
                print("需在官方面板核对",tag)
        print("现有入站仍由原面板管理。请用「中断恢复」核对是否还有本次新增对象。")
        raise
    print("部署结果",len(created),"个新增入站；本机 HTTPS 验证返回",links,
          "条分享链接；公网验证待完成。")
    print("请按显示端口检查云安全组，再在客户端网络实测。")
    if not certificate_ready:
        print("仅完成不依赖 IP 证书的节点部署。HTTPS 订阅没有开放。完成证书后可从向导继续。")
    elif show:
        show_links(ready)


def show_links(state):
    if state.get("ip_light") and not state.get("public"):
        if not confirm("从官方面板读取单节点 URI 并在当前可信终端显示"):
            return
        panel=Panel(state)
        users=[u for u in panel.rows("clients") if u.get("enable") and u["name"]==state.get("client_name")]
        if len(users)!=1:
            raise Stop("未能确认当前订阅用户。")
        tags={i["tag"] for i in panel.rows("inbounds") if i.get("enable") and i["id"] in users[0]["inbounds"]}
        full=panel.call(f"clients?id={int(users[0]['id'])}")["clients"]
        if len(full)!=1 or full[0]["id"]!=users[0]["id"]:
            raise Stop("官方面板未返回匹配的用户。")
        shown=0
        for link in full[0].get("links",[]):
            if link.get("type")!="local" or link.get("remark") not in tags:
                continue
            uri=link.get("uri","")
            if not re.fullmatch(r"(?:ss|vless)://[^\s\x00-\x1f\x7f]+",uri):
                continue
            addr=urllib.parse.urlsplit(uri)
            if addr.hostname!=state["address"] or addr.port!=state["plan"].get(link["remark"]):
                continue
            print(link["remark"],uri)
            shown+=1
        if not shown:
            raise Stop("未读到与轻量入口匹配的官方 URI，请在 S-UI 客户端详情查看。")
        return
    if not state.get("public") or not state.get("client_name"):
        raise Stop("尚无已完成本机验证的远程订阅。")
    if not confirm("在当前 SSH 终端显示含秘密标识的订阅地址"):
        return
    name=state["client_name"]
    for label,mode in (("智能识别 / 通用 URI Base64",None),("Clash / Mihomo 完整配置","clash"),("sing-box JSON","json"),("Happ","happ")):
        print(label,subscription(state,name,mode,external=True))
    print("分享二维码及单节点 URI 请通过 S-UI 面板的对应客户端查看。")


def recover(state):
    if not state.get("pending"):
        raise Stop("未发现隔离中的批量新增。")
    panel=Panel(state)
    pending=state["pending"]
    still=[i["tag"] for i in panel.rows("inbounds") if i.get("tag") in pending or i.get("listen_port") in pending.values()]
    if still:
        print("仍有面板入站占用隔离端口：", "、".join(still))
        raise Stop("请在面板核对该批次来源。ViaZen 不自动删除不确定的节点。")
    if not confirm("确认清除上次新增的空端口隔离记录"):
        return
    clean={**state,"pending":{},"staged":[]}
    refresh_guard(clean)
    save(clean)
    print("已清理中断记录。")


def listeners():
    inventory={}
    for row in output(["ss","-H","-lntup"]).splitlines():
        fields=row.split(None,6)
        if len(fields)<5:
            continue
        kind=fields[0]
        match=re.search(r":(\d+)$",fields[4])
        if kind in ("tcp","udp") and match:
            key=(kind,int(match[1]))
            inventory.setdefault(key,[]).append((fields[4],fields[6] if len(fields)>6 else "未知进程"))
    return inventory


def firewall_protected(state,snapshot):
    deny={22,80,state["panel_port"],state["sub_port"]}
    deny.update(port for (_,port),items in snapshot.items() if any(re.search(r'"(?:sshd|sshd-session)"',detail) for _,detail in items))
    deny.update(state.get("strict_firewall",{}).get("ssh",[]))
    deny.update(entry["port"] for entry in state.get("ingress",{}).values())
    if state.get("remote_panel"):
        deny.add(state["remote_panel"]["port"])
    if SUBSTATE.is_file():
        sub=json.loads(SUBSTATE.read_text())
        for record in (sub,sub.get("publication",{}),sub.get("bridge",{})):
            if record.get("port"):
                deny.add(record["port"])
    return deny


def port_owners(rules,snapshot):
    owners={}
    for proto,policy in rules.items():
        for p in policy["allowed"]:
            sockets=snapshot.get((proto,p),[])
            pairs=[(address,sorted(set(re.findall(r'"([^"]+)",pid=',detail)))) for address,detail in sockets]
            if not pairs or any(not names for _,names in pairs):
                raise Stop(f"无法确认 {proto.upper()} {p} 的监听进程，端口规则未更改。")
            owners[f"{proto}:{p}"]=[list(pair) for pair in sorted(pairs)]
    return owners


def node_transports(inbound):
    kind=inbound["type"]
    if kind in ("hysteria","hysteria2","tuic"):
        return ("udp",)
    if kind in ("shadowsocks","naive"):
        network=inbound.get("network","")
        if network in ("tcp","udp"):
            return (network,)
        return ("tcp","udp")
    if kind in ("vless","vmess","trojan","anytls","http","shadowtls"):
        return ("tcp",)
    raise Stop(f"不自动管理未知的 S-UI 协议 {kind}。")


def port_policy(state, proto):
    policy=state.setdefault("port_rules",{}).setdefault(proto,{"allowed":[],"closed":[]})
    return policy


def apply_port_change(before,after):
    try:
        refresh_guard(after)
        save(after)
    except (Stop,OSError):
        refresh_guard(before)
        raise


def port_sync(state):
    if state.get("staged") or not (state.get("public") or state.get("ip_light") and state.get("plan")):
        raise Stop("先恢复或完成正在隔离的部署。")
    firewall_conflict()
    panel=Panel(state)
    snapshot=listeners()
    for entry in state.get("access",{}).values():
        if entry["role"]=="cdn" and not entry.get("net4"):
            raise Stop("存在未经核验的 CDN 来源规则。")
    old=state.get("access",{})
    updated={}
    detected={}
    reserved=firewall_protected(state,snapshot)
    rows=panel.rows("inbounds")
    for item in rows:
        if not item.get("enable"):
            continue
        entry=panel.inbound(item["id"])
        p=entry.get("listen_port")
        if not isinstance(p,int) or not 1024<=p<=65535:
            raise Stop("S-UI 存在未知或特权端口，请先调整。")
        tag=entry["tag"]
        prior=old.get(tag)
        role=prior["role"] if prior else "direct"
        if role in ("cdn","tunnel","domain"):
            if p!=prior["port"]:
                raise Stop("Cloudflare 或独立域名入口变更须通过入口菜单核对，防止回源失去保护。")
        elif p in reserved:
            raise Stop("入站与 SSH、ACME 或其他专用服务端口冲突。")
        exact=node_transports(entry)
        selected={}
        for proto in exact:
            key=(proto,p)
            sockets=snapshot.get(key,[])
            if not sockets or not any('"sui"' in details or '"sing-box"' in details for _,details in sockets):
                raise Stop(f"未确认 {tag} 的实际进程监听 {proto.upper()} {p}。")
            if any('"sui"' not in details and '"sing-box"' not in details for _,details in sockets):
                raise Stop(f"{proto.upper()} {p} 同时有其他进程使用。")
            if key in detected:
                raise Stop(f"{proto.upper()} {p} 由多个入站共享，无法安全同步。")
            detected[key]=tag
            selected[proto]=sockets
        published=any(not addr.startswith(("127.","[::1]")) for items in selected.values() for addr,_ in items)
        if not published and role!="tunnel":
            print("保持回环入站",tag,p)
            continue
        transport=exact[0] if len(exact)==1 else "both"
        updated[tag]={**(prior or {}),"role":role,"port":p,"transport":transport}
        print(tag,entry["type"],"/".join(exact),p,ENTRY_NAMES.get(role,role))
    result=json.loads(json.dumps(state))
    retired={(proto,row["port"]) for row in old.values() if row["role"]=="direct"
             for proto in ("tcp","udp") if row["transport"] in (proto,"both")}
    retired-=set(detected)
    for proto,p in sorted(retired):
        if p in reserved or (proto,p) in snapshot:
            raise Stop(f"旧端口 {proto.upper()} {p} 仍由服务监听或已改作专用端口，保留原防火墙规则。")
        policy=port_policy(result,proto)
        policy["closed"]=sorted(set(policy["closed"])|{p})
    result["access"]=updated
    result["plan"]={tag:row["port"] for tag,row in updated.items()}
    print("无人使用的退出端口",sorted(retired))
    if not confirm("按以上 S-UI 实际配置同步 ViaZen 规则，手工禁用规则继续有效"):
        return
    if snapshot!=listeners():
        raise Stop("监听状态发生变化，请重新核对后同步。")
    if rows!=panel.rows("inbounds"):
        raise Stop("S-UI 在确认期间发生变化，请重试。")
    apply_port_change(state,result)
    print("已同步项目规则并持久化，仍须核对云安全组及公网连接。")


def port_manual(state):
    if state.get("staged"):
        raise Stop("请先处理隔离批次。")
    firewall_conflict()
    choice=ask("1 开放指定监听；2 关闭指定项目端口",1)
    proto=ask("TCP 或 UDP","tcp").lower()
    text=ask("用逗号分隔的准确端口")
    try:
        values={int(x) for x in text.split(",") if x.isascii() and x.isdecimal()}
    except ValueError:
        values=set()
    if choice not in ("1","2") or proto not in ("tcp","udp") or not 1<=len(values)<=16 or len(values)!=len(text.split(",")) or not all(1<=p<=65535 for p in values):
        raise Stop("请提供最多 16 个独立准确端口。")
    snap=listeners()
    if values.intersection(firewall_protected(state,snap)):
        raise Stop("涉及 SSH、ACME、管理或受特殊保护的端口，请通过相应专用菜单维护。")
    new=json.loads(json.dumps(state))
    policy=port_policy(new,proto)
    known=set(policy["allowed"]) | set(policy["closed"]) | {
        rec["port"] for rec in state.get("access",{}).values() if rec["role"]=="direct" and rec["transport"] in (proto,"both")}
    if choice=="1":
        if any((proto,p) not in snap for p in values):
            raise Stop("只能开放可对应实际进程的 TCP 或 UDP 监听。")
        policy["allowed"]=sorted(set(policy["allowed"])|values)
        policy["closed"]=sorted(set(policy["closed"])-values)
    else:
        if not values.issubset(known):
            raise Stop("只能关闭项目持有或先前明确授权的端口。")
        for p in values:
            sockets=snap.get((proto,p),[])
            if any('"sui"' not in details and '"sing-box"' not in details for _,details in sockets):
                raise Stop(f"{proto.upper()} {p} 仍有其他进程使用，已保留原规则。")
        policy["allowed"]=sorted(set(policy["allowed"])-values)
        policy["closed"]=sorted(set(policy["closed"])|values)
    print(proto.upper(),sorted(values))
    if confirm("确认修改以上项目防火墙规则"):
        if snap!=listeners():
            raise Stop("发现监听变化，已取消。")
        apply_port_change(state,new)


def port_center(state):
    choice=ask("1 查询监听和规则；2 端口建议；3 开放或关闭；4 从 S-UI 同步；5 备份；6 恢复；7 SSH 状态；8 Fail2ban 防爆破；0 返回",0)
    if choice=="8":
        ssh_protection()
        return
    if choice=="1":
        operation(["ss","-lnptu"],live=True)
        operation(["nft","-a","list","ruleset"],live=True)
        print("S-UI 管理、本机订阅",state["panel_port"],state["sub_port"],"ACME HTTP-01 为 TCP 80")
        for role,item in state.get("ingress",{}).items():
            print(ENTRY_NAMES[role],item["port"],item["listen"])
        if SUBSTATE.is_file():
            sub=json.loads(SUBSTATE.read_text())
            print("Sub-Store 内部",sub["port"],"聚合 HTTPS",sub.get("publication",{}).get("port","未发布"))
        panel=Panel(state)
        for row in panel.rows("inbounds"):
            print(row["tag"],row["type"],row.get("listen_port"),"启用" if row.get("enable") else "停用")
        occupied={p for _,p in listeners()}
        print("项目记录中暂无监听的端口",sorted(set(state["plan"].values())-occupied))
        print("以上为本机监听和实际规则。规则受来源、地址族及连接状态影响。云安全组和公网连通须另行核对。")
    elif choice=="2":
        blocked={p for spec in state.get("port_rules",{}).values() for p in spec["closed"]}
        blocked |= used_ports() | set(state["plan"].values())
        suggestions=[p for p in range(24401,24591) if p not in blocked][:8]
        print("当前空闲候选",suggestions,"。真正写入时会再检查。")
    elif choice=="3":
        port_manual(state)
    elif choice=="4":
        port_sync(state)
    elif choice=="5":
        stamp=time.strftime("%Y%m%d-%H%M%S")+"-"+secrets.token_hex(2)
        data={"plan":state["plan"],"access":state.get("access",{}),"port_rules":state.get("port_rules",{}),
              "strict_firewall":state.get("strict_firewall")}
        data["port_owners"]=port_owners(data["port_rules"],listeners())
        payload=json.dumps(data,sort_keys=True).encode()
        path=BASE/"port-backups"/(stamp+".json")
        atomic(path,payload)
        atomic(path.with_suffix(".sha256"),hashlib.sha256(payload).hexdigest()+"\n")
        print("项目端口规则已备份",path)
    elif choice=="6":
        backups=sorted((BASE/"port-backups").glob("*.json"),reverse=True)[:10]
        for i,p in enumerate(backups,1):
            print(i,p.name)
        pick=ask("选择备份编号")
        if not pick.isascii() or not pick.isdigit() or not 1<=int(pick)<=len(backups):
            raise Stop("备份编号无效。")
        file=backups[int(pick)-1]
        data=file.read_bytes()
        if hashlib.sha256(data).hexdigest()!=file.with_suffix(".sha256").read_text().strip():
            raise Stop("端口备份校验失败。")
        stored=json.loads(data)
        if (stored["plan"]!=state["plan"] or stored["access"]!=state.get("access",{}) or
                stored["strict_firewall"]!=state.get("strict_firewall") or state.get("staged")):
            raise Stop("入站、入口或 SSH 默认策略已发生变化，请先同步；不会回放旧端口。")
        snap=listeners()
        protected=firewall_protected(state,snap)
        for proto,rule in stored["port_rules"].items():
            if any((proto,p) not in snap for p in rule["allowed"]) or protected.intersection(rule["allowed"]+rule["closed"]):
                raise Stop("备份端口当前用途已改变，未恢复。")
        if port_owners(stored["port_rules"],snap)!=stored.get("port_owners",{}):
            raise Stop("备份端口的监听进程或绑定地址已变化，未恢复。")
        if confirm("恢复已校验的项目手工端口规则"):
            if snap!=listeners():
                raise Stop("发现监听变化，未恢复。")
            apply_port_change(state,{**state,"port_rules":stored["port_rules"]})
    elif choice=="7":
        for line in output(["sshd","-T"]).splitlines():
            if line.startswith(("port ","permitrootlogin ","passwordauthentication ","pubkeyauthentication ","maxauthtries ")):
                print(line)
        print("Fail2ban", "运行中" if active("fail2ban.service") else "未运行")
        print("调整 SSH 登录前，先保留当前连接并用另一个会话测试新登录方式。")


def ssh_protection():
    mode=ask("1 查看 SSH 封禁；2 启用保护；3 解除指定 IP 封禁；0 返回",1)
    if mode=="0":
        return
    client=shutil.which("fail2ban-client")
    if mode in ("1","3"):
        if not client:
            raise Stop("尚未安装 Fail2ban。")
        operation([client,"status","sshd"],live=True)
        if mode=="3":
            address=str(ipaddress.ip_address(ask("要解除封禁的 IP")))
            if confirm("仅解除 sshd 对 "+address+" 的封禁"):
                operation([client,"set","sshd","unbanip",address])
        return
    if mode!="2":
        raise Stop("未知操作。")
    if client and operation([client,"status","sshd"],check=False).returncode==0:
        print("正在使用现有 sshd 保护。")
        return
    config=Path("/etc/fail2ban/jail.d/99-viazen-ssh.local")
    pending=BASE/"fail2ban-pending"
    if config.exists() or (client or Path("/etc/fail2ban").exists()) and not pending.exists():
        raise Stop("已有 Fail2ban 配置，请在原配置中启用 sshd，避免覆盖现有策略。")
    fields=os.environ.get("SSH_CONNECTION","").split()
    if len(fields)!=4:
        raise Stop("请从可确认来源地址的 SSH 会话启用保护。")
    peer=str(ipaddress.ip_address(fields[0]))
    ssh_port=int(fields[3])
    if ("tcp",ssh_port) not in listeners() or not 1<=ssh_port<=65535:
        raise Stop("当前 SSH 端口未通过监听检查。")
    firewall_conflict()
    if not confirm(f"保留当前会话，豁免管理来源 {peer}，为 SSH {ssh_port} 安装登录失败保护"):
        return
    operation(["apt-get","update"],live=True,timeout=300)
    previously_active=active("fail2ban.service")
    atomic(pending,"ViaZen sshd setup\n")
    atomic(config,f"[sshd]\nenabled = true\nbackend = systemd\nport = {ssh_port}\nignoreip = 127.0.0.0/8 ::1 {peer}\nbanaction = nftables-multiport[table=viazen_f2b]\nmaxretry = 5\nfindtime = 10m\nbantime = 10m\n",0o644)
    try:
        operation(["apt-get","-o","DPkg::Lock::Timeout=120","install","-y","--no-install-recommends","fail2ban","python3-systemd"],live=True,timeout=420)
        operation(["fail2ban-client","-t"])
        operation(["systemctl","enable","--now","fail2ban.service"])
        for attempt in range(20):
            if operation(["fail2ban-client","status","sshd"],check=False).returncode==0:
                break
            time.sleep(.5)
        else:
            raise Stop("sshd jail 启动未获确认。")
        atomic(BASE/"fail2ban-owned","sshd\n")
        pending.unlink(missing_ok=True)
    except (OSError,Stop,KeyboardInterrupt):
        config.unlink(missing_ok=True)
        if previously_active:
            operation(["fail2ban-client","reload"],check=False)
        else:
            operation(["systemctl","disable","--now","fail2ban.service"],check=False)
        raise
    print("请保留当前会话，用第二个 SSH 会话验证登录。")


def strict_guard(state):
    if state.get("staged") or not (state.get("public") or state.get("ip_light") and state.get("plan")):
        raise Stop("先完成当前部署和备份，再更改防火墙策略。")
    firewall_conflict()
    if state.get("strict_firewall"):
        if confirm("关闭 ViaZen 默认拒绝，保留面板、Tunnel 和 CDN 专用隔离"):
            state.pop("strict_firewall")
            refresh_guard(state)
            save(state)
        return
    if set(state.get("access",{}))!=set(state["plan"]):
        raise Stop("旧节点缺少逐条端口类型记录，已拒绝默认拒绝模式。")
    listing=output(["ss","-H","-ltnp"])
    ssh_ports=sorted({int(m[1]) for row in listing.splitlines() if re.search(r'"(?:sshd|sshd-session)"',row)
                      and (m:=re.search(r":(\d+)$",row.split()[3]))})
    if not ssh_ports:
        raise Stop("无法确认有效 SSH 监听，已拒绝默认拒绝。")
    print("检测到以下 SSH 监听端口",ssh_ports)
    value=ask("需要保留的其他 TCP 端口，逗号分隔；没有请直接回车")
    if value and any(not x.isascii() or not x.isdigit() or not 1<=int(x)<=65535 for x in value.split(",")):
        raise Stop("附加 TCP 端口输入无效。")
    extra=[int(x) for x in value.split(",")] if value else []
    if (SUBSTATE.is_file() and (publication:=json.loads(SUBSTATE.read_text()).get("publication"))
            and publication["port"] not in extra):
        raise Stop("请明确保留已经启用的独立聚合端口。")
    if not confirm("试用默认拒绝；请保留当前 SSH 并在 90 秒内新开会话确认"):
        return
    new={**state,"strict_firewall":{"ssh":ssh_ports,"extra_tcp":extra}}
    unit="viazen-guard-rescue"
    try:
        operation(["systemd-run","--unit="+unit,"--on-active=90s","--timer-property=AccuracySec=1s",
                   "/usr/sbin/nft","-f",GUARD],name="安排原规则定时回退")
        with tempfile.TemporaryDirectory(dir=BASE) as work:
            test=Path(work)/"trial.nft"
            atomic(test,make_guard(new))
            operation(["nft","--check","-f",test])
            operation(["nft","-f",test])
        if not confirm("确认第二个 SSH 会话和必要服务均可用，立即保存"):
            return
        if not active(unit+".timer"):
            raise Stop("试用已经超时，已保留原规则。")
        operation(["systemctl","stop",unit+".timer"])
        refresh_guard(new)
        save(new)
        state=new
        print("默认拒绝策略已持久化。SSH 端口保持原值。")
    finally:
        operation(["systemctl","stop",unit+".timer"],check=False)
        refresh_guard(state)


def bbr():
    require_root()
    now=output(["sysctl","-n","net.ipv4.tcp_congestion_control"])
    qdisc=output(["sysctl","-n","net.core.default_qdisc"])
    print("当前 TCP 拥塞控制",now,"默认 qdisc",qdisc,"。此操作不改变 QUIC 自身拥塞控制。")
    original=BASE/"bbr-original.json"
    persistent=Path("/etc/sysctl.d/91-viazen-bbr.conf")
    choice=ask("1 使用 BBR + fq，2 恢复，3 启用并持久化，0 返回",0)
    if choice in ("1","3"):
        supported=output(["sysctl","-n","net.ipv4.tcp_available_congestion_control"]).split()
        if "bbr" not in supported:
            raise Stop("当前未发现已加载 BBR。请由管理员核对内核模块支持。")
        if now=="bbr" and qdisc=="fq" and choice=="1":
            print("当前已生效，无需重复修改。")
            return
        if not confirm("更改这两项 TCP 默认值（立即生效，不重启）"):
            return
        if choice=="3" and persistent.exists() and not original.exists():
            raise Stop("发现现有同名 sysctl 文件，未覆盖。")
        if not original.exists(): atomic(original,json.dumps([now,qdisc]))
        try:
            operation(["sysctl","-w","net.core.default_qdisc=fq","net.ipv4.tcp_congestion_control=bbr"])
        except Stop:
            operation(["sysctl","-w","net.core.default_qdisc="+qdisc,"net.ipv4.tcp_congestion_control="+now],check=False)
            raise
        if choice=="3":
            atomic(persistent,"# ViaZen managed\nnet.core.default_qdisc = fq\nnet.ipv4.tcp_congestion_control = bbr\n",0o644)
        print("已启用 BBR + fq。", "已配置开机持久化。" if choice=="3" else "仅本次开机生效。")
    elif choice=="2":
        if not original.exists():
            raise Stop("未找到 ViaZen 保存的原配置。")
        if not confirm("恢复 ViaZen 保存的两项系统参数"):
            return
        old_cc,old_qdisc=json.loads(original.read_text())
        operation(["sysctl","-w","net.core.default_qdisc="+old_qdisc,"net.ipv4.tcp_congestion_control="+old_cc])
        if persistent.exists() and persistent.read_text().startswith("# ViaZen managed\n"):
            persistent.unlink()
        original.unlink()


def diagnostics(state):
    status()
    observed=dns_addresses(state["domain"])
    print("DNS", "、".join(sorted(observed)) if observed else "无结果")
    print("本机端口",sorted(used_ports().intersection({state["panel_port"],state["sub_port"],*state["plan"].values()})))
    if state.get("public"):
        raw=subscription(state,state["client_name"])
        print("本机受信 HTTPS 返回的 URI 行数",len(base64.b64decode(raw,validate=True).splitlines()))
    print("TCP 和 UDP、公网入口、客户端 DNS 及不同 Wi-Fi/移动网络请分开验收。")


SUBSTATE=BASE/"substore.json"
SUBROOT=Path("/opt/viazen-substore")
SUBDATA=Path("/var/lib/viazen-substore")
SUBACCOUNT="viazen-substore"
SUB_ASSETS=(
    ("https://github.com/sub-store-org/Sub-Store/releases/download/2.44.31/sub-store.bundle.js",
     "263e7709692908a87c98736b5bcbc1e9f22c690c51c97b2824474c47f63bd048"),
    ("https://github.com/sub-store-org/Sub-Store-Front-End/releases/download/2.34.5/dist.zip",
     "168140e29b527c2a81f5f77a5403faca78235aaa72bc7b426d3c89070195a266"),
)
SUB_SLUG=re.compile(r"[a-z0-9][a-z0-9-]{0,47}\Z")


class SubStore:
    def __init__(self,state):
        self.state=state
        self.base=f"http://127.0.0.1:{state['port']}/{state['prefix']}"
        self.http=urllib.request.build_opener(NoRedirect(),urllib.request.ProxyHandler({}))

    def call(self,path,method="GET",data=None,*,raw=False,timeout=25):
        request=urllib.request.Request(self.base+path,method=method,
            data=json.dumps(data).encode() if data is not None else None,
            headers={"Content-Type":"application/json"})
        try:
            with self.http.open(request,timeout=timeout) as reply:
                blob=reply.read(8*1024**2+1)
            if len(blob)>8*1024**2:
                raise Stop("Sub-Store 返回超过大小限制。")
            if raw:
                return blob
            doc=json.loads(blob)
        except (OSError,ValueError):
            raise Stop("Sub-Store 本机 API 不可达或操作失败，地址和订阅内容已隐藏。") from None
        if not isinstance(doc,dict) or doc.get("status")!="success":
            raise Stop("Sub-Store 拒绝操作，请核对来源状态。")
        return doc.get("data")

    def wait_until_ready(self):
        deadline=time.monotonic()+30
        while time.monotonic()<deadline:
            try:
                self.call("/api/subs",timeout=2)
                return
            except Stop:
                time.sleep(.5)
        raise Stop("官方 Sub-Store 接口未在规定时间内就绪。")


def checked_asset(url,digest,cap):
    with trusted_open().open(url,timeout=30) as response:
        data=response.read(cap+1)
    if len(data)>cap or hashlib.sha256(data).hexdigest()!=digest:
        raise Stop("Sub-Store 官方发布件大小或固定校验值异常。")
    return data


def substore_unit(name,text):
    atomic(UNITS/name,text,0o644)


def substore_install():
    import io
    import zipfile
    if SUBSTATE.exists() or SUBROOT.exists() or SUBDATA.exists():
        raise Stop("发现既有 Sub-Store 配置，请使用连接或维护。")
    node=shutil.which("node")
    existing_node=node
    if node and not re.match(r"v(?:22|24)\.",output([node,"--version"])):
        node=None
    local_port=port(ask("Sub-Store 回环端口",3301))
    if local_port in used_ports():
        raise Stop("回环端口已占用。")
    if not confirm("安装固定版官方 Sub-Store，管理界面仅经 SSH 回环使用"):
        return
    distro_node=not existing_node and re.match(r"(?:\d+:)?(?:22|24)\.",apt_candidate("nodejs"))
    private_node=not node and not distro_node
    if private_node and not confirm("为聚合服务单独安装固定 Node.js 24.22.3，不更换系统 Node"):
        return
    packages=(["nodejs"] if distro_node else [])+([] if shutil.which("nft") else ["nftables"])
    if packages:
        if not confirm("从当前发行版的软件源安装缺少的 "+ "、".join(packages)):
            return
        operation(["apt-get","update"],live=True,timeout=300)
        if "nodejs" in packages and not re.match(r"(?:\d+:)?(?:22|24)\.",apt_candidate("nodejs")):
            raise Stop("当前软件源没有受支持的 Node.js 22/24，请先准备可信运行时。")
        operation(["apt-get","install","-y","--no-install-recommends",*packages],live=True,timeout=300)
        node=shutil.which("node")
        if (not private_node and (not node or not re.match(r"v(?:22|24)\.",output([node,"--version"])))) or not shutil.which("nft"):
            raise Stop("可选组件依赖未通过实际能力复查。")
    print("下载并验证官方固定发布件…",flush=True)
    bundle,frontend=[checked_asset(url,h,32*1024**2) for url,h in SUB_ASSETS]
    with zipfile.ZipFile(io.BytesIO(frontend)) as archive:
        files=[entry for entry in archive.infolist() if not entry.is_dir()]
        entry=next((Path(item.filename) for item in files if Path(item.filename).name=="index.html"),None)
        if entry is None or sum(item.file_size for item in files)>96*1024**2:
            raise Stop("官方前端目录结构异常。")
        unboxed=[]
        for item in files:
            path=Path(item.filename)
            if path.is_absolute() or ".." in path.parts or not path.is_relative_to(entry.parent):
                raise Stop("官方前端包含无效路径。")
            unboxed.append((path.relative_to(entry.parent),archive.read(item)))
    if private_node:
        release="node-v24.22.3-linux-x64"
        data=checked_asset("https://nodejs.org/dist/v24.22.3/"+release+".tar.xz","4f2b175a6d53a5c617a80dba2676238a0688cef28c6da4eba35c7d844e66fcfb",55*1024**2)
        with tempfile.TemporaryDirectory(dir=SUBROOT.parent) as tmp:
            candidate=Path(tmp)/"node"
            with tarfile.open(fileobj=io.BytesIO(data),mode="r:xz") as archive:
                member=archive.getmember(release+"/bin/node")
                if not member.isfile() or not 0<member.size<200*1024**2:
                    raise Stop("Node 发布包结构异常。")
                license_file=archive.getmember(release+"/LICENSE")
                if not license_file.isfile() or not 0<license_file.size<2*1024**2:
                    raise Stop("独立 Node 发行包缺少许可证。")
                license_text=archive.extractfile(license_file).read()
                with candidate.open("xb") as target:
                    shutil.copyfileobj(archive.extractfile(member),target)
            candidate.chmod(0o755)
            if output([candidate,"--version"])!="v24.22.3":
                raise Stop("独立 Node 运行时未通过版本检查。")
            SUBROOT.mkdir()
            node=str(SUBROOT/"node")
            candidate.replace(node)
            atomic(SUBROOT/"NODE-LICENSE",license_text,0o644)
        del data
    else:
        SUBROOT.mkdir()
    operation(["useradd","--system","--user-group","--home-dir",SUBDATA,"--shell","/usr/sbin/nologin",SUBACCOUNT])
    account=pwd.getpwnam(SUBACCOUNT)
    SUBROOT.chmod(0o755)
    SUBDATA.mkdir(mode=0o700)
    os.chown(SUBDATA,account.pw_uid,account.pw_gid)
    atomic(SUBROOT/"sub-store.bundle.js",bundle,0o644)
    for path,data in unboxed:
        full=SUBROOT/"web"/path
        atomic(full,data,0o644)
        parent=full.parent
        while parent!=SUBROOT:
            parent.chmod(0o755)
            parent=parent.parent
    prefix="admin-"+secrets.token_hex(20)
    a4=", ".join(item for item in BOUNDARY if ":" not in item)
    a6=", ".join(item for item in BOUNDARY if ":" in item)
    uid=account.pw_uid
    rules=BASE/"substore.nft"
    atomic(rules,f"""add table inet viazen_substore
delete table inet viazen_substore
table inet viazen_substore {{
  chain egress {{
    type filter hook output priority -20; policy accept;
    meta skuid {uid} ct state established,related accept
    meta skuid {uid} oifname "lo" ip daddr 127.0.0.53 udp dport 53 accept
    meta skuid {uid} oifname "lo" ip daddr 127.0.0.53 tcp dport 53 accept
    meta skuid {uid} fib daddr type local drop
    meta skuid {uid} ip daddr {{ {a4} }} drop
    meta skuid {uid} ip6 daddr {{ {a6} }} drop
  }}
}}
""")
    operation(["nft","--check","-f",rules])
    substore_unit("viazen-substore-guard.service",f"""[Unit]
Description=ViaZen Sub-Store egress guard
After=nftables.service
Before=viazen-substore.service
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/sbin/nft -f {rules}
ExecReload=/usr/sbin/nft -f {rules}
[Install]
WantedBy=multi-user.target
""")
    substore_unit("viazen-substore.service",f"""[Unit]
Description=Official Sub-Store
Requires=viazen-substore-guard.service
After=viazen-substore-guard.service network.target
[Service]
User={SUBACCOUNT}
Group={SUBACCOUNT}
WorkingDirectory={SUBDATA}
Environment=SUB_STORE_DATA_BASE_PATH={SUBDATA}
Environment=SUB_STORE_BACKEND_API_HOST=127.0.0.1
Environment=SUB_STORE_BACKEND_API_PORT={local_port}
Environment=SUB_STORE_BACKEND_MERGE=1
Environment=SUB_STORE_FRONTEND_BACKEND_PATH=/{prefix}
Environment=SUB_STORE_FRONTEND_PATH={SUBROOT}/web
ExecStart={node} --max-old-space-size=160 {SUBROOT}/sub-store.bundle.js
Restart=on-failure
RestartSec=5
NoNewPrivileges=yes
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=yes
ReadWritePaths={SUBDATA}
PrivateDevices=yes
CapabilityBoundingSet=
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6
MemoryMax=230M
StandardOutput=null
StandardError=null
[Install]
WantedBy=multi-user.target
""")
    state={"owned":True,"port":local_port,"prefix":prefix}
    operation(["systemctl","daemon-reload"])
    operation(["systemctl","enable","--now","viazen-substore-guard.service","viazen-substore.service"])
    try:
        SubStore(state).wait_until_ready()
    except Stop:
        operation(["systemctl","disable","--now","viazen-substore.service"],check=False)
        raise
    atomic(SUBSTATE,json.dumps(state))
    print("官方 Sub-Store 本机管理接口已就绪，公网尚未开放。")


def substore_connect():
    local_port=port(ask("现有 Sub-Store 经 SSH 映射的回环端口"))
    prefix=getpass.getpass("现有实例的管理前缀（不回显）：").strip().strip("/")
    if not re.fullmatch(r"[A-Za-z0-9_-]{12,96}",prefix):
        raise Stop("需要已有实例的独立管理前缀。")
    state={"owned":False,"port":local_port,"prefix":prefix}
    owned=SUBSTATE.exists() and json.loads(SUBSTATE.read_text()).get("owned")
    if owned:
        raise Stop("本机已有 ViaZen 管理的聚合实例。未覆盖连接配置。")
    SubStore(state).call("/api/subs")
    atomic(SUBSTATE,json.dumps(state))
    print("现有 Sub-Store 已连接。保留 SSH 转发供后续维护。")


def pasted_nodes(encoded):
    fd=sys.stdin.fileno()
    if not os.isatty(fd):
        raise Stop("请在受信交互终端粘贴。")
    original=termios.tcgetattr(fd)
    hidden=original.copy()
    hidden[3]&=~(termios.ECHO|termios.ECHONL|termios.ICANON)
    hidden[6]=original[6][:]
    hidden[6][termios.VMIN]=1
    hidden[6][termios.VTIME]=0
    rows=[]
    size=0
    try:
        termios.tcsetattr(fd,termios.TCSANOW,hidden)
        print("粘贴 Base64 内容，空行结束。" if encoded else "每行一条 URI，空行结束。",flush=True)
        while True:
            row=sys.stdin.readline(700001)
            if not row or row=="\n":
                break
            size+=len(row)
            if size>700000 or not row.endswith("\n"):
                raise Stop("粘贴内容超出上限。")
            rows.append(row.strip())
    finally:
        termios.tcsetattr(fd,termios.TCSAFLUSH,original)
    if encoded:
        try:
            payload="".join(rows).encode("ascii")
            rows=base64.b64decode(payload+b"="*(-len(payload)%4),altchars=b"-_",validate=True).decode("utf-8").splitlines()
        except (ValueError,UnicodeError):
            raise Stop("Base64 或其 UTF-8 内容无效。") from None
    if not 1<=len(rows)<=50:
        raise Stop("每次需包含 1 至 50 个节点。")
    return rows


def sub_source(api):
    kind=ask("来源 1 机场 HTTPS，2 自建 VPS HTTPS，3 单条节点 URI，4 按数量输入，5 多行粘贴，6 Base64 导入")
    groups={"1":"airport","2":"vps","3":"uri","4":"uri","5":"uri","6":"uri"}
    if kind not in groups:
        raise Stop("请选择有效来源类型。")
    name=ask("来源标识（英文小写、数字、短横线）")
    if not SUB_SLUG.fullmatch(name):
        raise Stop("来源标识不合规。")
    name=groups[kind]+"-"+name
    if any(row["name"]==name for row in api.call("/api/subs")):
        raise Stop("同名来源已经存在。")
    source={"name":name}
    if kind in ("3","4","5","6"):
        if kind in ("5","6"):
            links=pasted_nodes(kind=="6")
        else:
            count="1" if kind=="3" else ask("节点数量（1 至 50）")
            if not re.fullmatch(r"[1-9]\d?",count,flags=re.ASCII) or int(count)>50:
                raise Stop("请输入 1 至 50。")
            links=[getpass.getpass(f"粘贴第 {i+1} 条独立节点 URI（不回显）：").strip() for i in range(int(count))]
        for index,value in enumerate(links):
            if len(value)>(32768 if kind=="3" else 8192) or not re.fullmatch(r"(?:vless|ss|vmess|trojan|hysteria2|tuic|anytls|naive\+https)://[^\s\x00-\x1f\x7f]+",value):
                raise Stop(f"第 {index+1} 条 URI 格式不符，未保存来源。")
        source.update(source="local",content="\n".join(dict.fromkeys(links)))
    else:
        value=getpass.getpass("来源 HTTPS 地址（不回显）：").strip()
        parsed=urllib.parse.urlsplit(value)
        if parsed.scheme!="https" or not parsed.hostname or parsed.username or parsed.password or parsed.fragment:
            raise Stop("来源须为实际公网 DNS 的可信 HTTPS 地址。")
        addresses=dns_addresses(parsed.hostname)
        if not addresses or any(
                   not ipaddress.ip_address(x).is_global for x in addresses):
            raise Stop("来源须为实际公网 DNS 的可信 HTTPS 地址。")
        source.update(source="remote",url=value,noFlow=True)
    created=api.call("/api/subs","POST",source)
    if created.get("name")!=name or not any(row["name"]==name for row in api.call("/api/subs")):
        raise Stop("新增来源未通过回读。")
    print("正式来源",name,"已在上游保存。")


def sub_collection(api):
    sources=api.call("/api/subs")
    for n,row in enumerate(sources,1):
        print(n,row["name"])
    if not sources:
        raise Stop("请先录入来源。")
    selected=ask("回车选全部，vps 仅自建，airport 仅机场，或输入逗号分隔的编号","all")
    if selected=="all":
        names=[x["name"] for x in sources]
    elif selected in ("vps","airport"):
        names=[x["name"] for x in sources if x["name"].startswith(selected+"-")]
        if not names:
            raise Stop("没有匹配该类别的来源。")
    else:
        try:
            values=list(dict.fromkeys(int(v) for v in selected.split(",")))
            if any(not 1<=v<=len(sources) for v in values):
                raise ValueError
            names=[sources[v-1]["name"] for v in values]
        except ValueError:
            raise Stop("选择无效。") from None
    name=ask("集合标识（英文小写、数字、短横线）")
    if not SUB_SLUG.fullmatch(name):
        raise Stop("集合标识不合规。")
    existing=any(row["name"]==name for row in api.call("/api/collections"))
    if not confirm(("更新" if existing else "创建")+"集合 "+name):
        return
    path="/api/collection/"+name
    body={"name":name,"subscriptions":names}
    if existing:
        api.call(path,"PATCH",body)
    else:
        body["process"]=[{"type":"Handle Duplicate Operator","args":{"action":"rename","field":["name"]}}]
        api.call("/api/collections","POST",body)
    if api.call(path).get("subscriptions")!=names:
        raise Stop("集合未通过实际回读。")
    print("集合",name,"已保存。新集合采用官方重名编号，保留同 IP 或同名的不同节点。")


def substore_publish(state,api):
    if not state.get("owned") or not active("viazen-substore-guard.service"):
        raise Stop("仅能发布本机低权限且出口保护正常的独立聚合实例。")
    nginx=shutil.which("nginx")
    if not nginx:
        raise Stop("需要受管理员维护的 nginx。不会替换、重启或重配其他 nginx 服务。")
    capabilities=operation([nginx,"-V"])
    can_profile=b"--with-http_sub_module" in capabilities.stderr+capabilities.stdout
    operation(["nft","list","table","inet","viazen_substore"],name="复查聚合服务出口保护")
    name=ask("要发布的已验证集合")
    if not SUB_SLUG.fullmatch(name):
        raise Stop("集合标识不合规。")
    formats={"uri":"URI","uri-base64":"V2Ray","mihomo-provider":"ClashMeta","substore-json":"JSON"}
    before=state.get("publication")
    optional={"sing-box-outbounds":"sing-box","shadowrocket":"Shadowrocket","stash":"Stash","surge":"Surge","loon":"Loon","quantumult-x":"QX"}
    records=dict(before.get("collections",{before.get("collection"): {"secret":before.get("secret"),"enabled": True}})) if before else {}
    action=ask("1 发布或保留链接；2 独立轮换；3 停用下载；4 删除发布（保留上游集合）",1) if name in records else "1"
    if action not in ("1","2","3","4"):
        raise Stop("未知集合操作。")
    if action in ("1","2"):
        api.call("/api/collection/"+name)
        available=[]
        for target in formats.values():
            data=api.call(f"/download/collection/{name}/{target}?noFlow=true",raw=True)
            if not data.strip():
                raise Stop("上游集合存在空输出，无法生成私密链接。")
            if target=="ClashMeta" and not re.search(br'(?m)^proxies:\s*\n\s*-',data):
                raise Stop("官方节点列表不符合 Provider 容器格式。")
        for label,target in optional.items():
            try:
                data=api.call(f"/download/collection/{name}/{target}?noFlow=true",raw=True).strip()
                if target=="sing-box":
                    usable=any(n.get("server") and n.get("server_port") for n in json.loads(data).get("outbounds",[]))
                elif target=="Stash":
                    usable=bool(re.search(br'(?m)^proxies:\s*\n\s*-',data))
                else:
                    usable=bool(data and not data.lower().startswith((b"<",b"{",b"error")) and (b"://" in data or b"=" in data or target=="Shadowrocket" and b"://" in base64.b64decode(data,validate=True)))
                if usable:
                    available.append(label)
                    if target=="sing-box" and can_profile and data.startswith(b'{\n  "outbounds":'):
                        available.append("sing-box")
            except (Stop,ValueError,TypeError,AttributeError):
                continue
    prior=records.get(name,{})
    old_secret=prior.get("secret")
    secret=old_secret if old_secret and action!="2" else secrets.token_urlsafe(34)
    if action=="4":
        records.pop(name)
    else:
        records[name]={"secret":secret,"enabled":action!="3","formats":available if action in ("1","2") else prior.get("formats",[])}
    location=BASE/"aggregate"
    conf=location/"nginx.conf"
    cert,key=location/"fullchain.pem",location/"privkey.pem"
    if before:
        domain,exposed=before["domain"],before["port"]
        blob=check_tls(cert,key,domain)
        certificate_source=before.get("certificate_source","import")
        nets=before.get("origin_nets",{})
        zone=before.get("zone","")
        ip=before.get("origin_address","")
        if nets and action in ("1","2"):
            if not zone or not ip:
                raise Stop("既有橙云发布缺少来源授权信息，请核对后再发布。")
            nets=check_subscription_edge(domain,ip,zone,exposed)
    else:
        value=ask("聚合域名或本机已授权的公网 IPv4")
        domain=valid_ip(value) if ip_identity(value) else host(value)
        protect_domain(domain)
        ip=valid_ip(ask("该域名指向的公网 IPv4",public_ipv4() or None))
        orange=not ip_identity(domain) and confirm("聚合下载使用橙云并限制官方回源地址（默认灰云）")
        exposed=port(ask("独立 HTTPS 聚合端口",2087 if orange else 24496))
        nets={}
        zone=""
        if orange:
            zone=host(ask("该聚合子域名所属的授权 DNS 区域"))
            protect_domain(zone)
            if not domain.endswith("."+zone):
                raise Stop("聚合入口须为该区域的独立子域名。")
            nets=check_subscription_edge(domain,ip,zone,exposed)
        elif ip_identity(domain):
            if domain!=ip:
                raise Stop("聚合 IP 与确认的服务地址不一致。")
        else:
            verify_direct_dns(domain,ip)
        if exposed in used_ports():
            raise Stop("端口已占用。")
        blob,certificate_source=certificate_material([domain],"aggregate",edge=orange)
    if STATE.exists() and (policy:=current().get("strict_firewall")) and exposed not in policy["extra_tcp"]:
        raise Stop("当前默认拒绝策略尚未显式开放此聚合端口。")
    if not confirm("只开放集合下载的固定路径和端口"):
        return
    location.mkdir(mode=0o700,exist_ok=True)
    originals={f:f.read_bytes() for f in (conf,cert,key) if f.is_file()}
    origin_geo=""
    origin_acl=""
    if nets:
        origin_geo="geo $viazen_origin { default 0; 127.0.0.1 1;\n"+"\n".join(f"{ipaddress.ip_network(cidr)} 1;" for cidr in nets["net4"]+nets["net6"])+"\n}"
        origin_acl="if ($viazen_origin = 0) { return 403; }"
    guard=[]
    for collection,record in records.items():
        if not record["enabled"]:
            continue
        targets={**formats,**{key:optional[key] for key in record.get("formats",[]) if key in optional}}
        for label,target in targets.items():
            guard.append(f"""
    location = /{record['secret']}/{label} {{
      limit_except GET {{ deny all; }}
      if ($args != "") {{ return 404; }}
      proxy_pass http://127.0.0.1:{state["port"]}/{state["prefix"]}/download/collection/{collection}/{target}?noFlow=true;
      proxy_hide_header Cache-Control;
      add_header Cache-Control "private, no-store" always;
      add_header Referrer-Policy "no-referrer" always;
    }}""")
        if "sing-box" in record.get("formats",[]):
            if not can_profile:
                raise Stop("现有 sing-box 完整订阅依赖 Nginx http_sub_module；请先恢复该模块。")
            guard.append(f"""location = /{record['secret']}/sing-box {{
      limit_except GET {{ deny all; }}
      if ($args != "") {{ return 404; }}
      proxy_set_header Accept-Encoding "";
      proxy_pass http://127.0.0.1:{state["port"]}/{state["prefix"]}/download/collection/{collection}/sing-box?noFlow=true;
      sub_filter_types *;
      sub_filter_once on;
      sub_filter '"outbounds":' '"inbounds":[{{"type":"mixed","listen":"127.0.0.1","listen_port":2080}}],"outbounds":';
      proxy_hide_header Cache-Control;
      add_header Cache-Control "private, no-store" always;
      add_header Referrer-Policy "no-referrer" always;
    }}""")
        config_url=f"https://{domain}:{exposed}/{record['secret']}/mihomo-provider"
        profile={"mixed-port":7890,"allow-lan":False,"mode":"rule","proxy-providers":{"viazen":{"type":"http","url":config_url,"path":"./providers/"+collection+".yaml","interval":3600}},"proxy-groups":[{"name":"ViaZen","type":"select","use":["viazen"]}],"rules":["MATCH,ViaZen"]}
        guard.append(f"""location = /{record['secret']}/mihomo {{
      if ($args != "") {{ return 404; }}
      if ($request_method !~ ^(GET|HEAD)$) {{ return 405; }}
      default_type application/yaml;
      add_header Cache-Control "private, no-store" always;
      return 200 '{json.dumps(profile,ensure_ascii=True)}';
    }}""")
    nginx_config=f"""pid /run/viazen-aggregate.pid;
error_log /dev/null crit;
events {{ worker_connections 64; }}
http {{
  access_log off;
  server_tokens off;
  proxy_buffering off;
  client_max_body_size 1k;
  {origin_geo}
  server {{
    listen 0.0.0.0:{exposed} ssl;
    server_name {domain};
    {origin_acl}
    ssl_certificate {cert};
    ssl_certificate_key {key};
    ssl_protocols TLSv1.2 TLSv1.3;
    location / {{ return 404; }}
    {"".join(guard)}
  }}
}}
"""
    if not before and (UNITS/"viazen-aggregate.service").exists():
        raise Stop("发现未识别的聚合 HTTPS 服务，已停止。")
    try:
        atomic(cert,blob[0]); atomic(key,blob[1]); atomic(conf,nginx_config)
        operation([nginx,"-t","-c",conf],name="验证独立 Nginx 配置")
        if not before:
            substore_unit("viazen-aggregate.service",f"""[Unit]
Description=ViaZen read-only HTTPS aggregate
Requires=viazen-substore.service
After=viazen-substore.service
[Service]
Type=simple
ExecStart={nginx} -c {conf} -g 'daemon off;'
Restart=on-failure
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
[Install]
WantedBy=multi-user.target
""")
            operation(["systemctl","daemon-reload"])
            operation(["systemctl","enable","--now","viazen-aggregate.service"])
        else:
            operation(["systemctl","restart","viazen-aggregate.service"])
        for _ in range(15):
            try:
                readiness({"host":domain},exposed)
                break
            except OSError:
                time.sleep(.2)
        else:
            raise Stop("未通过本机 HTTPS 聚合身份验证。")
        checks=[("/"+secret+"/uri",200 if action in ("1","2") else 404),
                ("/"+secret+"/mihomo",200 if action in ("1","2") else 404),
                ("/"+secret+"/uri?target=anything",404),("/api/subs",404)]
        if action=="2" and old_secret:
            checks.append(("/"+old_secret+"/uri",404))
        if action in ("1","2") and "sing-box" in records[name].get("formats",[]):
            checks.append(("/"+secret+"/sing-box",200))
        for route,status in checks:
            ctx=ssl.create_default_context()
            with ctx.wrap_socket(socket.create_connection(("127.0.0.1",exposed),timeout=8),server_hostname=domain) as sock:
                sock.sendall(f"GET {route} HTTP/1.1\r\nHost: {domain}\r\nConnection: close\r\n\r\n".encode("ascii"))
                reply=http.client.HTTPResponse(sock)
                reply.begin()
                if reply.status!=status or (status==200 and "no-store" not in (reply.getheader("Cache-Control") or "")):
                    raise Stop("私密下载和管理路径隔离未通过。")
                if route.endswith("/sing-box"):
                    try:
                        config=json.loads(reply.read(8*1024**2+1))
                        if not config.get("outbounds") or config.get("inbounds")!=[{"type":"mixed","listen":"127.0.0.1","listen_port":2080}]:
                            raise ValueError
                    except (AttributeError,ValueError):
                        raise Stop("实际 HTTPS 响应未返回完整 sing-box 配置。") from None
        if nets and action in ("1","2"):
            check_public_subscription(f"https://{domain}:{exposed}/{secret}/uri")
        state["publication"]={"domain":domain,"port":exposed,"collections":records,"certificate_source":certificate_source,"origin_nets":nets,"zone":zone,"origin_address":ip}
        atomic(SUBSTATE,json.dumps(state))
    except (Stop,OSError):
        if before:
            for f,data in originals.items():
                atomic(f,data)
            operation(["systemctl","restart","viazen-aggregate.service"],check=False)
        else:
            operation(["systemctl","disable","--now","viazen-aggregate.service"],check=False)
            (UNITS/"viazen-aggregate.service").unlink(missing_ok=True)
            operation(["systemctl","daemon-reload"],check=False)
        raise
    bind_certificate(certificate_source,cert,key,"viazen-aggregate.service",domain,exposed)
    if action in ("1","2") and confirm("在当前可信终端显示私密聚合地址"):
        for label in [*formats,*records[name].get("formats",[]),"mihomo"]:
            print(label,f"https://{domain}:{exposed}/{secret}/{label}")


def substore_local_bridge(sub,api):
    if not sub.get("owned") or not STATE.exists() or not active("viazen-substore-guard.service"):
        raise Stop("同机桥接需要本机受管 Sub-Store 和已有 S-UI。")
    state=current()
    if not state.get("public"):
        raise Stop("同机桥接需要已通过验证的原生 HTTPS 订阅。")
    ip_bridge=bool(ip_identity(sub_host(state)))
    caddy=shutil.which("caddy") if ip_bridge else None
    nginx=shutil.which("nginx")
    if ip_bridge and not caddy:
        raise Stop("IP SAN 回源需要系统维护的 Caddy 2。请先准备官方发行版软件包，核对默认服务是否与现有网站冲突。")
    if not ip_bridge and not nginx:
        raise Stop("需要系统管理的 Nginx 二进制。")
    if sub.get("bridge"):
        raise Stop("已存在同机桥接。本次保留其独立私密地址。")
    authority=sub_host(state)
    upstream=state["sub_port"]
    source_name="vps-local-"+state["label"]
    if any(item["name"]==source_name for item in api.call("/api/subs")):
        raise Stop("已有同名来源。")
    p=port(ask("专用回环 HTTPS 桥接端口",24498))
    if p in used_ports():
        raise Stop("回环端口已占用。")
    if not confirm("只授权本机 Sub-Store 下载当前 S-UI 原生订阅的固定路径"):
        return
    subscription(state,state["client_name"])
    token=secrets.token_urlsafe(34)
    original_route=f"/{state['sub_path']}/{urllib.parse.quote(state['client_name'],safe='')}"
    private_route=f"/{token}/native"
    local=BASE/"substore-bridge"
    conf=local/"nginx.conf"
    hosts_file=local/"hosts"
    rules=BASE/"substore.nft"
    old_rules=rules.read_bytes()
    override=UNITS/"viazen-substore.service.d/61-local-bridge.conf"
    service=UNITS/"viazen-substore-bridge.service"
    if override.exists() or service.exists():
        raise Stop("发现未知同机桥接配置，未覆盖。")
    filtered=[]
    for line in Path("/etc/hosts").read_text().splitlines():
        pre,sep,comment=line.partition("#")
        parts=pre.split()
        if len(parts)>1 and authority.lower() in [n.lower() for n in parts[1:]]:
            parts=[parts[0],*(n for n in parts[1:] if n.lower()!=authority.lower())]
            if len(parts)>1: filtered.append(" ".join(parts))
        else:
            filtered.append(line)
    if ip_bridge:
        conf=local/"Caddyfile"
        atomic(conf,f"""{{
 admin off
 auto_https off
 log {{
  output discard
 }}
}}
https://:{p} {{
 bind 127.0.0.1
 tls {{$CREDENTIALS_DIRECTORY}}/fullchain.pem {{$CREDENTIALS_DIRECTORY}}/privkey.pem
 @download expression `{{http.request.method}} in ['GET','HEAD'] && {{http.request.uri}} == '{private_route}'`
 handle @download {{
  rewrite * {original_route}
  reverse_proxy https://127.0.0.1:{upstream} {{
   header_up Host {authority}:{upstream}
   header_down -Location
   header_down Cache-Control "private, no-store"
   transport http {{
    tls_server_name {authority}
   }}
  }}
 }}
 respond 404
}}
""")
        launch=f"{caddy} run --config %d/Caddyfile --adapter caddyfile"
        validation=[caddy,"validate","--config",conf,"--adapter","caddyfile"]
        bind_hosts=""
        privileges=f"""DynamicUser=yes
CapabilityBoundingSet=
ProtectSystem=strict
PrivateDevices=yes
LoadCredential=Caddyfile:{conf}
LoadCredential=fullchain.pem:{CERTS}/fullchain.pem
LoadCredential=privkey.pem:{CERTS}/privkey.pem"""
    else:
        launch=f"{nginx} -c {conf} -g 'daemon off;'"
        privileges=""
        validation=[nginx,"-t","-c",conf]
        bind_hosts=f"BindReadOnlyPaths={hosts_file}:/etc/hosts"
        atomic(hosts_file,"\n".join([*filtered,"127.0.0.1 "+authority])+"\n",0o644)
        atomic(conf,f"""pid /run/viazen-substore-bridge.pid;
error_log /dev/null crit;
events {{ worker_connections 32; }}
http {{
 access_log off;
 proxy_buffering off;
 server {{
  listen 127.0.0.1:{p} ssl;
  server_name {authority};
  ssl_certificate {CERTS}/fullchain.pem;
  ssl_certificate_key {CERTS}/privkey.pem;
  ssl_protocols TLSv1.2 TLSv1.3;
  location / {{ return 404; }}
  location = {private_route} {{
   if ($args != "") {{ return 404; }}
   limit_except GET {{ deny all; }}
   proxy_pass https://127.0.0.1:{upstream}{original_route};
   proxy_set_header Host {authority}:{upstream};
   proxy_ssl_name {authority};
   proxy_ssl_server_name on;
   proxy_ssl_verify on;
   proxy_ssl_trusted_certificate /etc/ssl/certs/ca-certificates.crt;
   proxy_hide_header Cache-Control;
   add_header Cache-Control "private, no-store" always;
  }}
 }}
}}
""")
    uid=pwd.getpwnam(SUBACCOUNT).pw_uid
    marker=f"    meta skuid {uid} fib daddr type local drop"
    rendered=old_rules.decode()
    if rendered.count(marker)!=1:
        raise Stop("同机桥接无法确认现有出口阻断位置。")
    permitted=f'    meta skuid {uid} oifname "lo" ip daddr 127.0.0.1 tcp dport {p} accept\n'
    if ip_bridge:
        permitted+=f"    meta skuid {uid} ct status dnat ct original ip daddr {authority} ip daddr 127.0.0.1 tcp dport {p} accept\n"
        anchor="table inet viazen_substore {\n"
        if rendered.count(anchor)!=1:
            raise Stop("无法确认项目拥有的 Sub-Store 出口表。")
        rendered=rendered.replace(anchor,anchor+f"""  chain bridge_route {{
    type nat hook output priority dstnat; policy accept;
    meta skuid {uid} ip daddr {authority} tcp dport {p} dnat ip to 127.0.0.1
  }}
""")
    try:
        atomic(rules,rendered.replace(marker,permitted+marker))
        operation(["nft","--check","-f",rules])
        operation(validation,env=dict(os.environ,CREDENTIALS_DIRECTORY=str(CERTS)) if ip_bridge else None)
        atomic(override,f"""[Service]
{bind_hosts}
Environment=NODE_EXTRA_CA_CERTS=/etc/ssl/certs/ca-certificates.crt
""",0o644)
        atomic(service,f"""[Unit]
Description=ViaZen exact-path loopback S-UI subscription bridge
Requires=s-ui.service
After=s-ui.service
[Service]
Type=simple
ExecStart={launch}
{privileges}
RuntimeDirectory=viazen-local-bridge
RuntimeDirectoryMode=0700
Environment=HOME=/run/viazen-local-bridge XDG_CONFIG_HOME=/run/viazen-local-bridge XDG_DATA_HOME=/run/viazen-local-bridge
Restart=on-failure
StandardOutput=null
StandardError=null
PrivateTmp=yes
ProtectHome=yes
NoNewPrivileges=yes
[Install]
WantedBy=multi-user.target
""",0o644)
        operation(["systemctl","daemon-reload"])
        operation(["systemctl","reload","viazen-substore-guard.service"])
        operation(["systemctl","enable","--now","viazen-substore-bridge.service"])
        operation(["systemctl","restart","viazen-substore.service"])
        def bridge_probe(path):
            with ssl.create_default_context().wrap_socket(socket.create_connection(("127.0.0.1",p),timeout=6), server_hostname=authority) as sock:
                sock.sendall(f"GET {path} HTTP/1.1\r\nHost: {authority}\r\nConnection: close\r\n\r\n".encode())
                reply=http.client.HTTPResponse(sock)
                reply.begin()
                return reply.status
        for attempt in range(25):
            try:
                status=bridge_probe(private_route)
                break
            except ConnectionRefusedError:
                if attempt==24:
                    raise Stop("同机桥接服务未在规定时间内开始监听。") from None
                time.sleep(.3)
        if status!=200 or bridge_probe("/api")!=404 or bridge_probe(private_route+"?target=x")!=404:
            raise Stop("桥接精确路径未通过验证。")
        source={"name":source_name,"source":"remote","url":f"https://{authority}:{p}{private_route}","noFlow":True}
        api.wait_until_ready()
        api.call("/api/subs","POST",source)
        try:
            result=api.call(f"/download/{source_name}/JSON?noCache=true&noFlow=true",raw=True)
            if not json.loads(result):
                raise Stop("官方聚合实例未返回任何同机节点。")
        except (Stop,ValueError):
            api.call("/api/sub/"+source_name,"DELETE")
            raise Stop("同机来源未通过实际聚合验证。") from None
        sub["bridge"]={"port":p,"source":source_name,"domain":authority}
        atomic(SUBSTATE,json.dumps(sub))
    except (Stop,OSError):
        operation(["systemctl","disable","--now","viazen-substore-bridge.service"],check=False)
        override.unlink(missing_ok=True)
        service.unlink(missing_ok=True)
        atomic(rules,old_rules)
        operation(["systemctl","daemon-reload"],check=False)
        operation(["systemctl","reload","viazen-substore-guard.service"],check=False)
        operation(["systemctl","restart","viazen-substore.service"],check=False)
        raise
    print("同机原生订阅已在官方 Sub-Store 实际返回。集合菜单可选择此来源。")


def substore_info():
    require_root()
    print("Sub-Store 聚合中心")
    choice=ask("1 安装，2 连接现有，3 添加来源，4 合并集合，5 验证刷新，6 管理，7 发布私密 HTTPS，8 删除来源，9 添加同机 S-UI，0 返回",0)
    if choice=="0":
        return
    if choice=="1":
        substore_install()
        return
    if choice=="2":
        substore_connect()
        return
    if not SUBSTATE.is_file():
        raise Stop("请先安装或连接官方 Sub-Store。")
    state=json.loads(SUBSTATE.read_text())
    api=SubStore(state)
    if choice=="3":
        sub_source(api)
    elif choice=="4":
        sub_collection(api)
    elif choice=="5":
        name=ask("要刷新验证的集合")
        if not SUB_SLUG.fullmatch(name):
            raise Stop("集合标识不合规。")
        data=api.call(f"/download/collection/{name}/JSON?noCache=true&noFlow=true",raw=True)
        nodes=json.loads(data)
        if not isinstance(nodes,list) or not nodes:
            raise Stop("该集合未返回有效节点列表。")
        print("官方集合刷新成功，共",len(nodes),"项。")
    elif choice=="6":
        for row in api.call("/api/subs"):
            print(row["name"])
        if confirm("在当前可信 SSH 终端显示后台接入信息"):
            print(f"使用 ssh -NT -L {state['port']}:127.0.0.1:{state['port']} 用户@服务器")
            print(f"网页 http://127.0.0.1:{state['port']}/ ，本机 API 前缀 /{state['prefix']}")
            pub=state.get("publication",{})
            for name,item in pub.get("collections",{}).items():
                if item.get("enabled"):
                    labels=["uri","uri-base64","mihomo-provider","substore-json",*item.get("formats",[])]
                    if "formats" in item:
                        labels.append("mihomo")
                    for label in labels:
                        print(name,label,f"https://{pub['domain']}:{pub['port']}/{item['secret']}/{label}")
    elif choice=="7":
        substore_publish(state,api)
    elif choice=="9":
        substore_local_bridge(state,api)
    elif choice=="8":
        rows=api.call("/api/subs")
        for item in rows:
            print(item["name"])
        name=ask("要删除的来源完整标识")
        if name not in {item["name"] for item in rows}:
            raise Stop("未找到该来源。")
        if any(name in item.get("subscriptions",[]) for item in api.call("/api/collections")):
            raise Stop("来源仍在集合中，请先更新相应集合。")
        if confirm("从官方 Sub-Store 删除来源 "+name):
            api.call("/api/sub/"+urllib.parse.quote(name,safe=""),"DELETE")
            if name in {item["name"] for item in api.call("/api/subs")}:
                raise Stop("来源删除未通过实际回读。")
            print("来源已删除。")


def overview(state):
    status()
    print("服务器地址",state["address"],"部署阶段",state["phase"])
    print("固定组件 S-UI",SUI_VERSION,"sing-box",CORE_VERSION)
    print("防火墙", "默认拒绝" if state.get("strict_firewall") else "项目端口隔离",
          "防护服务", "运行" if active("viazen-guard.service") else "异常")
    jail=shutil.which("fail2ban-client")
    print("SSH 登录防爆破", "sshd jail 运行" if jail and operation([jail,"status","sshd"],check=False).returncode==0 else "未确认启用")
    if shutil.which("sysctl"):
        print("TCP 拥塞控制",output(["sysctl","-n","net.ipv4.tcp_congestion_control"]))
    sockets=listeners()
    for tag,item in state.get("access",{}).items():
        proto=item["transport"]
        types=("tcp","udp") if proto=="both" else (proto,)
        live=all((kind,item["port"]) in sockets for kind in types)
        print(tag,item["role"],proto,item["port"],"本机监听" if live else "缺少监听")
    panel_info(state)
    if gate:=state.get("remote_panel"):
        print("HTTPS 后台",f"https://{gate['domain']}:{gate['port']}/{state['panel_path']}/")
    if SUBSTATE.is_file():
        sub=json.loads(SUBSTATE.read_text())
        print("Sub-Store 经 SSH 隧道访问",f"http://127.0.0.1:{sub['port']}/","管理前缀见菜单 06 → 6")
        print("已配置集合",list(sub.get("publication",{}).get("collections",{})))
    print("订阅", "菜单 03 查看私密 HTTPS" if state.get("public") else "尚无可信 HTTPS；菜单 03 查看轻量节点 URI，二维码见官方面板")
    print("账号维护见菜单 05，SSH 和端口见菜单 14。请在云安全组核对上列节点端口。")
    if state.get("certificate_source"):
        print(output(["openssl","x509","-in",CERTS/"fullchain.pem","-noout","-enddate"]))
        renew_check(state)


def change_admin(state,name,password,new):
    origin=f"http://127.0.0.1:{state['panel_port']}"
    opener=urllib.request.build_opener(urllib.request.ProxyHandler({}),NoRedirect(),urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
    for route,form in (("login",{"user":name,"pass":password}),("changePass",{"oldPass":password,"newUsername":name,"newPass":new})):
        request=urllib.request.Request(origin+"/"+state["panel_path"]+"/api/"+route,data=urllib.parse.urlencode(form).encode(),headers={"Origin":origin})
        try:
            with opener.open(request,timeout=10) as reply:
                if json.loads(reply.read(65536)).get("success") is not True:
                    raise Stop("官方面板未确认账户操作。")
        except (ValueError,OSError):
            raise Stop("官方面板账户接口未返回有效结果。") from None


def show_initial(state):
    action=ask("1 查看初始账号；2 忘记密码，官方 CLI 重置；3 使用原密码修改；0 返回",1)
    if action=="3":
        require_root()
        verify_sui_version()
        name=ask("当前管理员名")
        password=getpass.getpass("当前管理员密码（不回显）：")
        new=getpass.getpass("新密码（至少 16 个字符，不回显）：")
        if len(new)<16 or new!=getpass.getpass("再次输入新密码：") or new==password:
            raise Stop("新密码不满足长度、与旧密码不同和两次输入一致的要求。")
        if not confirm("使用 S-UI 官方账户接口修改密码"):
            return
        change_admin(state,name,password,new)
        (BASE/"initial-admin").unlink(missing_ok=True)
        print("密码已修改。请使用新密码重新登录后台。")
        return
    if action=="2":
        require_root()
        verify_sui_version()
        user=ask("重置后的管理员名")
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,64}",user) or not confirm("重置首位 S-UI 管理员并在当前终端显示新密码"):
            return
        official_backup()
        state["admin_locked"]=True
        refresh_guard(state)
        save(state)
        (BASE/"initial-admin").unlink(missing_ok=True)
        temporary=secrets.token_urlsafe(32)
        password=secrets.token_urlsafe(32)
        result=as_sui("admin","-username",user,"-password",temporary)
        if b"reset admin credentials success" not in result.stdout:
            raise Stop("官方 CLI 未确认密码更新。")
        change_admin(state,user,temporary,password)
        state.pop("admin_locked")
        if state["phase"]=="安装准备":
            state["phase"]="等待官方 API 授权"
        refresh_guard(state)
        save(state)
        print("管理员",user,"新密码",password)
        return
    if action!="1":
        return
    file=BASE/"initial-admin"
    if not file.exists():
        raise Stop("初始管理员信息已按操作移除。请通过官方面板管理账户。")
    if not confirm("在当前 SSH 终端显示初始账户"):
        return
    user,password=file.read_text().splitlines()
    print("初装记录（后续改密后失效）",user,"\n初始密码",password)
    panel_info(state)
    if confirm("已安全保存或已在面板改密，删除此处初始密码明文"):
        file.unlink()


def cleanup_entry(state):
    if not confirm("仅移除 ViaZen 独立命令入口（面板、数据库和防护规则继续运行）"):
        return
    if str(state.get("certificate_source","")).startswith("viazen-") or active("viazen-acme.timer"):
        raise Stop("当前证书续期依赖该入口，请完成钩子迁移后再移除。")
    SCRIPT.unlink(missing_ok=True)
    print("ViaZen 的系统入口已移除，文件和服务可继续从官方面板维护。")


def entry_options(state,role):
    zone=state.get("zone","")
    label=state["label"]
    suggested=f"{role}-{label}.{zone}" if zone else None
    name=host(ask(ENTRY_NAMES[role]+" 子域名",suggested))
    protect_domain(name)
    names={state["domain"],sub_host(state),*(item["host"] for key,item in state.get("ingress",{}).items() if key!=role)}
    if name in names:
        raise Stop("可选入口须使用独立节点域名。")
    if zone and not name.endswith("."+zone):
        raise Stop("请使用该向导配置区域内的独立子域名。")
    local_port=port(ask("HTTPS 回源端口",8443 if role=="cdn" else 24490))
    entry={"host":name,"port":local_port,"listen":"127.0.0.1" if role=="tunnel" else "0.0.0.0"}
    if role=="cdn" and local_port not in CDN_PORTS:
        raise Stop("请选择 Cloudflare 支持且可用的 HTTPS 高端口。")
    if role=="tunnel":
        value=ask("已存在命名 Tunnel UUID")
        attempt=str(uuid.UUID(value))
        if attempt!=value.lower():
            raise Stop("Tunnel UUID 格式不正确。")
        entry["tunnel"]=attempt
        entry["config"]=str(Path(ask("现有 cloudflared JSON 的绝对路径")))
        print(f"路由目标为 https://127.0.0.1:{local_port}，originServerName 为 {name}。")
        print("使用预配的官方 cloudflared 连接器，不创建 Tunnel 账户或凭据。")
    return entry


def wizard():
    if STATE.exists():
        state=current()
        if not state.get("wizard"):
            raise Stop("现有环境用维护菜单新增。向导仅初装或续接已开始的向导。")
    else:
        mem,disk=platform_check()
        firewall_conflict()
        if BIN.parent.exists() or SUI_UNIT.exists() or Path("/usr/bin/s-ui").exists():
            raise Stop("发现已有面板，向导未写入 DNS 或本机配置。")
        print(f"环境通过预检，内存 {mem} MiB，可用磁盘 {disk} MiB。")
        selection=ask("1 灰云直连；2 加 CDN；3 加 Named Tunnel；4 两者都加；5 无域名公网 IP 完整模式；6 独立橙云订阅；7 无域名轻量（无需证书）",1)
        roles={"1":[],"2":["cdn"],"3":["tunnel"],"4":["cdn","tunnel"],"5":[],"6":[],"7":[]}.get(selection)
        if roles is None:
            raise Stop("未知入口组合。")
        ip_mode=selection in ("5","7")
        modes=[("reality",1),("ss2022",1)] if selection=="7" else mode_selection(ip_mode)
        zone="" if ip_mode else host(ask("授权使用的主域名或 DNS 区域"))
        if zone: protect_domain(zone)
        label=ask("服务器标识（英文小写、数字和短横线）")
        if not re.fullmatch(r"[a-z0-9][a-z0-9-]{0,24}",label):
            raise Stop("服务器标识格式不正确。")
        address=valid_ip(ask("公网 IPv4",public_ipv4() or None))
        domain=address if ip_mode else host(ask("灰云节点子域名",f"{label}.{zone}"))
        sub=address if ip_mode else host(ask("独立 HTTPS 订阅子域名",f"sub-{label}.{zone}"))
        for name in (domain,sub):
            protect_domain(name)
            if zone and not name.endswith("."+zone):
                raise Stop("请使用该 DNS 区域内的子域名。")
        state={"domain":domain,"subscription_domain":sub,"zone":zone,"address":address,"label":label,
               "ingress":{},"wizard":{"modes":modes,"roles":roles}}
        if selection=="7":
            state["ip_light"]=True
        if selection=="6" or (not ip_mode and confirm("原生订阅独立使用橙云（默认灰云）")):
            if sub==domain:
                raise Stop("直连节点和橙云订阅须使用不同域名。")
            state["subscription_front"]="cdn"
        for role in roles:
            state["ingress"][role]=entry_options(state,role)
        if not ip_mode:
            dns_workflow(state,["direct","subscription",*roles])
        state=install(state)
    if state["phase"]=="安装准备":
        raise Stop("初装准备阶段中断。请先核对服务和现场备份。")
    task=state["wizard"]
    upgrade_ip=bool(state.get("ip_light") and state.get("plan"))
    if upgrade_ip:
        if not confirm("从轻量模式升级到可信 IP HTTPS，保留现有节点"):
            overview(state)
            return
        task["modes"]=mode_selection(True)
        save(state)
    if not state.get("public"):
        panel_info(state,guided=True)
        secret=BASE/"initial-admin"
        if secret.is_file() and confirm("在当前可信 SSH 终端显示初始管理员"):
            name,password=secret.read_text().splitlines()
            print("用户名",name,"\n初始密码",password)
        for name in sorted({state["domain"],sub_host(state)}):
            if ip_identity(name) or (name==sub_host(state) and state.get("subscription_front")=="cdn"):
                continue
            if not dns_addresses(name):
                print("还未解析",name,"。修正 DNS 后可在此确认复查。")
                if not confirm("已完成灰云解析，继续"):
                    raise Stop("向导已保留。解析生效后从菜单 01 继续。")
            verify_direct_dns(name,state["address"])
    panel=Panel(state)
    if not state.get("public"):
        batch(task["modes"],panel=panel,show=False,upgrade_ip=upgrade_ip)
    if not current().get("public"):
        overview(current())
        print("向导保留到实际可信 HTTPS 就绪。")
        return
    for role in task["roles"]:
        try:
            batch(role=role,panel=panel,show=False)
        except (Stop,OSError,ValueError) as exc:
            print(ENTRY_NAMES[role],"未就绪：",str(exc) if isinstance(exc,Stop) else "连接或配置检查失败。")
            print("直连订阅保持可用。排除问题后可从入口维护继续。")
    state=current()
    if state.get("public") and not state.get("staged"):
        state.pop("wizard",None)
        save(state)
    overview(state)
    show_links(state)


def remote_panel(state):
    nginx=shutil.which("nginx")
    if not nginx or not state.get("public"):
        raise Stop("需要已完成的 S-UI 和系统维护的 nginx。")
    panel_unit=UNITS/"viazen-remote-panel.service"
    if state.get("remote_panel"):
        p=state["remote_panel"]
        print(f"HTTPS 后台 https://{p['domain']}:{p['port']}/{state['panel_path']}/")
        if confirm("关闭独立 HTTPS 管理入口（原 SSH 隧道保留）"):
            operation(["systemctl","disable","--now","viazen-remote-panel.service"])
            state.pop("remote_panel")
            save(state)
        return
    if active("viazen-remote-panel.service"):
        raise Stop("发现已有独立后台，未覆盖。")
    value=ask("独立灰云管理子域名，或本站已验证的公网 IP")
    domain=valid_ip(value) if ip_identity(value) else host(value)
    protect_domain(domain)
    if ip_identity(domain):
        if domain!=state["address"] or domain!=sub_host(state):
            raise Stop("IP 后台需要已经验证的原生 IP 订阅。")
    elif domain in {state["domain"],sub_host(state),*(i["host"] for i in state.get("ingress",{}).values())}:
        raise Stop("管理域名必须独立。")
    else:
        verify_direct_dns(domain,state["address"])
    p=port(ask("管理 HTTPS 独立端口",24497))
    if p in used_ports() or state.get("strict_firewall") and p not in state["strict_firewall"]["extra_tcp"]:
        raise Stop("端口已占用，或尚未在默认拒绝策略中显式保留。")
    network=ipaddress.ip_network(ask("管理员专用来源 IP 或小范围网段"),strict=True)
    if not network.is_global or network.prefixlen<(24 if network.version==4 else 64):
        raise Stop("请使用公网管理员地址或最小允许范围。")
    blob,certificate_source=certificate_material([domain],"panel")
    print("远程管理使用独立来源白名单、外层账号和原 S-UI 登录。SSH 隧道可继续使用。")
    if not confirm("启用独立 HTTPS 管理入口并授权指定来源"):
        return
    import grp
    account=grp.getgrnam("www-data")
    authdir=Path("/etc/viazen-panel-auth")
    if authdir.exists() and not (authdir/".managed").is_file():
        raise Stop("存在未知认证目录，未覆盖。")
    authdir.mkdir(mode=0o750,exist_ok=True); os.chown(authdir,0,account.gr_gid); authdir.chmod(0o750)
    atomic(authdir/".managed","ViaZen\n")
    password=secrets.token_urlsafe(24)
    encoded=subprocess.run(["openssl","passwd","-6","-stdin"],input=(password+"\n").encode(),capture_output=True,check=False)
    if encoded.returncode!=0 or not encoded.stdout.startswith(b"$6$"):
        raise Stop("无法生成外层独立认证凭据。")
    auth=authdir/"users"
    atomic(auth,b"viazen-gate:"+encoded.stdout,0o640)
    os.chown(auth,0,account.gr_gid)
    location=BASE/"remote-panel"
    cert,key,conf=(location/n for n in ("fullchain.pem","privkey.pem","nginx.conf"))
    atomic(cert,blob[0]); atomic(key,blob[1])
    native=state["panel_path"]
    atomic(conf,f"""user www-data;
pid /run/viazen-remote-panel.pid;
error_log /dev/null crit;
events {{ worker_connections 64; }}
http {{
  access_log off;
  server_tokens off;
  server {{
    listen 0.0.0.0:{p} ssl;
    server_name {domain};
    ssl_certificate {cert};
    ssl_certificate_key {key};
    ssl_protocols TLSv1.2 TLSv1.3;
    allow 127.0.0.1;
    allow {network};
    deny all;
    auth_basic "ViaZen Admin";
    auth_basic_user_file {auth};
    if ($host != "{domain}") {{ return 421; }}
    location / {{ return 404; }}
    location ^~ /{native}/apiv2/ {{ return 404; }}
    location /{native}/ {{
      proxy_pass http://127.0.0.1:{state["panel_port"]};
      proxy_set_header Host $http_host;
      proxy_set_header X-Forwarded-Proto https;
      proxy_set_header X-Forwarded-For $remote_addr;
      proxy_set_header Authorization "";
    }}
  }}
}}
""")
    try:
        operation([nginx,"-t","-c",conf])
        substore_unit("viazen-remote-panel.service",f"""[Unit]
Description=ViaZen source-restricted S-UI HTTPS proxy
Requires=s-ui.service
After=s-ui.service
[Service]
Type=simple
ExecStart={nginx} -c {conf} -g 'daemon off;'
Restart=on-failure
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
[Install]
WantedBy=multi-user.target
""")
        operation(["systemctl","daemon-reload"])
        operation(["systemctl","enable","--now","viazen-remote-panel.service"])
        token=base64.b64encode(("viazen-gate:"+password).encode()).decode()
        for authorized,expected in ((False,401),(True,200)):
            ctx=ssl.create_default_context()
            for attempt in range(12):
                try:
                    raw=socket.create_connection(("127.0.0.1",p),timeout=5)
                    break
                except OSError:
                    if attempt==11: raise
                    time.sleep(.25)
            with ctx.wrap_socket(raw,server_hostname=domain) as conn:
                header=f"Authorization: Basic {token}\r\n" if authorized else ""
                conn.sendall(f"GET /{native}/login HTTP/1.1\r\nHost: {domain}:{p}\r\n{header}Connection: close\r\n\r\n".encode())
                reply=http.client.HTTPResponse(conn)
                reply.begin()
                if reply.status!=expected:
                    raise Stop("远程入口未通过独立认证检测。")
        state["remote_panel"]={"domain":domain,"port":p,"network":str(network)}
        save(state)
        bind_certificate(certificate_source,cert,key,"viazen-remote-panel.service",domain,p)
    except (Stop,OSError):
        operation(["systemctl","disable","--now","viazen-remote-panel.service"],check=False)
        raise
    print(f"远程后台 https://{domain}:{p}/{native}/")
    print("外层账号 viazen-gate，随机密码",password)
    print("通过外层认证后，继续使用独立 S-UI 管理员登录。")


def ingress_menu(state):
    choice=ask("1 CDN，2 命名 Tunnel，3 为 IP 安装增加灰云域名节点，0 返回",0)
    role={"1":"cdn","2":"tunnel","3":"domain"}.get(choice)
    if not role:
        return
    if not state.get("public") or state.get("staged"):
        raise Stop("现有订阅未就绪或存在未恢复批次。")
    if role=="domain" and not ip_identity(state["domain"]):
        raise Stop("此兼容入口用于保留旧 IP 订阅的部署。")
    if not ingress(state,role):
        if not state.get("zone"):
            state["zone"]=host(ask("节点及入口所在的授权 DNS 区域"))
            protect_domain(state["zone"])
        entry=entry_options(state,role)
        state.setdefault("ingress",{})[role]=entry
        dns_workflow(state,[role])
        save(state)
    batch(role=role)


def main_menu():
    descriptor=os.environ.get("VIAZEN_TTY")
    if not descriptor:
        raise Stop("请在有交互终端的 SSH 会话运行 bash viazen.sh，或用 status 查看状态。")
    os.dup2(int(descriptor),0)
    sys.stdin=os.fdopen(0,"r",encoding="utf-8",errors="strict",closefd=False)
    try:
        import readline
    except ImportError:
        pass
    print("ViaZen VPS Setup V1.0")
    status()
    while True:
        print("""
【部署和远程订阅】
01  一键部署向导 / 继续授权
02  继续部署 / 批量新增（推荐、轻量、全部及自定义）
03  查看原生订阅或轻量节点 URI
04  部署总览与后台地址
05  初始账号及管理员密码维护
06  Sub-Store 订阅聚合管理
07  仅安装固定版本官方 S-UI
08  CDN / 命名 Tunnel / IP 转域名入口维护
09  独立 HTTPS 后台（来源白名单）

【安全和维护】
11  检查域名、监听和 HTTPS 订阅
12  按入口查看或配置 DNS
13  查看 TLS 证书和自动续期
14  统一端口和防火墙管理
15  BBR 优化及恢复
16  官方数据库备份与恢复
17  中断恢复
18  卸载 ViaZen 系统入口
19  试用或撤销默认拒绝防火墙
00  退出""")
        try:
            selected=ask("请输入编号",0).zfill(2)
            if selected=="00":
                return
            if selected in {"03","04","11","13"}:
                state=current()
                if selected=="03": show_links(state)
                elif selected=="04": overview(state)
                elif selected=="11": diagnostics(state)
                elif selected=="13": renew_check(state)
                continue
            with shell_lock():
                if selected=="01": wizard()
                elif selected=="02": batch()
                elif selected=="05": show_initial(current())
                elif selected=="06": substore_info()
                elif selected=="07": install()
                elif selected=="08": ingress_menu(current())
                elif selected=="09": remote_panel(current())
                elif selected=="12": add_dns(current())
                elif selected=="14": port_center(current())
                elif selected=="15": bbr()
                elif selected=="16":
                    mode=ask("1 创建同版本数据库备份，2 恢复数据库，3 导出受管配置和私钥恢复包，0 返回",1)
                    if mode=="1": official_backup()
                    elif mode=="2": restore(current())
                    elif mode=="3": backup_project()
                elif selected=="17": recover(current())
                elif selected=="18": cleanup_entry(current())
                elif selected=="19": strict_guard(current())
                else: print("无效编号。")
        except (Stop,OSError,ValueError) as exc:
            print(str(exc) if isinstance(exc,Stop) else "无法完成操作。请从状态和诊断查看对应服务。")
        except KeyboardInterrupt:
            print("\n当前操作已中断。已发生的更改请从状态或中断恢复核对。")
        except EOFError:
            print()
            return


def main():
    option=sys.argv[2:]
    if not option:
        main_menu()
    elif option==["status"]:
        status()
    elif option==["backup"]:
        with shell_lock(): official_backup()
    elif option==["renew-hook"]:
        renew_hook()
    elif option==["acme-renew"]:
        acme_renew()
    elif option in (["--help"],["-h"]):
        print("ViaZen VPS Setup V1.0\nbash viazen.sh 打开中文菜单\nbash viazen.sh status 查看状态\nsudo bash viazen.sh backup 创建官方数据库备份")
    else:
        raise Stop("未知参数，可用 --help 查看。")


if __name__=="__main__":
    try:
        main()
    except (Stop,OSError,ValueError) as exc:
        print(str(exc) if isinstance(exc,Stop) else "操作失败，请检查系统和服务状态。",file=sys.stderr)
        sys.exit(1)
PY
